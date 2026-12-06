//go:build !acc

package main

import (
	"bytes"
	"context"
	"errors"
	"log"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
)

func TestRevisionPerWrite(t *testing.T) {
	var clock int64
	ts, store := newStampedTestServer(t, "", func() int64 {
		clock += 1000
		return clock
	})
	c := client{t, ts}
	putNote(c, noteA, 0, blobOf("v1"))
	putNote(c, noteA, 1, blobOf("v2"))
	deleteNote(c, noteA, 2)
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
	_, store := newTestServer(t, "")
	for _, blob := range [][]byte{{}, nil} {
		if _, err := store.putNote(t.Context(), noteA, 0, blob, 0); !errors.Is(err, errEmptyBlob) {
			t.Errorf("putNote(%s, 0, a blob of %d bytes, 0) error %v, want errEmptyBlob", noteA, len(blob), err)
		}
	}
	if notes, err := store.changes(t.Context(), 0); err != nil || len(notes) != 0 {
		t.Errorf("changes(0) after a refused put: %+v, %v, want no note and no error", notes, err)
	}
}

func TestEachWriteTakesASeqAboveEveryEarlierOne(t *testing.T) {
	_, store := newTestServer(t, "")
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

func TestStoreOpensWithWalAndBusyTimeout(t *testing.T) {
	_, store := newTestServer(t, "")
	var mode string
	if err := store.db.QueryRow(`PRAGMA journal_mode`).Scan(&mode); err != nil {
		t.Fatalf("read journal_mode: %v", err)
	}
	if mode != "wal" {
		t.Errorf("journal_mode: %q, want wal", mode)
	}
	var timeout int
	if err := store.db.QueryRow(`PRAGMA busy_timeout`).Scan(&timeout); err != nil {
		t.Fatalf("read busy_timeout: %v", err)
	}
	if timeout != 5000 {
		t.Errorf("busy_timeout: %d, want 5000", timeout)
	}
}

func TestStoreFailuresAnswer500(t *testing.T) {
	c := client{t, newClosedStoreServer(t)}
	for _, tt := range []struct {
		operation    string
		method, path string
		body         map[string]any
		want         string
	}{
		{"changes", "GET", "/v1/changes?since=0", nil, "read changes"},
		{"put note", "PUT", "/v1/notes/" + noteA, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("x")}, "write note"},
		{"get keyring", "GET", "/v1/keyring", nil, "read keyring"},
		{"put keyring", "PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("x")}, "write keyring"},
	} {
		status, body := c.do(tt.method, tt.path, tt.body)
		if status != 500 || len(body) != 1 || body["error"] != tt.want {
			t.Errorf("%s on a closed store: status %d body %v, want 500 {\"error\": %q}", tt.operation, status, body, tt.want)
		}
	}
}

// A deferred foreign key is checked at COMMIT, and at nothing before it.
func TestAFailedCommitIsLoggedWithItsStep(t *testing.T) {
	ts, _ := newServerRefusingCommitsOf(t, "revisions")
	var logged bytes.Buffer
	previousWriter, previousFlags := log.Writer(), log.Flags()
	log.SetOutput(&logged)
	log.SetFlags(0)
	t.Cleanup(func() {
		log.SetOutput(previousWriter)
		log.SetFlags(previousFlags)
	})
	client{t, ts}.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("x")})
	if got := logged.String(); !strings.HasPrefix(got, "write note: commit: ") {
		t.Errorf("a write whose commit fails logged %q, want a line starting %q", got, "write note: commit: ")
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
			_, store := newServerRefusingCommitsOf(t, tt.table)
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

// RAISE(ROLLBACK) has ended the transaction before the store's own ROLLBACK runs, which SQLite then refuses: the
// connection is discarded, and with it the TEMP trigger that connection alone held, so the next put goes through.
func TestARefusedRollbackDiscardsTheConnection(t *testing.T) {
	_, store := newTestServer(t, "")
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
	_, store := newTestServer(t, "")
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

// A client gone before its write is answered does not cancel the write.
func TestAWriteIsNotCancelledByItsRequest(t *testing.T) {
	ts, _ := newTestServer(t, "")
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	for _, tt := range []struct{ name, path, body string }{
		{"note", "/v1/notes/" + noteA, `{"base_version":0,"deleted":false,"blob":"eA=="}`},
		{"keyring", "/v1/keyring", `{"base_version":0,"blob":"eA=="}`},
	} {
		recorder := httptest.NewRecorder()
		ts.Config.Handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPut, tt.path, strings.NewReader(tt.body)).WithContext(ctx))
		if recorder.Code != http.StatusOK || strings.TrimSpace(recorder.Body.String()) != `{"version":1}` {
			t.Errorf("a %s's put whose request is cancelled: status %d body %s, want 200 {\"version\":1}", tt.name, recorder.Code, recorder.Body.String())
		}
	}
}

func TestStoreFailureIsLoggedWithItsCause(t *testing.T) {
	c := client{t, newClosedStoreServer(t)}
	var logged bytes.Buffer
	previous := log.Writer()
	log.SetOutput(&logged)
	t.Cleanup(func() { log.SetOutput(previous) })
	for _, tt := range []struct {
		method, path string
		body         map[string]any
		want         string
	}{
		{"GET", "/v1/changes?since=0", nil, "read changes: "},
		{"PUT", "/v1/notes/" + noteA, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("x")}, "write note: "},
		{"PUT", "/v1/notes/" + noteA, map[string]any{"base_version": 1, "deleted": true, "blob": nil}, "write note: "},
		{"GET", "/v1/keyring", nil, "read keyring: "},
		{"PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("x")}, "write keyring: "},
	} {
		logged.Reset()
		c.do(tt.method, tt.path, tt.body)
		const cause = "sql: database is closed"
		if got := logged.String(); !strings.Contains(got, tt.want) || !strings.Contains(got, cause) {
			t.Errorf("%s %s on a closed store logged %q, want %q and %q", tt.method, tt.path, got, tt.want, cause)
		}
	}
}
