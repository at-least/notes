//go:build !acc

package main

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"log"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestEachWriteStoresItsRevision(t *testing.T) {
	store := newTestStore(t, "")
	for _, w := range []struct {
		base int64
		blob []byte // nil deletes the note
		at   int64
	}{
		{0, blobOf("v1"), 1000},
		{1, blobOf("v2"), 2000},
		{2, nil, 3000},
	} {
		var err error
		if w.blob == nil {
			_, err = store.deleteNote(t.Context(), noteA, w.base, w.at)
		} else {
			_, err = store.putNote(t.Context(), noteA, w.base, w.blob, w.at)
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
	store := newTestStore(t, "")
	var timeout int
	if err := store.db.QueryRow(`PRAGMA busy_timeout`).Scan(&timeout); err != nil {
		t.Fatalf("read busy_timeout: %v", err)
	}
	if timeout != 5000 {
		t.Errorf("busy_timeout: %d ms, want 5000 ms", timeout)
	}
}

// A failed request's log line names the operation and the step that failed: the 500 says neither, and a refused
// commit reads like a refused statement without its step. A row's own step is named after its operation, so a
// refused note or keyring row names it twice.
func TestAStoreFailureIsLoggedWithItsStep(t *testing.T) {
	const note = `{"base_version":0,"deleted":false,"blob":"eA=="}`
	const keyring = `{"base_version":0,"blob":"eA=="}`
	for _, tt := range []struct {
		name, method, path, body string
		open                     func(t *testing.T) *store
		want                     string // what the log line starts with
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
			handler := newTestRoutes(t, tt.open(t), time.Now().UnixMilli)
			var logged bytes.Buffer
			previousWriter, previousFlags := log.Writer(), log.Flags()
			log.SetOutput(&logged)
			log.SetFlags(0)
			t.Cleanup(func() {
				log.SetOutput(previousWriter)
				log.SetFlags(previousFlags)
			})
			handler.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(tt.method, tt.path, strings.NewReader(tt.body)))
			if got := logged.String(); !strings.HasPrefix(got, tt.want) {
				t.Errorf("%s %s where %s logged %q, want a line starting %q", tt.method, tt.path, tt.name, got, tt.want)
			}
		})
	}
}

// createNote and createKeyring each write their row from nothing and return its version.
func createNote(ctx context.Context, store *store) (int64, error) {
	res, err := store.putNote(ctx, noteA, 0, blobOf("x"), 0)
	return res.version, err
}

func createKeyring(ctx context.Context, store *store) (int64, error) {
	res, err := store.putKeyring(ctx, 0, blobOf("k"))
	return res.version, err
}

// A COMMIT SQLite refuses leaves no transaction open: the refused row stays unread and the next write succeeds.
func TestARefusedCommitRollsBack(t *testing.T) {
	for _, tt := range []struct {
		name           string
		table          string
		refuse, follow func(context.Context, *store) (int64, error)
		// what is stored after both: the refused put's row or the next one's
		notes, keyring bool
	}{
		{"note", "revisions", createNote, createKeyring, false, true},
		{"keyring", "keyring", createKeyring, createNote, true, false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			store := newStoreRefusingCommitsOf(t, tt.table)
			if _, err := tt.refuse(t.Context(), store); err == nil || !strings.HasPrefix(err.Error(), "commit: ") || !strings.Contains(err.Error(), "FOREIGN KEY constraint failed") {
				t.Errorf("a put whose commit is refused errored %v, want the commit's error, prefixed %q", err, "commit: ")
			}
			if version, err := tt.follow(t.Context(), store); err != nil || version != 1 {
				t.Errorf("the put after the refused one: version %d, error %v, want version 1 and no error", version, err)
			}
			notes, err := store.changes(t.Context(), 0)
			if err != nil || (len(notes) == 1) != tt.notes || len(notes) > 1 {
				t.Errorf("changes(0) after the refused put and the next one: %+v, %v, want a note %v", notes, err, tt.notes)
			}
			if k, err := store.keyring(t.Context()); err != nil || (k != nil) != tt.keyring {
				t.Errorf("keyring after the refused put and the next one: %+v, %v, want it present %v", k, err, tt.keyring)
			}
		})
	}
}

// A write's note row and its revision row are one transaction: a statement SQLite refuses rolls back the row the
// write wrote before it.
func TestARefusedStatementRollsBackTheWrite(t *testing.T) {
	store := newStoreRefusingInsertsInto(t, "revisions")
	if _, err := store.putNote(t.Context(), noteA, 0, blobOf("x"), 0); err == nil || !strings.HasPrefix(err.Error(), "insert revision: ") {
		t.Fatalf("a put whose revision SQLite refuses errored %v, want the refusal at the revision's insert", err)
	}
	if notes, err := store.changes(t.Context(), 0); err != nil || len(notes) != 0 {
		t.Errorf("changes(0) after a put whose revision is refused: %+v, %v, want no note: its row is not left without its revision", notes, err)
	}
}

// RAISE(ROLLBACK) has ended the transaction before the store's own ROLLBACK runs, which SQLite then refuses: the
// connection is discarded, and with it the TEMP trigger that connection alone held, so the next put goes through.
func TestARefusedRollbackDiscardsTheConnection(t *testing.T) {
	store := newTestStore(t, "")
	const message = "rolled back by the trigger"
	if _, err := store.db.Exec(`CREATE TEMP TRIGGER roll_back BEFORE INSERT ON revisions BEGIN SELECT RAISE(ROLLBACK, '` + message + `'); END`); err != nil {
		t.Fatalf("create trigger: %v", err)
	}
	if _, err := store.putNote(t.Context(), noteA, 0, blobOf("x"), 0); err == nil || !strings.Contains(err.Error(), message) {
		t.Errorf("a put a trigger rolls back errored %v, want the trigger's %q", err, message)
	}
	if res, err := store.putNote(t.Context(), noteA, 0, blobOf("x"), 0); err != nil || res.version != 1 {
		t.Errorf("the put after it: version %d, error %v, want version 1 and no error: the discarded connection's trigger is gone", res.version, err)
	}
}

// A write that panics leaves no transaction open either: its connection is discarded and the next put goes through.
func TestAPanicInAWriteDiscardsTheConnection(t *testing.T) {
	store := newTestStore(t, "")
	err := func() (err error) {
		defer func() {
			if recovered := recover(); recovered != "in the write" {
				t.Errorf("recovered %v, want the write's panic", recovered)
			}
		}()
		return store.inWriteTransaction(t.Context(), func(rowWriter) error { panic("in the write") })
	}()
	if err != nil {
		t.Errorf("a panicking write returned %v, want its panic on through", err)
	}
	if res, err := store.putNote(t.Context(), noteA, 0, blobOf("x"), 0); err != nil || res.version != 1 {
		t.Errorf("the put after a panicking write: version %d, error %v, want version 1 and no error", res.version, err)
	}
}

// A write transaction takes the database's write lock before its first statement, so one another connection holds
// is waited for at the begin instead of its write failing at once.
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
	err = store.inWriteTransaction(t.Context(), func(rowWriter) error { return nil })
	if err == nil || !strings.HasPrefix(err.Error(), "begin: ") {
		t.Errorf("a write transaction begun while another connection holds the write lock errored %v, want the begin to wait for the lock and fail with an error starting %q", err, "begin: ")
	}
}

// A client gone before its write is answered does not cancel the write.
func TestAWriteIsNotCancelledByItsRequest(t *testing.T) {
	handler := newTestRoutes(t, newTestStore(t, ""), time.Now().UnixMilli)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	for _, tt := range []struct{ name, path, body string }{
		{"note", "/v1/notes/" + noteA, `{"base_version":0,"deleted":false,"blob":"eA=="}`},
		{"keyring", "/v1/keyring", `{"base_version":0,"blob":"eA=="}`},
	} {
		recorder := httptest.NewRecorder()
		handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPut, tt.path, strings.NewReader(tt.body)).WithContext(ctx))
		if recorder.Code != http.StatusOK || strings.TrimSpace(recorder.Body.String()) != `{"version":1}` {
			t.Errorf("a %s's put whose request is cancelled: status %d body %s, want 200 {\"version\":1}", tt.name, recorder.Code, recorder.Body.String())
		}
	}
}

func TestJSONIsNotHTMLEscaped(t *testing.T) {
	recorder := httptest.NewRecorder()
	writeJSON(recorder, http.StatusBadRequest, map[string]string{"error": "a < b & c > d"})
	if got, want := recorder.Body.String(), `{"error":"a < b & c > d"}`+"\n"; got != want {
		t.Errorf("writeJSON of a message holding <, & and > wrote %q, want %q", got, want)
	}
}

// storeWithoutANotesTable is a store whose notes table is gone, as on a damaged database: no put can read its stored row.
func storeWithoutANotesTable(t *testing.T) *store {
	t.Helper()
	store := newTestStore(t, "")
	if _, err := store.db.Exec(`DROP TABLE notes`); err != nil {
		t.Fatalf("drop notes: %v", err)
	}
	return store
}

// newStoreRefusingInsertsInto opens a store whose every insert into table SQLite refuses at the statement, before
// the transaction's commit.
func newStoreRefusingInsertsInto(t *testing.T, table string) *store {
	t.Helper()
	store := newTestStore(t, "")
	const q = "CREATE TEMP TRIGGER refuse_insert BEFORE INSERT ON "
	if _, err := store.db.Exec(q + table + ` BEGIN SELECT RAISE(ABORT, 'refused by the trigger'); END`); err != nil {
		t.Fatalf("%s%s: %v", q, table, err)
	}
	return store
}

// refusingInsertsInto and refusingCommitsOf are the two stores above for a table of broken stores.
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
