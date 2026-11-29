//go:build !acc

package main

// Unit tests: these name how the server is made (the revisions table, the
// pragmas, the seq column), so they are not acceptance tests. The HTTP-only
// tests live in acceptance_test.go under the acc tag; the fixtures both
// share are in testing_test.go.

import (
	"fmt"
	"testing"
)

func TestRevisionPerWrite(t *testing.T) {
	ts, store := newTestServer(t, "")
	c := client{t, ts}
	putNote(c, noteA, 0, false, blobOf("v1"))
	putNote(c, noteA, 1, false, blobOf("v2"))
	putNote(c, noteA, 2, true, nil)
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
			_, body := c.do("PUT", "/v1/notes/"+id, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("x")})
			if body["version"] != float64(1) {
				errs <- fmt.Errorf("create %d: body %v", i, body)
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
