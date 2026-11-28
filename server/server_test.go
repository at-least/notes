package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newTestServer(t *testing.T, dbPath string) (*httptest.Server, *store) {
	t.Helper()
	if dbPath == "" {
		dbPath = filepath.Join(t.TempDir(), "notes.db")
	}
	store, err := openStore(dbPath)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() {
		if err := store.close(); err != nil {
			t.Error(err)
		}
	})
	epoch, err := newEpoch()
	if err != nil {
		t.Fatalf("make epoch: %v", err)
	}
	ts := httptest.NewServer((&server{store: store, epoch: epoch}).routes())
	t.Cleanup(ts.Close)
	return ts, store
}

type client struct {
	t  *testing.T
	ts *httptest.Server
}

func (c client) do(method, path string, body any) (int, map[string]any) {
	c.t.Helper()
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			c.t.Fatalf("marshal body: %v", err)
		}
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, c.ts.URL+path, reader)
	if err != nil {
		c.t.Fatalf("new request: %v", err)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		c.t.Fatalf("%s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		c.t.Fatalf("read body: %v", err)
	}
	var parsed map[string]any
	if len(raw) > 0 && raw[0] == '{' {
		if err := json.Unmarshal(raw, &parsed); err != nil {
			c.t.Fatalf("unmarshal %q: %v", raw, err)
		}
	}
	return resp.StatusCode, parsed
}

// json.Marshal base64-encodes []byte, which is the wire format.
func blobOf(s string) []byte { return []byte(s) }

const (
	noteA = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
	noteB = "0b79ec50-2222-4fbd-8654-4566a6b1a222"
)

func putNote(c client, id string, base int, deleted bool, blob []byte) (int, map[string]any) {
	c.t.Helper()
	return c.do("PUT", "/v1/notes/"+id, map[string]any{"base_version": base, "deleted": deleted, "blob": blob})
}

func TestUpdateWithMatchingBaseWritesNewVersion(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, _ := putNote(c, noteA, 0, false, blobOf("v1"))
	if status != 200 {
		t.Fatalf("create: status %d", status)
	}
	status, body := putNote(c, noteA, 1, false, blobOf("v2"))
	if status != 200 {
		t.Fatalf("update with the current version as base: status %d", status)
	}
	if body["version"] != float64(2) {
		t.Fatalf("version: %v, want 2", body["version"])
	}
}

func TestStaleBaseConflictsWithCurrentRow(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	putNote(c, noteA, 0, false, blobOf("v1"))
	putNote(c, noteA, 1, false, blobOf("v2"))
	status, body := putNote(c, noteA, 1, false, blobOf("v3"))
	if status != 409 {
		t.Fatalf("stale base: status %d, want 409", status)
	}
	current, ok := body["current"].(map[string]any)
	if !ok {
		t.Fatalf("current: %v, want the stored row", body["current"])
	}
	if current["version"] != float64(2) {
		t.Fatalf("current version: %v, want 2", current["version"])
	}
	got, err := base64.StdEncoding.DecodeString(current["blob"].(string))
	if err != nil || string(got) != "v2" {
		t.Fatalf("current blob: %q err %v", current["blob"], err)
	}
}

func TestRecreateWithBaseZeroConflicts(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	putNote(c, noteA, 0, false, blobOf("v1"))
	status, body := putNote(c, noteA, 0, false, blobOf("v2"))
	if status != 409 {
		t.Fatalf("recreate with base 0: status %d, want 409", status)
	}
	current, ok := body["current"].(map[string]any)
	if !ok || current["version"] != float64(1) {
		t.Fatalf("current: %v, want version 1", body["current"])
	}
}

func TestUpdateMissingNoteConflictsWithNullCurrent(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, body := putNote(c, noteA, 3, false, blobOf("x"))
	if status != 409 {
		t.Fatalf("missing note with base 3: status %d, want 409", status)
	}
	if body["current"] != nil {
		t.Fatalf("current: %v, want null", body["current"])
	}
}

func TestDeleteMakesBlobNull(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	putNote(c, noteA, 0, false, blobOf("v1"))
	status, _ := putNote(c, noteA, 1, true, nil)
	if status != 200 {
		t.Fatalf("delete: status %d", status)
	}
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d", status)
	}
	notes := body["notes"].([]any)
	if len(notes) != 1 {
		t.Fatalf("notes: %v", notes)
	}
	n := notes[0].(map[string]any)
	if n["deleted"] != true || n["blob"] != nil || n["version"] != float64(2) {
		t.Fatalf("deleted row: %v", n)
	}
}

// An empty blob on a live note is rejected at the door: the driver scans an
// empty stored blob back as nil, indistinguishable from NULL (measured), so
// the store would answer a later read with "blob": null and deleted false —
// breaking "blob is null exactly when deleted is true" from the read side.
// Found by mutation m35; no shipped client sends an empty blob (a note
// encrypts to at least a 28-byte box), but the contract must not depend on
// that.
func TestEmptyBlobWithLiveNoteIs400(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, body := putNote(c, noteA, 0, false, []byte{})
	if status != 400 {
		t.Fatalf("PUT with an empty blob: status %d, want 400 (%v)", status, body)
	}
}

func TestBlobDeletedMismatchIs400(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	for _, req := range []map[string]any{
		{"base_version": 0, "deleted": false, "blob": nil},
		{"base_version": 0, "deleted": true, "blob": blobOf("x")},
	} {
		status, _ := c.do("PUT", "/v1/notes/"+noteA, req)
		if status != 400 {
			t.Fatalf("mismatch %v: status %d", req, status)
		}
	}
}

func TestBadIDsAre400(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	for _, id := range []string{
		strings.ToUpper(noteA), "0B79EC50" + noteA[8:], "short", noteA[:35], "not-a-uuid",
		"xx" + noteA, noteA + "yy",
	} {
		status, _ := c.do("PUT", "/v1/notes/"+id, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("x")})
		if status != 400 {
			t.Fatalf("id %q: status %d, want 400", id, status)
		}
	}
}

func TestChangesRequiresSince(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	for _, q := range []string{"/v1/changes", "/v1/changes?since=-1", "/v1/changes?since=abc"} {
		status, _ := c.do("GET", q, nil)
		if status != 400 {
			t.Fatalf("%s: status %d, want 400", q, status)
		}
	}
}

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
		t.Fatalf("%d revisions, want 3", count)
	}
	var deleted int
	var blob []byte
	if err := store.db.QueryRow(
		`SELECT deleted, blob FROM revisions WHERE note_id = ? AND version = 3`, noteA,
	).Scan(&deleted, &blob); err != nil {
		t.Fatalf("read revision 3: %v", err)
	}
	if deleted != 1 || blob != nil {
		t.Fatalf("revision 3: deleted %d blob %v", deleted, blob)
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

func TestChangesPaging(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	for i := 0; i < 1200; i++ {
		id := fmt.Sprintf("0b79ec50-%04x-4fbd-8654-%012x", i, i)
		status, _ := putNote(c, id, 0, false, blobOf("x"))
		if status != 200 {
			t.Fatalf("create %d: status %d", i, status)
		}
	}
	var since float64
	total := 0
	for page := 0; ; page++ {
		if page > 5 {
			t.Fatal("paging did not end")
		}
		status, body := c.do("GET", fmt.Sprintf("/v1/changes?since=%v", since), nil)
		if status != 200 {
			t.Fatalf("page %d: status %d", page, status)
		}
		notes := body["notes"].([]any)
		if len(notes) > 500 {
			t.Fatalf("page %d has %d notes", page, len(notes))
		}
		total += len(notes)
		since = body["next"].(float64)
		if body["more"] != true {
			break
		}
	}
	if total != 1200 {
		t.Fatalf("total %d, want 1200", total)
	}
	for _, q := range []string{"/v1/changes?since=0", "/v1/changes?since=0&limit=5", "/v1/changes?since=0&limit=abc"} {
		status, body := c.do("GET", q, nil)
		if status != 200 || len(body["notes"].([]any)) != 500 || body["more"] != true {
			t.Fatalf("%s: status %d", q, status)
		}
	}
}

func TestPartialPageSaysNoMore(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	putNote(c, noteA, 0, false, blobOf("x"))
	putNote(c, noteB, 0, false, blobOf("x"))
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d", status)
	}
	if body["more"] != false {
		t.Fatalf("more: %v, want false on a partial page", body["more"])
	}
}

func TestEmptyChangesPageKeepsSince(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	putNote(c, noteA, 0, false, blobOf("x"))
	status, body := c.do("GET", "/v1/changes?since=50", nil)
	if status != 200 {
		t.Fatalf("changes: status %d", status)
	}
	if notes := body["notes"].([]any); len(notes) != 0 {
		t.Fatalf("notes: %v, want none past seq 50", notes)
	}
	if body["next"] != float64(50) {
		t.Fatalf("next: %v, want 50 (since) on an empty page", body["next"])
	}
	if body["more"] != false {
		t.Fatalf("more: %v, want false", body["more"])
	}
}

func TestChangesRowsCarryNoSeq(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	putNote(c, noteA, 0, false, blobOf("x"))
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d", status)
	}
	n := body["notes"].([]any)[0].(map[string]any)
	if _, ok := n["seq"]; ok {
		t.Fatalf("row carries seq: %v", n)
	}
	for _, key := range []string{"id", "version", "deleted", "blob", "updated_at"} {
		if _, ok := n[key]; !ok {
			t.Fatalf("row missing %q: %v", key, n)
		}
	}
	if len(n) != 5 {
		t.Fatalf("row has %d fields: %v", len(n), n)
	}
}

func TestEpochIsSixteenBytesAsHex(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d", status)
	}
	epoch, ok := body["epoch"].(string)
	if !ok {
		t.Fatalf("epoch: %v, want a string", body["epoch"])
	}
	if len(epoch) != 32 {
		t.Fatalf("epoch: %q is %d chars, want 32 hex chars (16 bytes)", epoch, len(epoch))
	}
	for _, r := range epoch {
		if !strings.ContainsRune("0123456789abcdef", r) {
			t.Fatalf("epoch: %q has the non-hex rune %q", epoch, r)
		}
	}
}

func TestEpochChangesOnRestart(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "notes.db")
	ts1, _ := newTestServer(t, dbPath)
	first := client{t, ts1}
	_, body := first.do("GET", "/v1/changes?since=0", nil)
	epoch1 := body["epoch"].(string)
	if epoch1 == "" {
		t.Fatal("empty epoch")
	}
	ts2, _ := newTestServer(t, dbPath)
	second := client{t, ts2}
	_, body = second.do("GET", "/v1/changes?since=0", nil)
	if body["epoch"].(string) == epoch1 {
		t.Fatal("epoch did not change across restarts on the same database")
	}
}

func TestKeyringMissingIs404(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, _ := c.do("GET", "/v1/keyring", nil)
	if status != 404 {
		t.Fatalf("empty keyring: status %d, want 404", status)
	}
}

func TestKeyringMissingWithBaseIs400(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, _ := c.do("PUT", "/v1/keyring", map[string]any{"base_version": 2, "blob": blobOf("x")})
	if status != 400 {
		t.Fatalf("base on a missing keyring: status %d, want 400", status)
	}
}

func TestKeyringCreateReturnsVersionOne(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, body := c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("wrapped")})
	if status != 200 {
		t.Fatalf("create keyring: status %d", status)
	}
	if body["version"] != float64(1) {
		t.Fatalf("version: %v, want 1", body["version"])
	}
}

func TestKeyringRecreateConflictsWithCurrentVersion(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("wrapped")})
	status, body := c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("again")})
	if status != 409 {
		t.Fatalf("recreate: status %d, want 409", status)
	}
	if body["version"] != float64(1) {
		t.Fatalf("conflict version: %v, want 1", body["version"])
	}
}

func TestKeyringStaleBaseConflictsWithCurrentVersion(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("wrapped")})
	status, body := c.do("PUT", "/v1/keyring", map[string]any{"base_version": 5, "blob": blobOf("x")})
	if status != 409 {
		t.Fatalf("stale base: status %d, want 409", status)
	}
	if body["version"] != float64(1) {
		t.Fatalf("conflict version: %v, want 1", body["version"])
	}
}

func TestKeyringGetReturnsCurrentBlob(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("wrapped")})
	c.do("PUT", "/v1/keyring", map[string]any{"base_version": 1, "blob": blobOf("rotated")})
	status, body := c.do("GET", "/v1/keyring", nil)
	if status != 200 {
		t.Fatalf("get: status %d", status)
	}
	if body["version"] != float64(2) {
		t.Fatalf("version: %v, want 2", body["version"])
	}
	got, err := base64.StdEncoding.DecodeString(body["blob"].(string))
	if err != nil || string(got) != "rotated" {
		t.Fatalf("blob: %v err %v", body["blob"], err)
	}
}

func TestKeyringRequiresBlob(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, _ := c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0})
	if status != 400 {
		t.Fatalf("empty blob: status %d, want 400", status)
	}
}

func TestBodyOver4MiBIs413(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	huge := blobOf(strings.Repeat("x", 5<<20))
	status, _ := c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": huge})
	if status != 413 {
		t.Fatalf("status %d, want 413", status)
	}
}

func TestBodyUnder4MiBIsAccepted(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	// A blob of 3,000,000 bytes is exactly 4,000,000 base64 characters on
	// the wire, safely under the 4 MiB body limit.
	big := blobOf(strings.Repeat("x", 3_000_000))
	status, body := c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": big})
	if status != 200 {
		t.Fatalf("a 4,000,002-byte body: status %d, want 200", status)
	}
	if body["version"] != float64(1) {
		t.Fatalf("version: %v, want 1", body["version"])
	}
}

func TestWrongMethodAndPath(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, _ := c.do("POST", "/v1/notes/"+noteA, map[string]any{})
	if status != 405 {
		t.Fatalf("POST note: status %d, want 405", status)
	}
	status, _ = c.do("GET", "/v1/nope", nil)
	if status != 404 {
		t.Fatalf("unknown path: status %d, want 404", status)
	}
}

func TestHealthz(t *testing.T) {
	ts, _ := newTestServer(t, "")
	resp, err := http.Get(ts.URL + "/healthz")
	if err != nil {
		t.Fatalf("healthz: %v", err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read body: %v", err)
	}
	if resp.StatusCode != 200 || string(raw) != "ok\n" {
		t.Fatalf("healthz: status %d body %q", resp.StatusCode, raw)
	}
}

func TestNegativeBaseVersionIs400(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	status, _ := c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": -1, "deleted": false, "blob": blobOf("x")})
	if status != 400 {
		t.Fatalf("note base -1: status %d, want 400", status)
	}
	status, _ = c.do("PUT", "/v1/keyring", map[string]any{"base_version": -1, "blob": blobOf("x")})
	if status != 400 {
		t.Fatalf("keyring base -1: status %d, want 400", status)
	}
}

func TestUpdatedAtStampsEachWrite(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("v1")})
	first := readUpdatedAt(t, c)
	// updated_at is the server clock, not a stub.
	if first < 1_600_000_000_000 {
		t.Fatalf("updated_at %d is not a current epoch-millisecond", first)
	}
	time.Sleep(30 * time.Millisecond)
	c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 1, "deleted": false, "blob": blobOf("v2")})
	second := readUpdatedAt(t, c)
	if second <= first {
		t.Fatalf("updated_at did not move on the second write: %d -> %d", first, second)
	}
}

func readUpdatedAt(t *testing.T, c client) int64 {
	t.Helper()
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d", status)
	}
	notes := body["notes"].([]any)
	if len(notes) != 1 {
		t.Fatalf("notes: %v", notes)
	}
	return int64(notes[0].(map[string]any)["updated_at"].(float64))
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
			t.Fatal(err)
		}
	}
	var dupes int
	if err := store.db.QueryRow(`SELECT COUNT(*) FROM (SELECT seq FROM notes GROUP BY seq HAVING COUNT(*) > 1)`).Scan(&dupes); err != nil {
		t.Fatalf("count dupes: %v", err)
	}
	if dupes != 0 {
		t.Fatalf("%d duplicated seqs", dupes)
	}
}

func TestChangesOrderedBySeq(t *testing.T) {
	ts, _ := newTestServer(t, "")
	c := client{t, ts}
	c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("v1")})
	c.do("PUT", "/v1/notes/"+noteB, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("v1")})
	status, _ := c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 1, "deleted": false, "blob": blobOf("v2")})
	if status != 200 {
		t.Fatalf("update: status %d", status)
	}
	// The update moves noteA past noteB in seq: seq order and insert order
	// differ.
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d", status)
	}
	notes := body["notes"].([]any)
	if len(notes) != 2 || notes[0].(map[string]any)["id"] != noteB || notes[1].(map[string]any)["id"] != noteA {
		t.Fatalf("notes out of seq order: %v", notes)
	}
	if body["next"] != float64(3) {
		t.Fatalf("next: %v, want 3", body["next"])
	}
}

func TestBadJSONIs400(t *testing.T) {
	ts, _ := newTestServer(t, "")
	req, err := http.NewRequest("PUT", ts.URL+"/v1/notes/"+noteA, strings.NewReader("{oops"))
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("do: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 400 {
		t.Fatalf("bad JSON: status %d, want 400", resp.StatusCode)
	}
}
