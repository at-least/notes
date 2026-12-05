//go:build !acc

package main

// Unit tests: these name how the server is made (the revisions table, the
// pragmas, the seq column), so they are not acceptance tests. The HTTP-only
// tests live in acceptance_test.go under the acc tag; the fixtures both
// share are in testing_test.go.

import (
	"bytes"
	"log"
	"reflect"
	"strings"
	"testing"
)

// A revision keeps what its write stored and when: the blob, the deleted
// mark and the server's clock at that write.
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
	// The deleted revision's blob is SQL NULL, which scans as nil.
	want := []revision{
		{1, false, blobOf("v1"), 1000},
		{2, false, blobOf("v2"), 2000},
		{3, true, nil, 3000},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("revisions after two puts and a delete at clock 1000, 2000, 3000:\n got %+v\nwant %+v", got, want)
	}
}

// A client that has read the feed up to any seq finds the next write after
// it: the write takes a seq above every seq given before, also when it
// rewrites the note that held the highest one.
func TestEachWriteTakesASeqAboveEveryEarlierOne(t *testing.T) {
	_, store := newTestServer(t, "")
	var last int64
	for i, w := range []struct {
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
		if w.deleted {
			res, err = store.deleteNote(w.id, w.base, 0)
		} else {
			res, err = store.putNote(w.id, w.base, blobOf("x"), 0)
		}
		if err != nil || res.conflict {
			t.Fatalf("write %d (%s base %d deleted %v) = conflict %v, error %v, want it written", i, w.id, w.base, w.deleted, res.conflict, err)
		}
		after, err := store.changes(last)
		if err != nil {
			t.Fatalf("changes(%d): %v", last, err)
		}
		if len(after) != 1 || after[0].ID != w.id || after[0].Version != w.base+1 || after[0].Seq <= last {
			t.Fatalf("changes(%d) after write %d (%s base %d deleted %v) = %+v, want that note alone at version %d with a seq over %d",
				last, i, w.id, w.base, w.deleted, after, w.base+1, last)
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

// A store read or write that fails (here: the database closed under the
// running handlers) answers 500 with that operation's message; clients
// surface the bodies verbatim.
func TestStoreFailuresAnswer500(t *testing.T) {
	ts, store := newTestServer(t, "")
	c := client{t, ts}
	if err := store.close(); err != nil {
		t.Fatalf("close store: %v", err)
	}
	for _, tt := range []struct {
		name         string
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
			t.Errorf("%s on a closed store: status %d body %v, want 500 {\"error\": %q}", tt.name, status, body, tt.want)
		}
	}
}

// The 500 body names the operation alone, so the log is the only place the
// store's cause is heard.
func TestStoreFailureIsLoggedWithItsCause(t *testing.T) {
	ts, store := newTestServer(t, "")
	c := client{t, ts}
	if err := store.close(); err != nil {
		t.Fatalf("close store: %v", err)
	}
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
