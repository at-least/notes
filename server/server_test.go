//go:build !acc

package main

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
	"time"
)

func TestEachWriteStoresItsRevision(t *testing.T) {
	store := newTestStore(t, "")
	for _, w := range []struct {
		base      int64
		blobToPut []byte
		at        int64
	}{
		{0, blobOf("v1"), 1000},
		{1, blobOf("v2"), 2000},
		{2, nil, 3000},
	} {
		var err error
		if w.blobToPut == nil {
			_, err = store.deleteNote(t.Context(), noteA, w.base, w.at)
		} else {
			_, err = store.putNote(t.Context(), noteA, w.base, w.blobToPut, w.at)
		}
		if err != nil {
			t.Fatalf("the write of %s at clock %d: %v", noteA, w.at, err)
		}
	}
	type revision struct {
		version   int64
		deleted   bool
		blob      []byte
		createdAt int64
	}
	rows, err := store.db.Query(
		`SELECT version, deleted, blob, created_at FROM revisions WHERE note_id = ? ORDER BY version`, noteA,
	)
	if err != nil {
		t.Fatalf("read revisions: %v", err)
	}
	defer rows.Close()
	var got []revision
	for rows.Next() {
		var r revision
		if err := rows.Scan(&r.version, &r.deleted, &r.blob, &r.createdAt); err != nil {
			t.Fatalf("scan revision: %v", err)
		}
		got = append(got, r)
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("read revisions: %v", err)
	}
	want := []revision{
		{1, false, blobOf("v1"), 1000},
		{2, false, blobOf("v2"), 2000},
		{3, true, nil, 3000},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("revisions after two puts and a delete at clock 1000, 2000, 3000:\n got %+v\nwant %+v", got, want)
	}
}

func TestPutNoteRefusesAnEmptyBlob(t *testing.T) {
	store := newTestStore(t, "")
	for _, blob := range [][]byte{{}, nil} {
		if _, err := store.putNote(t.Context(), noteA, 0, blob, 0); !errors.Is(err, errEmptyBlob) {
			t.Errorf("putNote(%s, 0, a blob of %d bytes, 0) error %v, want the empty-blob refusal", noteA, len(blob), err)
		}
	}
	if notes, err := store.changes(t.Context(), 0); err != nil || len(notes) != 0 {
		t.Errorf("changes(0) after a refused put: %+v, %v, want no note and no error", notes, err)
	}
}

func TestPutKeyringRefusesAnEmptyBlob(t *testing.T) {
	store := newTestStore(t, "")
	for _, blob := range [][]byte{{}, nil} {
		if _, err := store.putKeyring(t.Context(), 0, blob); !errors.Is(err, errEmptyBlob) {
			t.Errorf("putKeyring(0, a blob of %d bytes) error %v, want the empty-blob refusal", len(blob), err)
		}
	}
	if k, err := store.keyring(t.Context()); err != nil || k != nil {
		t.Errorf("keyring after a refused put: %+v, %v, want none and no error", k, err)
	}
}

func TestEachWriteTakesASeqAboveEveryEarlierOne(t *testing.T) {
	store := newTestStore(t, "")
	var last int64
	for i, write := range []struct {
		id      string
		base    int64
		deleted bool
	}{
		{noteA, 0, false},
		{noteB, 0, false},
		{noteA, 1, false},
		{noteA, 2, false},
		{noteB, 1, true},
		{noteB, 2, false},
	} {
		var res putResult[noteRow]
		var err error
		if write.deleted {
			res, err = store.deleteNote(t.Context(), write.id, write.base, 0)
		} else {
			res, err = store.putNote(t.Context(), write.id, write.base, blobOf("x"), 0)
		}
		if err != nil || res.conflict {
			t.Fatalf("write %d (%s base %d deleted %v) = conflict %v, error %v, want it written", i, write.id, write.base, write.deleted, res.conflict, err)
		}
		after, err := store.changes(t.Context(), last)
		if err != nil {
			t.Fatalf("changes(%d): %v", last, err)
		}
		if len(after) != 1 || after[0].ID != write.id || after[0].Version != write.base+1 || after[0].Seq <= last {
			t.Fatalf("changes(%d) after write %d (%s base %d deleted %v) = %+v, want that note alone at version %d with a seq over %d",
				last, i, write.id, write.base, write.deleted, after, write.base+1, last)
		}
		last = after[0].Seq
	}
}

func TestAStoreKeepsAWal(t *testing.T) {
	store := newTestStore(t, "")
	var mode string
	if err := store.db.QueryRow(`PRAGMA journal_mode`).Scan(&mode); err != nil {
		t.Fatalf("read journal_mode: %v", err)
	}
	if mode != "wal" {
		t.Errorf("journal_mode: %q, want wal", mode)
	}
}

func TestAStoreWaitsFiveSecondsForALock(t *testing.T) {
	for _, tt := range []struct {
		name string
		open func(t *testing.T) *store
	}{
		{"a new store", func(t *testing.T) *store { t.Helper(); return newTestStore(t, "") }},
		{"a store after a write SQLite refused and rolled back", storeAfterARefusedWrite},
	} {
		t.Run(tt.name, func(t *testing.T) {
			store := tt.open(t)
			var timeout int
			if err := store.db.QueryRow(`PRAGMA busy_timeout`).Scan(&timeout); err != nil {
				t.Fatalf("read busy_timeout: %v", err)
			}
			if timeout != 5000 {
				t.Errorf("busy_timeout of %s: %d ms, want 5000 ms", tt.name, timeout)
			}
		})
	}
}

func TestAStoreFailureIsLoggedWithItsStep(t *testing.T) {
	const note = `{"base_version":0,"deleted":false,"blob":"eA=="}`
	const keyring = `{"base_version":0,"blob":"eA=="}`
	for _, tt := range []struct {
		name, method, path, body string
		open                     func(t *testing.T) *store
		wantStart                string
	}{
		{"a write cannot begin", "PUT", "/v1/notes/" + noteA, note, newClosedStore, "write note: begin: "},
		{"the stored note cannot be read", "PUT", "/v1/notes/" + noteA, note, storeWithoutANotesTable, "write note: read note: "},
		{"the note's row is refused", "PUT", "/v1/notes/" + noteA, note, refusingInsertsInto("notes"), "write note: write note: "},
		{"the revision's row is refused", "PUT", "/v1/notes/" + noteA, note, refusingInsertsInto("revisions"), "write note: insert revision: "},
		{"the commit is refused", "PUT", "/v1/notes/" + noteA, note, refusingCommitsOf("revisions"), "write note: commit: "},
		{"the changes cannot be queried", "GET", "/v1/changes?since=0", "", newClosedStore, "read changes: query changes: "},
		{"the keyring cannot be read", "GET", "/v1/keyring", "", newClosedStore, "read keyring: read keyring: "},
		{"the keyring's row is refused", "PUT", "/v1/keyring", keyring, refusingInsertsInto("keyring"), "write keyring: write keyring: "},
	} {
		t.Run(tt.name, func(t *testing.T) {
			var logged bytes.Buffer
			handler := newTestRoutes(tt.open(t), time.Now().UnixMilli, &logged)
			handler.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(tt.method, tt.path, strings.NewReader(tt.body)))
			if got := logged.String(); !strings.HasPrefix(got, tt.wantStart) {
				t.Errorf("%s %s where %s logged %q, want a line starting %q", tt.method, tt.path, tt.name, got, tt.wantStart)
			}
		})
	}
}

func createNote(ctx context.Context, store *store) (int64, error) {
	res, err := store.putNote(ctx, noteA, 0, blobOf("x"), 0)
	return res.version, err
}

func createKeyring(ctx context.Context, store *store) (int64, error) {
	res, err := store.putKeyring(ctx, 0, blobOf("k"))
	return res.version, err
}

func TestARefusedCommitRollsBack(t *testing.T) {
	for _, tt := range []struct {
		name                      string
		table                     string
		refuse, follow            func(context.Context, *store) (int64, error)
		noteStored, keyringStored bool
	}{
		{"note", "revisions", createNote, createKeyring, false, true},
		{"keyring", "keyring", createKeyring, createNote, true, false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			store := newStoreRefusingCommitsOf(t, tt.table)
			if _, err := tt.refuse(t.Context(), store); err == nil || !strings.HasPrefix(err.Error(), "commit: ") {
				t.Errorf("a put whose commit is refused errored %v, want the commit's error, its step named %q", err, "commit: ")
			}
			if version, err := tt.follow(t.Context(), store); err != nil || version != 1 {
				t.Errorf("the put after the refused one: version %d, error %v, want version 1 and no error", version, err)
			}
			notes, err := store.changes(t.Context(), 0)
			if err != nil || (len(notes) == 1) != tt.noteStored || len(notes) > 1 {
				t.Errorf("changes(0) after the refused put and the next one: %+v, %v, want a note %v", notes, err, tt.noteStored)
			}
			if k, err := store.keyring(t.Context()); err != nil || (k != nil) != tt.keyringStored {
				t.Errorf("keyring after the refused put and the next one: %+v, %v, want it present %v", k, err, tt.keyringStored)
			}
		})
	}
}

func TestARefusedStatementRollsBackTheWrite(t *testing.T) {
	store := newStoreRefusingInsertsInto(t, "revisions")
	if _, err := store.putNote(t.Context(), noteA, 0, blobOf("x"), 0); err == nil || !strings.HasPrefix(err.Error(), "insert revision: ") {
		t.Errorf("a put whose revision SQLite refuses errored %v, want the refusal at the revision's insert, its step named %q", err, "insert revision: ")
	}
	if notes, err := store.changes(t.Context(), 0); err != nil || len(notes) != 0 {
		t.Errorf("changes(0) after a put whose revision is refused: %+v, %v, want no note: its row is not left without its revision", notes, err)
	}
}

func TestARefusedRollbackDiscardsTheConnection(t *testing.T) {
	store := newTestStore(t, "")
	if _, err := store.db.Exec(`CREATE TEMP TRIGGER roll_back BEFORE INSERT ON revisions BEGIN SELECT RAISE(ROLLBACK, 'rolled back by the trigger'); END`); err != nil {
		t.Fatalf("create trigger: %v", err)
	}
	if _, err := store.putNote(t.Context(), noteA, 0, blobOf("x"), 0); err == nil {
		t.Errorf("a put a trigger rolls back errored %v, want an error", err)
	}
	if res, err := store.putNote(t.Context(), noteA, 0, blobOf("x"), 0); err != nil || res.version != 1 {
		t.Errorf("the put after it: version %d, error %v, want version 1 and no error: the discarded connection's trigger is gone", res.version, err)
	}
}

func TestAPanicInAWriteDiscardsTheConnection(t *testing.T) {
	store := newTestStore(t, "")
	err := func() error {
		defer func() {
			if recovered := recover(); recovered != "in the write" {
				t.Errorf("recovered %v, want the write's panic", recovered)
			}
		}()
		return store.inWriteTransaction(t.Context(), func(*sql.Conn) error { panic("in the write") })
	}()
	if err != nil {
		t.Errorf("a panicking write returned %v, want its panic on through", err)
	}
	if res, err := store.putNote(t.Context(), noteA, 0, blobOf("x"), 0); err != nil || res.version != 1 {
		t.Errorf("the put after a panicking write: version %d, error %v, want version 1 and no error", res.version, err)
	}
}

func TestAWriteWaitsForAnotherWritersLockAtItsBegin(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "notes.db")
	store := newTestStore(t, dbPath)
	// The begin waits the connection's busy timeout for the lock: a short one keeps the wait short.
	if _, err := store.db.Exec(`PRAGMA busy_timeout=50`); err != nil {
		t.Fatalf("shorten the busy timeout: %v", err)
	}
	other, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open a second connection: %v", err)
	}
	defer other.Close()
	if _, lockErr := other.Exec(`BEGIN IMMEDIATE`); lockErr != nil {
		t.Fatalf("take the write lock on the second connection: %v", lockErr)
	}
	err = store.inWriteTransaction(t.Context(), func(*sql.Conn) error { return nil })
	if err == nil || !strings.HasPrefix(err.Error(), "begin: ") {
		t.Errorf("a write transaction begun while another connection holds the write lock errored %v, want the begin to wait for the lock and fail with an error starting %q", err, "begin: ")
	}
}

func TestAWriteIsNotCancelledByItsRequest(t *testing.T) {
	handler := newTestRoutes(newTestStore(t, ""), time.Now().UnixMilli, io.Discard)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	for _, tt := range []struct{ name, path, body, want string }{
		{"note", "/v1/notes/" + noteA, `{"base_version":0,"deleted":false,"blob":"eA=="}`, `{"version":1}`},
		{"keyring", "/v1/keyring", `{"base_version":0,"blob":"eA=="}`, `{}`},
	} {
		recorder := httptest.NewRecorder()
		handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPut, tt.path, strings.NewReader(tt.body)).WithContext(ctx))
		if recorder.Code != http.StatusOK || strings.TrimSpace(recorder.Body.String()) != tt.want {
			t.Errorf("a %s's put whose request is cancelled: status %d body %s, want 200 %s", tt.name, recorder.Code, recorder.Body.String(), tt.want)
		}
	}
}

func TestEachRequestIsLoggedWithItsStatusAndARefusalsReason(t *testing.T) {
	var logged bytes.Buffer
	handler := newTestRoutes(newTestStore(t, ""), time.Now().UnixMilli, &logged)
	const blob = "c2VjcmV0"
	for _, tt := range []struct {
		name, forwardedFor, method, path, body string
		want                                   *regexp.Regexp
	}{
		{"a write", "", http.MethodPut, "/v1/notes/" + noteA, `{"base_version":0,"deleted":false,"blob":"` + blob + `"}`, regexp.MustCompile(`^PUT /v1/notes/` + noteA + ` 200 \d+ms from 192\.0\.2\.1:1234\n$`)},
		{"a refused write", "", http.MethodPut, "/v1/notes/" + noteA, `{"base_version":-1,"deleted":false,"blob":"` + blob + `"}`, regexp.MustCompile(`^PUT /v1/notes/` + noteA + ` 400 \d+ms from 192\.0\.2\.1:1234: base_version must be >= 0\n$`)},
		{"an unknown path", "", http.MethodGet, "/v1/nothing", "", regexp.MustCompile(`^GET /v1/nothing 404 \d+ms from 192\.0\.2\.1:1234\n$`)},
		{"an unknown method", "", http.MethodPost, "/v1/keyring", "", regexp.MustCompile(`^POST /v1/keyring 405 \d+ms from 192\.0\.2\.1:1234\n$`)},
		{"a request caddy forwarded", "203.0.113.7", http.MethodGet, "/healthz", "", regexp.MustCompile(`^GET /healthz 200 \d+ms from 203\.0\.113\.7\n$`)},
	} {
		logged.Reset()
		r := httptest.NewRequest(tt.method, tt.path, strings.NewReader(tt.body))
		if tt.forwardedFor != "" {
			r.Header.Set("X-Forwarded-For", tt.forwardedFor)
		}
		handler.ServeHTTP(httptest.NewRecorder(), r)
		if got := logged.String(); !tt.want.MatchString(got) || strings.Contains(got, blob) {
			t.Errorf("%s logged %q, want a line matching %q and no blob", tt.name, got, tt.want)
		}
	}
}

func TestARouteWritesItsReplyAsUnescapedJSON(t *testing.T) {
	rt := route{newQuietServer(newTestStore(t, "")), func(*http.Request) reply {
		return refuse(http.StatusBadRequest, "base_version must be >= 0")
	}}
	recorder := httptest.NewRecorder()
	rt.ServeHTTP(recorder, httptest.NewRequest(http.MethodPut, "/v1/keyring", nil))
	if recorder.Code != http.StatusBadRequest {
		t.Errorf("a refusal's status: %d, want %d", recorder.Code, http.StatusBadRequest)
	}
	if got, want := recorder.Header().Get("Content-Type"), "application/json"; got != want {
		t.Errorf("a refusal's Content-Type: %q, want %q", got, want)
	}
	if got, want := recorder.Body.String(), `{"error":"base_version must be >= 0"}`+"\n"; got != want {
		t.Errorf("a refusal whose message holds > wrote %q, want %q, the > unescaped", got, want)
	}
}

func TestARequestRefusedBeforeTheStoreRepliesWithItsReason(t *testing.T) {
	s := newQuietServer(newTestStore(t, ""))
	put := putRequest
	over := `{"base_version":0,"deleted":false,"blob":"` + strings.Repeat("A", maxBodyBytes) + `"}`
	for _, tt := range []struct {
		name       string
		handle     func(*http.Request) reply
		r          *http.Request
		wantStatus int
		wantReason string
	}{
		{"a note's id not a UUID", s.handlePutNote, put("/v1/notes/BAD", `{}`), 400, "id must be a lowercase UUID"},
		{"a note's body not JSON", s.handlePutNote, put("/v1/notes/"+noteA, `{x}`), 400, "bad JSON body"},
		{"a note's body over 4 MiB", s.handlePutNote, put("/v1/notes/"+noteA, over), 413, "body over 4 MiB"},
		{"a note's negative base", s.handlePutNote, put("/v1/notes/"+noteA, `{"base_version":-1,"deleted":false,"blob":"eA=="}`), 400, "base_version must be >= 0"},
		{"a delete with a blob", s.handlePutNote, put("/v1/notes/"+noteA, `{"base_version":0,"deleted":true,"blob":"eA=="}`), 400, "blob must be null exactly when deleted is true"},
		{"the keyring's body not JSON", s.handlePutKeyring, put("/v1/keyring", `{x}`), 400, "bad JSON body"},
		{"the keyring's negative base", s.handlePutKeyring, put("/v1/keyring", `{"base_version":-1,"blob":"eA=="}`), 400, "base_version must be >= 0"},
		{"changes with no since", s.handleChanges, httptest.NewRequest(http.MethodGet, "/v1/changes", nil), 400, "since is required"},
		{"changes since a negative", s.handleChanges, httptest.NewRequest(http.MethodGet, "/v1/changes?since=-1", nil), 400, "since must be a non-negative integer"},
	} {
		want := reply{status: tt.wantStatus, body: map[string]string{"error": tt.wantReason}, reason: tt.wantReason}
		if got := tt.handle(tt.r); !reflect.DeepEqual(got, want) {
			t.Errorf("%s: reply %+v, want %+v", tt.name, got, want)
		}
	}
}

func TestAStaleWriteRepliesConflictWithTheStoredVersion(t *testing.T) {
	s := newQuietServer(newTestStore(t, ""))
	s.nowUnixMilli = func() int64 { return 1000 }
	stored := &noteRow{ID: noteA, Version: 1, Seq: 1, Blob: blobOf("x"), UpdatedAt: 1000}
	for _, tt := range []struct {
		name   string
		handle func(*http.Request) reply
		r      *http.Request
		want   reply
	}{
		{"a note's create", s.handlePutNote, putRequest("/v1/notes/"+noteA, `{"base_version":0,"deleted":false,"blob":"eA=="}`), reply{status: 200, body: versionResponse{Version: 1}}},
		{"a note's stale write", s.handlePutNote, putRequest("/v1/notes/"+noteA, `{"base_version":5,"deleted":false,"blob":"eA=="}`), reply{status: 409, body: conflictResponse{Current: stored}, reason: "base_version 5, stored 1"}},
		{"a note's recreate", s.handlePutNote, putRequest("/v1/notes/"+noteA, `{"base_version":0,"deleted":false,"blob":"eA=="}`), reply{status: 409, body: conflictResponse{Current: stored}, reason: "base_version 0, stored 1"}},
		{"a missing note's write with a base", s.handlePutNote, putRequest("/v1/notes/"+noteB, `{"base_version":2,"deleted":true,"blob":null}`), reply{status: 409, body: conflictResponse{}, reason: "base_version 2, stored 0"}},
		{"the keyring's create", s.handlePutKeyring, putRequest("/v1/keyring", `{"base_version":0,"blob":"eA=="}`), reply{status: 200, body: struct{}{}}},
		{"the keyring's stale write", s.handlePutKeyring, putRequest("/v1/keyring", `{"base_version":3,"blob":"eA=="}`), reply{status: 409, body: struct{}{}, reason: "base_version 3, stored 1"}},
	} {
		if got := tt.handle(tt.r); !reflect.DeepEqual(got, tt.want) {
			t.Errorf("%s: reply %+v, want %+v", tt.name, got, tt.want)
		}
	}
}

func TestServeRefusesADatabaseItCannotOpen(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	t.Cleanup(func() {
		if err := listener.Close(); err != nil {
			t.Errorf("close the listener: %v", err)
		}
	})
	dbPath := filepath.Join(t.TempDir(), "missing", "notes.db")
	if err := serve(listener, dbPath); err == nil || !strings.HasPrefix(err.Error(), "open "+dbPath+": ") {
		t.Errorf("serve(%s) in a folder that does not exist = %v, want an error naming the database's path", dbPath, err)
	}
}

// newQuietServer's log goes nowhere: a test of a handler's reply does not read it.
func newQuietServer(store *store) *server {
	return &server{store: store, epoch: newEpoch(), nowUnixMilli: time.Now().UnixMilli, log: log.New(io.Discard, "", 0)}
}

func putRequest(path, body string) *http.Request {
	r := httptest.NewRequest(http.MethodPut, path, strings.NewReader(body))
	r.SetPathValue("id", strings.TrimPrefix(path, "/v1/notes/"))
	return r
}

// storeAfterARefusedWrite's connection is the one the refused write rolled back: the pool keeps it.
func storeAfterARefusedWrite(t *testing.T) *store {
	t.Helper()
	store := newStoreRefusingInsertsInto(t, "revisions")
	if _, err := store.putNote(t.Context(), noteA, 0, blobOf("x"), 0); err == nil {
		t.Fatalf("a put whose revision SQLite refuses errored %v, want an error", err)
	}
	return store
}

func storeWithoutANotesTable(t *testing.T) *store {
	t.Helper()
	store := newTestStore(t, "")
	if _, err := store.db.Exec(`DROP TABLE notes`); err != nil {
		t.Fatalf("drop notes: %v", err)
	}
	return store
}

func newStoreRefusingInsertsInto(t *testing.T, table string) *store {
	t.Helper()
	store := newTestStore(t, "")
	const q = "CREATE TEMP TRIGGER refuse_insert BEFORE INSERT ON "
	if _, err := store.db.Exec(q + table + ` BEGIN SELECT RAISE(ABORT, 'refused by the trigger'); END`); err != nil {
		t.Fatalf("%s%s: %v", q, table, err)
	}
	return store
}

func refusingInsertsInto(table string) func(t *testing.T) *store {
	return func(t *testing.T) *store {
		t.Helper()
		return newStoreRefusingInsertsInto(t, table)
	}
}

func refusingCommitsOf(table string) func(t *testing.T) *store {
	return func(t *testing.T) *store {
		t.Helper()
		return newStoreRefusingCommitsOf(t, table)
	}
}

func TestADiscardedConnectionsReplacementWaitsForALock(t *testing.T) {
	store := newTestStore(t, "")
	func() {
		defer func() {
			if recover() == nil {
				t.Error("the write's panic did not reach its caller")
			}
		}()
		err := store.inWriteTransaction(t.Context(), func(*sql.Conn) error { panic("in the write") })
		t.Errorf("inWriteTransaction returned %v, want its write's panic", err)
	}()
	var timeout int
	if err := store.db.QueryRow(`PRAGMA busy_timeout`).Scan(&timeout); err != nil {
		t.Fatalf("read busy_timeout: %v", err)
	}
	if timeout != 5000 {
		t.Errorf("busy_timeout after a panicking write's connection was discarded: %d ms, want 5000 ms", timeout)
	}
}
