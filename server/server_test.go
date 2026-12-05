//go:build !acc

package main

// Unit tests: these name how the server is made (the revisions table, the
// pragmas, the seq column), so they are not acceptance tests. The HTTP-only
// tests live in acceptance_test.go under the acc tag; the fixtures both
// share are in testing_test.go.

import (
	"bytes"
	"fmt"
	"log"
	"strings"
	"testing"
)

func TestRevisionPerWrite(t *testing.T) {
	ts, store := newTestServer(t, "")
	c := client{t, ts}
	putNote(c, noteA, 0, blobOf("v1"))
	putNote(c, noteA, 1, blobOf("v2"))
	deleteNote(c, noteA, 2)
	var count int
	if err := store.db.QueryRow(`SELECT COUNT(*) FROM revisions WHERE note_id = ?`, noteA).Scan(&count); err != nil {
		t.Fatalf("count revisions: %v", err)
	}
	if count != 3 {
		t.Errorf("%d revisions, want 3", count)
	}
	var deleted int
	var blob []byte
	if err := store.db.QueryRow(
		`SELECT deleted, blob FROM revisions WHERE note_id = ? AND version = 3`, noteA,
	).Scan(&deleted, &blob); err != nil {
		t.Fatalf("read revision 3: %v", err)
	}
	if deleted != 1 || blob != nil {
		t.Errorf("revision 3: deleted %d blob %v, want deleted 1, blob null", deleted, blob)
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

func TestConcurrentPutsKeepSeqsUnique(t *testing.T) {
	ts, store := newTestServer(t, "")
	c := client{t, ts}
	const n = 16
	errs := make(chan error, n)
	for i := 0; i < n; i++ {
		go func(i int) {
			id := fmt.Sprintf("0b79ec50-%04x-4fbd-8654-%012x", i, i)
			// doRaw, not do: do fails the test, which only the test's own
			// goroutine may.
			_, body, err := c.doRaw("PUT", "/v1/notes/"+id, []byte(`{"base_version":0,"deleted":false,"blob":"eA=="}`))
			if err != nil {
				errs <- err
				return
			}
			if body["version"] != float64(1) {
				errs <- fmt.Errorf("create %d: body %v, want version 1", i, body)
				return
			}
			errs <- nil
		}(i)
	}
	for i := 0; i < n; i++ {
		if err := <-errs; err != nil {
			t.Error(err)
		}
	}
	var dupes int
	if err := store.db.QueryRow(`SELECT COUNT(*) FROM (SELECT seq FROM notes GROUP BY seq HAVING COUNT(*) > 1)`).Scan(&dupes); err != nil {
		t.Fatalf("count dupes: %v", err)
	}
	if dupes != 0 {
		t.Errorf("%d duplicated seqs, want none", dupes)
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
