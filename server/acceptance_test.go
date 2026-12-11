//go:build acc

package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestUpdateWithMatchingBaseWritesNewVersion(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	status, _ := putNote(c, noteA, 0, blobOf("v1"))
	if status != 200 {
		t.Fatalf("create: status %d, want 200", status)
	}
	status, body := putNote(c, noteA, 1, blobOf("v2"))
	if status != 200 {
		t.Fatalf("update with the current version as base: status %d, want 200", status)
	}
	if body["version"] != float64(2) {
		t.Errorf("version: %v, want 2", body["version"])
	}
}

func TestStaleBaseConflictsWithCurrentRow(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("v1"))
	putNote(c, noteA, 1, blobOf("v2"))
	status, body := putNote(c, noteA, 1, blobOf("v3"))
	if status != 409 {
		t.Fatalf("stale base: status %d, want 409", status)
	}
	current, ok := body["current"].(map[string]any)
	if !ok {
		t.Fatalf("current: %v, want the stored row", body["current"])
	}
	if current["version"] != float64(2) {
		t.Errorf("current version: %v, want 2", current["version"])
	}
	blobText, ok := current["blob"].(string)
	if !ok {
		t.Fatalf("current blob: %v, want a base64 string", current["blob"])
	}
	got, err := base64.StdEncoding.DecodeString(blobText)
	if err != nil {
		t.Errorf("decode current blob %q: %v", current["blob"], err)
	} else if string(got) != "v2" {
		t.Errorf("current blob: %q, want %q", got, "v2")
	}
}

func TestRecreateWithBaseZeroConflicts(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("v1"))
	status, body := putNote(c, noteA, 0, blobOf("v2"))
	if status != 409 {
		t.Fatalf("recreate with base 0: status %d, want 409", status)
	}
	current, ok := body["current"].(map[string]any)
	if !ok || current["version"] != float64(1) {
		t.Errorf("current: %v, want version 1", body["current"])
	}
}

func TestRecreateOverATombstoneConflictsWithIt(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("v1"))
	if status, _ := deleteNote(c, noteA, 1); status != 200 {
		t.Fatalf("delete: status %d, want 200", status)
	}
	status, body := putNote(c, noteA, 0, blobOf("again"))
	if status != 409 {
		t.Fatalf("create over the tombstone: status %d, want 409", status)
	}
	current, ok := body["current"].(map[string]any)
	if !ok {
		t.Fatalf("current: %v, want the tombstone's row", body["current"])
	}
	if current["version"] != float64(2) || current["deleted"] != true || current["blob"] != nil {
		t.Errorf("current: %v, want the tombstone: version 2, deleted true, blob null", current)
	}
}

func TestDeletedNoteComesBackAtItsNextVersion(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("v1"))
	if status, _ := deleteNote(c, noteA, 1); status != 200 {
		t.Fatalf("delete: status %d, want 200", status)
	}
	status, body := putNote(c, noteA, 2, blobOf("again"))
	if status != 200 || body["version"] != float64(3) {
		t.Fatalf("put over the tombstone at its version: status %d body %v, want 200 with version 3", status, body)
	}
	status, body = c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	notes, ok := body["notes"].([]any)
	if !ok || len(notes) != 1 {
		t.Fatalf("notes: %v, want one row", body["notes"])
	}
	n, ok := notes[0].(map[string]any)
	if !ok {
		t.Fatalf("row 0: %v, want an object", notes[0])
	}
	if n["deleted"] != false || n["version"] != float64(3) {
		t.Errorf("the note back from its tombstone: %v, want deleted false at version 3", n)
	}
	blobText, ok := n["blob"].(string)
	if !ok {
		t.Fatalf("blob: %v, want a base64 string", n["blob"])
	}
	got, err := base64.StdEncoding.DecodeString(blobText)
	if err != nil {
		t.Errorf("decode blob %q: %v", blobText, err)
	} else if string(got) != "again" {
		t.Errorf("blob: %q, want %q", got, "again")
	}
}

func TestMissingNoteWithABaseConflictsWithNullCurrent(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	for _, tt := range []struct {
		deleted bool
		blob    []byte
	}{{false, blobOf("x")}, {true, nil}} {
		status, body := c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 5, "deleted": tt.deleted, "blob": tt.blob})
		if status != 409 {
			t.Fatalf("base 5 on a missing note (deleted %v): status %d, want 409", tt.deleted, status)
		}
		current, ok := body["current"]
		if !ok || current != nil {
			t.Errorf("base 5 on a missing note (deleted %v): current %v (key present %v), want null under the key", tt.deleted, current, ok)
		}
	}
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	if notes, ok := body["notes"].([]any); !ok || len(notes) != 0 {
		t.Errorf("notes: %v, want none after a conflicting write", body["notes"])
	}
}

func TestDeleteMakesBlobNull(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("v1"))
	status, _ := deleteNote(c, noteA, 1)
	if status != 200 {
		t.Fatalf("delete: status %d, want 200", status)
	}
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	notes, ok := body["notes"].([]any)
	if !ok {
		t.Fatalf("notes: %v, want an array", body["notes"])
	}
	if len(notes) != 1 {
		t.Fatalf("notes: %v, want one row", notes)
	}
	n, ok := notes[0].(map[string]any)
	if !ok {
		t.Fatalf("row 0: %v, want an object", notes[0])
	}
	if n["deleted"] != true || n["blob"] != nil || n["version"] != float64(2) {
		t.Errorf("deleted row: %v, want deleted true, blob null, version 2", n)
	}
}

func TestDeleteStampsUpdatedAt(t *testing.T) {
	var stamp atomic.Int64
	stamp.Store(1_700_000_000_000)
	ts := newStampedTestServer(t, func() int64 { return stamp.Add(1) })
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("v1"))
	if status, _ := deleteNote(c, noteA, 1); status != 200 {
		t.Fatalf("delete: status %d, want 200", status)
	}
	if got := readUpdatedAt(t, c); got != 1_700_000_000_002 {
		t.Errorf("deleted row: updated_at %d, want the clock's stamp 1,700,000,000,002", got)
	}
}

func TestLiveNoteReadsDeletedFalse(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("x"))
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	notes, ok := body["notes"].([]any)
	if !ok || len(notes) != 1 {
		t.Fatalf("notes: %v, want one row", body["notes"])
	}
	n, ok := notes[0].(map[string]any)
	if !ok {
		t.Fatalf("row 0: %v, want an object", notes[0])
	}
	if n["deleted"] != false {
		t.Errorf("a live note's row: deleted %v, want false", n["deleted"])
	}
}

func TestEmptyBlobWithLiveNoteIs400(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	status, body := putNote(c, noteA, 0, []byte{})
	if status != 400 || body["error"] != "blob must not be empty" {
		t.Errorf("PUT with an empty blob: status %d body %v, want 400 {\"error\": \"blob must not be empty\"}", status, body)
	}
}

func TestBlobDeletedMismatchIs400(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	for _, req := range []map[string]any{
		{"base_version": 0, "deleted": false, "blob": nil},
		{"base_version": 0, "deleted": true, "blob": blobOf("x")},
	} {
		status, body := c.do("PUT", "/v1/notes/"+noteA, req)
		if status != 400 || body["error"] != "blob must be null exactly when deleted is true" {
			t.Errorf("mismatch %v: status %d body %v, want 400 {\"error\": \"blob must be null exactly when deleted is true\"}", req, status, body)
		}
	}
}

func TestBadIDsAre400(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	for _, id := range []string{
		strings.ToUpper(noteA), "0B79EC50" + noteA[8:], "short", noteA[:35], "not-a-uuid",
		"xx" + noteA, noteA + "yy",
	} {
		status, body := c.do("PUT", "/v1/notes/"+id, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("x")})
		if status != 400 || body["error"] != "id must be a lowercase UUID" {
			t.Errorf("id %q: status %d body %v, want 400 {\"error\": \"id must be a lowercase UUID\"}", id, status, body)
		}
	}
}

func TestChangesRequiresSince(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	for _, tt := range []struct {
		q    string
		want string
	}{
		{"/v1/changes", "since is required"},
		{"/v1/changes?since=-1", "since must be a non-negative integer"},
		{"/v1/changes?since=abc", "since must be a non-negative integer"},
	} {
		status, body := c.do("GET", tt.q, nil)
		if status != 400 || body["error"] != tt.want {
			t.Errorf("GET %s: status %d body %v, want 400 {\"error\": %q}", tt.q, status, body, tt.want)
		}
	}
}

func TestChangesPaging(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	for i := 0; i < 1200; i++ {
		id := fmt.Sprintf("0b79ec50-%04x-4fbd-8654-%012x", i, i)
		status, _ := putNote(c, id, 0, blobOf("x"))
		if status != 200 {
			t.Fatalf("create %d: status %d, want 200", i, status)
		}
	}
	var since float64
	total := 0
	for page := 0; ; page++ {
		if page > 5 {
			t.Fatalf("paging did not end: page %d from since %v still says more after %d notes, want paging over within 6 pages", page, since, total)
		}
		status, body := c.do("GET", fmt.Sprintf("/v1/changes?since=%v", since), nil)
		if status != 200 {
			t.Fatalf("page %d: status %d, want 200", page, status)
		}
		notes, ok := body["notes"].([]any)
		if !ok {
			t.Fatalf("page %d notes: %v, want an array", page, body["notes"])
		}
		if len(notes) > 500 {
			t.Errorf("page %d has %d notes, want at most 500", page, len(notes))
		}
		total += len(notes)
		next, ok := body["next"].(float64)
		if !ok {
			t.Fatalf("page %d next: %v, want a number", page, body["next"])
		}
		since = next
		if body["more"] != true {
			break
		}
	}
	if total != 1200 {
		t.Errorf("paged through %d notes, want 1200", total)
	}
	for _, q := range []string{"/v1/changes?since=0", "/v1/changes?since=0&limit=5", "/v1/changes?since=0&limit=abc"} {
		status, body := c.do("GET", q, nil)
		notes, ok := body["notes"].([]any)
		if status != 200 || !ok || len(notes) != 500 || body["more"] != true {
			t.Errorf("%s: status %d with %d notes (an array %v) and more %v, want 200 with a full 500-note page and more true", q, status, len(notes), ok, body["more"])
		}
	}
}

func TestPartialPageSaysNoMore(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("x"))
	putNote(c, noteB, 0, blobOf("x"))
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	if body["more"] != false {
		t.Errorf("more: %v, want false on a partial page", body["more"])
	}
}

func TestEmptyChangesPageKeepsSince(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("x"))
	status, body := c.do("GET", "/v1/changes?since=50", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	notes, ok := body["notes"].([]any)
	if !ok {
		t.Fatalf("notes: %v, want an array", body["notes"])
	}
	if len(notes) != 0 {
		t.Errorf("notes: %v, want none past seq 50", notes)
	}
	if body["next"] != float64(50) {
		t.Errorf("next: %v, want 50 (since) on an empty page", body["next"])
	}
	if body["more"] != false {
		t.Errorf("more: %v, want false", body["more"])
	}
	const sincePast32Bits = 5_000_000_000
	status, body = c.do("GET", fmt.Sprintf("/v1/changes?since=%d", sincePast32Bits), nil)
	if status != 200 {
		t.Fatalf("changes since 5,000,000,000: status %d, want 200", status)
	}
	notes, ok = body["notes"].([]any)
	if !ok || len(notes) != 0 {
		t.Errorf("notes past 5,000,000,000: %v, want none", body["notes"])
	}
	if body["next"] != float64(sincePast32Bits) {
		t.Errorf("next: %v, want 5,000,000,000 (since) on an empty page", body["next"])
	}
}

func TestChangesRowsCarryNoSeq(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	putNote(c, noteA, 0, blobOf("x"))
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	notes, ok := body["notes"].([]any)
	if !ok || len(notes) == 0 {
		t.Fatalf("notes: %v, want a non-empty array", body["notes"])
	}
	n, ok := notes[0].(map[string]any)
	if !ok {
		t.Fatalf("row 0: %v, want an object", notes[0])
	}
	if _, ok := n["seq"]; ok {
		t.Errorf("row: %v carries seq, want no seq: next is the cursor", n)
	}
	for _, key := range []string{"id", "version", "deleted", "blob", "updated_at"} {
		if _, ok := n[key]; !ok {
			t.Errorf("row: %v has no %q, want id, version, deleted, blob and updated_at", n, key)
		}
	}
	if len(n) != 5 {
		t.Errorf("row: %v has %d fields, want 5: id, version, deleted, blob and updated_at", n, len(n))
	}
}

func TestEpochIsSixteenBytesAsHex(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	epoch, ok := body["epoch"].(string)
	if !ok {
		t.Fatalf("epoch: %v, want a string", body["epoch"])
	}
	if len(epoch) != 32 {
		t.Errorf("epoch: %q is %d chars, want 32 hex chars (16 bytes)", epoch, len(epoch))
	}
	for _, r := range epoch {
		if !strings.ContainsRune("0123456789abcdef", r) {
			t.Errorf("epoch: %q has the non-hex rune %q, want lowercase hex", epoch, r)
			break
		}
	}
}

func TestEpochChangesOnRestart(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "notes.db")
	ts1 := newTestServer(t, dbPath)
	first := client{t, ts1.URL}
	_, body := first.do("GET", "/v1/changes?since=0", nil)
	epoch1, ok := body["epoch"].(string)
	if !ok {
		t.Fatalf("epoch: %v, want a string", body["epoch"])
	}
	if epoch1 == "" {
		t.Fatalf("epoch %q is empty, want a non-empty epoch", epoch1)
	}
	ts2 := newTestServer(t, dbPath)
	second := client{t, ts2.URL}
	_, body = second.do("GET", "/v1/changes?since=0", nil)
	epoch2, ok := body["epoch"].(string)
	if !ok {
		t.Fatalf("epoch after restart: %v, want a string", body["epoch"])
	}
	if epoch2 == epoch1 {
		t.Errorf("epoch %q repeated across restarts on the same database, want a fresh epoch", epoch1)
	}
}

func TestKeyringMissingIs404(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	status, body := c.do("GET", "/v1/keyring", nil)
	if status != 404 || body["error"] != "keyring not set up" {
		t.Errorf("keyring before setup: status %d body %v, want 404 {\"error\": \"keyring not set up\"}", status, body)
	}
}

func TestKeyringMissingWithBaseIs400(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	status, body := c.do("PUT", "/v1/keyring", map[string]any{"base_version": 2, "blob": blobOf("x")})
	if status != 400 || body["error"] != "base_version must be 0 when no keyring exists" {
		t.Errorf("base on a missing keyring: status %d body %v, want 400 {\"error\": \"base_version must be 0 when no keyring exists\"}", status, body)
	}
}

func TestKeyringCreateAnswersAnEmptyObject(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	status, body := c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("wrapped")})
	if status != 200 || body == nil || len(body) != 0 {
		t.Fatalf("create keyring: status %d body %v, want 200 {}", status, body)
	}
	if _, body = c.do("GET", "/v1/keyring", nil); body["version"] != float64(1) {
		t.Errorf("version after create: %v, want 1", body["version"])
	}
}

func TestKeyringRecreateConflictsWithAnEmptyObject(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("wrapped")})
	status, body := c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("again")})
	if status != 409 || body == nil || len(body) != 0 {
		t.Errorf("recreate: status %d body %v, want 409 {}", status, body)
	}
}

func TestKeyringStaleBaseConflictsWithAnEmptyObject(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("wrapped")})
	status, body := c.do("PUT", "/v1/keyring", map[string]any{"base_version": 5, "blob": blobOf("x")})
	if status != 409 || body == nil || len(body) != 0 {
		t.Fatalf("stale base: status %d body %v, want 409 {}", status, body)
	}
	if _, body = c.do("GET", "/v1/keyring", nil); body["version"] != float64(1) {
		t.Errorf("version after the stale put: %v, want 1", body["version"])
	}
}

func TestKeyringGetReturnsCurrentBlob(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("wrapped")})
	c.do("PUT", "/v1/keyring", map[string]any{"base_version": 1, "blob": blobOf("rotated")})
	status, body := c.do("GET", "/v1/keyring", nil)
	if status != 200 {
		t.Fatalf("get: status %d, want 200", status)
	}
	if body["version"] != float64(2) {
		t.Errorf("version: %v, want 2", body["version"])
	}
	blobText, ok := body["blob"].(string)
	if !ok {
		t.Fatalf("keyring blob: %v, want a base64 string", body["blob"])
	}
	got, err := base64.StdEncoding.DecodeString(blobText)
	if err != nil {
		t.Errorf("decode keyring blob %q: %v", body["blob"], err)
	} else if string(got) != "rotated" {
		t.Errorf("keyring blob: %q, want %q", got, "rotated")
	}
}

func TestKeyringRequiresBlob(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	for _, tt := range []struct {
		name string
		body map[string]any
	}{
		{"no blob", map[string]any{"base_version": 0}},
		{"an empty blob", map[string]any{"base_version": 0, "blob": []byte{}}},
	} {
		status, body := c.do("PUT", "/v1/keyring", tt.body)
		if status != 400 || body["error"] != "blob is required" {
			t.Errorf("keyring with %s: status %d body %v, want 400 {\"error\": \"blob is required\"}", tt.name, status, body)
		}
	}
}

func TestBodyOver4MiBIs413(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	huge := blobOf(strings.Repeat("x", 5<<20))
	status, body := c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": huge})
	if status != 413 || body["error"] != "body over 4 MiB" {
		t.Errorf("PUT with a 5 MiB blob: status %d body %v, want 413 {\"error\": \"body over 4 MiB\"}", status, body)
	}
}

func TestBodyUnder4MiBIsAccepted(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	big := blobOf(strings.Repeat("x", 3_000_000))
	status, body := c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": big})
	if status != 200 {
		t.Fatalf("a 4,000,044-byte body: status %d, want 200", status)
	}
	if body["version"] != float64(1) {
		t.Errorf("version: %v, want 1", body["version"])
	}
}

func notePutBodyOfSize(size int) string {
	const fixed = len(`{"base_version":0,"deleted":false,"blob":""}`)
	b64 := size - fixed
	pad := b64 % 4
	blob := make([]byte, (b64-pad)/4*3)
	return `{"base_version":0,` + strings.Repeat(" ", pad) + `"deleted":false,"blob":"` +
		base64.StdEncoding.EncodeToString(blob) + `"}`
}

func TestBodyCapIs4MiBToTheByte(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	status, body, err := c.doRaw("PUT", "/v1/notes/"+noteA, []byte(notePutBodyOfSize(4<<20)))
	if err != nil {
		t.Fatalf("a 4,194,304-byte body: %v", err)
	}
	if status != 200 || body["version"] != float64(1) {
		t.Errorf("a 4,194,304-byte body: status %d body %v, want 200 with version 1", status, body)
	}
	status, body, err = c.doRaw("PUT", "/v1/notes/"+noteB, []byte(notePutBodyOfSize(4<<20+1)))
	if err != nil {
		t.Fatalf("a 4,194,305-byte body: %v", err)
	}
	if status != 413 || body["error"] != "body over 4 MiB" {
		t.Errorf("a 4,194,305-byte body: status %d body %v, want 413 {\"error\": \"body over 4 MiB\"}", status, body)
	}
	req, err := http.NewRequest("PUT", ts.URL+"/v1/notes/"+noteB, strings.NewReader(notePutBodyOfSize(4<<20+1)))
	if err != nil {
		t.Fatalf("a 4,194,305-byte request: %v", err)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("a 4,194,305-byte body: %v", err)
	}
	if err := resp.Body.Close(); err != nil {
		t.Fatalf("close the 413's body: %v", err)
	}
	if resp.Close {
		t.Error("a 4,194,305-byte body's 413 closed the connection, want it kept: the cap reads the body to its end, so the client may send its next request on it")
	}
}

func TestWrongMethodAndPath(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	for _, tt := range []struct{ method, path string }{
		{"POST", "/v1/notes/" + noteA},
		{"PUT", "/v1/changes"},
		{"POST", "/v1/changes"},
		{"POST", "/v1/keyring"},
		{"PUT", "/healthz"},
	} {
		status, _ := c.do(tt.method, tt.path, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("x")})
		if status != 405 {
			t.Errorf("%s %s: status %d, want 405", tt.method, tt.path, status)
		}
	}
	status, _ := c.do("GET", "/v1/nope", nil)
	if status != 404 {
		t.Errorf("unknown path: status %d, want 404", status)
	}
}

func TestHealthz(t *testing.T) {
	ts := newTestServer(t, "")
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
		t.Errorf("healthz: status %d body %q, want 200 and \"ok\\n\"", resp.StatusCode, raw)
	}
}

func TestNegativeBaseVersionIs400(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	status, body := c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": -1, "deleted": false, "blob": blobOf("x")})
	if status != 400 || body["error"] != "base_version must be >= 0" {
		t.Errorf("note base -1: status %d body %v, want 400 {\"error\": \"base_version must be >= 0\"}", status, body)
	}
	status, body = c.do("PUT", "/v1/keyring", map[string]any{"base_version": -1, "blob": blobOf("x")})
	if status != 400 || body["error"] != "base_version must be >= 0" {
		t.Errorf("keyring base -1: status %d body %v, want 400 {\"error\": \"base_version must be >= 0\"}", status, body)
	}
}

func TestUpdatedAtStampsEachWrite(t *testing.T) {
	var stamp atomic.Int64
	stamp.Store(1_700_000_000_000)
	ts := newStampedTestServer(t, func() int64 { return stamp.Add(1) })
	c := client{t, ts.URL}
	c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("v1")})
	if got := readUpdatedAt(t, c); got != 1_700_000_000_001 {
		t.Fatalf("first write: updated_at %d, want the clock's stamp 1,700,000,000,001", got)
	}
	c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 1, "deleted": false, "blob": blobOf("v2")})
	if got := readUpdatedAt(t, c); got != 1_700_000_000_002 {
		t.Errorf("second write: updated_at %d, want the clock's stamp 1,700,000,000,002", got)
	}
}

func TestUpdatedAtIsTheWallClock(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("v1")})
	got := readUpdatedAt(t, c)
	now := time.Now().UnixMilli()
	if got < now-30_000 || got > now+30_000 {
		t.Errorf("updated_at %d is not a current epoch-millisecond (now %d)", got, now)
	}
}

func readUpdatedAt(t *testing.T, c client) int64 {
	t.Helper()
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	notes, ok := body["notes"].([]any)
	if !ok {
		t.Fatalf("notes: %v, want an array", body["notes"])
	}
	if len(notes) != 1 {
		t.Fatalf("notes: %v, want one row", notes)
	}
	n, ok := notes[0].(map[string]any)
	if !ok {
		t.Fatalf("row 0: %v, want an object", notes[0])
	}
	at, ok := n["updated_at"].(float64)
	if !ok {
		t.Fatalf("updated_at: %v, want a number", n["updated_at"])
	}
	return int64(at)
}

func TestChangesOrderedBySeq(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("v1")})
	c.do("PUT", "/v1/notes/"+noteB, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("v1")})
	status, _ := c.do("PUT", "/v1/notes/"+noteA, map[string]any{"base_version": 1, "deleted": false, "blob": blobOf("v2")})
	if status != 200 {
		t.Fatalf("update: status %d, want 200", status)
	}
	// The update moves noteA past noteB: seq order and insert order differ.
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	notes, ok := body["notes"].([]any)
	if !ok || len(notes) != 2 {
		t.Fatalf("notes: %v, want two rows", body["notes"])
	}
	row0, ok := notes[0].(map[string]any)
	if !ok {
		t.Fatalf("row 0: %v, want an object", notes[0])
	}
	row1, ok := notes[1].(map[string]any)
	if !ok {
		t.Fatalf("row 1: %v, want an object", notes[1])
	}
	if row0["id"] != noteB || row1["id"] != noteA {
		t.Errorf("notes out of seq order, want %s then %s: %v", noteB, noteA, notes)
	}
	if body["next"] != float64(3) {
		t.Errorf("next: %v, want 3", body["next"])
	}
}

func TestBadJSONIs400(t *testing.T) {
	ts := newTestServer(t, "")
	for _, path := range []string{"/v1/notes/" + noteA, "/v1/keyring"} {
		req, err := http.NewRequest("PUT", ts.URL+path, strings.NewReader("{oops"))
		if err != nil {
			t.Fatalf("new request %s: %v", path, err)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s: %v", path, err)
		}
		raw, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil {
			t.Fatalf("read body: %v", err)
		}
		var body map[string]any
		if err := json.Unmarshal(raw, &body); err != nil {
			t.Fatalf("unmarshal %q: %v", raw, err)
		}
		if resp.StatusCode != 400 || body["error"] != "bad JSON body" {
			t.Errorf("PUT %s with {oops: status %d body %v, want 400 {\"error\": \"bad JSON body\"}", path, resp.StatusCode, body)
		}
	}
}

func TestJSONContentType(t *testing.T) {
	ts := newTestServer(t, "")
	for _, tt := range []struct {
		path   string
		status int
	}{
		{"/v1/changes?since=0", 200},
		{"/v1/keyring", 404},
	} {
		resp, err := http.Get(ts.URL + tt.path)
		if err != nil {
			t.Fatalf("get %s: %v", tt.path, err)
		}
		raw, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil {
			t.Fatalf("read %s body: %v", tt.path, err)
		}
		if resp.StatusCode != tt.status {
			t.Fatalf("%s: status %d body %q, want %d", tt.path, resp.StatusCode, raw, tt.status)
		}
		if got := resp.Header.Get("Content-Type"); got != "application/json" {
			t.Errorf("%s: Content-Type %q, want application/json", tt.path, got)
		}
	}
}

func TestOneByteBlobRoundTrips(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	status, _ := putNote(c, noteA, 0, blobOf("x"))
	if status != 200 {
		t.Fatalf("create: status %d, want 200", status)
	}
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	notes, ok := body["notes"].([]any)
	if !ok || len(notes) != 1 {
		t.Fatalf("notes: %v, want one row", body["notes"])
	}
	n, ok := notes[0].(map[string]any)
	if !ok {
		t.Fatalf("row 0: %v, want an object", notes[0])
	}
	blobText, ok := n["blob"].(string)
	if !ok {
		t.Fatalf("stored blob: %v, want a base64 string", n["blob"])
	}
	got, err := base64.StdEncoding.DecodeString(blobText)
	if err != nil {
		t.Errorf("decode blob %q: %v", blobText, err)
	} else if string(got) != "x" {
		t.Errorf("stored blob: %q, want %q", got, "x")
	}
}

func TestConcurrentPutsAllSucceedAndAllComeBack(t *testing.T) {
	ts := newTestServer(t, "")
	c := client{t, ts.URL}
	const puts = 16
	ids := make([]string, puts)
	for i := range ids {
		ids[i] = fmt.Sprintf("0b79ec50-%04x-4fbd-8654-%012x", i, i)
	}
	errs := make([]error, puts)
	var wg sync.WaitGroup
	for i := range ids {
		wg.Add(1)
		go func() {
			defer wg.Done()
			status, body, err := c.doRaw("PUT", "/v1/notes/"+ids[i], []byte(`{"base_version":0,"deleted":false,"blob":"eA=="}`))
			switch {
			case err != nil:
				errs[i] = err
			case status != 200 || body["version"] != float64(1):
				errs[i] = fmt.Errorf("create %s: status %d body %v, want 200 with version 1", ids[i], status, body)
			}
		}()
	}
	wg.Wait()
	for _, err := range errs {
		if err != nil {
			t.Error(err)
		}
	}
	status, body := c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes: status %d, want 200", status)
	}
	notes, ok := body["notes"].([]any)
	if !ok {
		t.Fatalf("notes: %v, want an array", body["notes"])
	}
	if len(notes) != puts {
		t.Fatalf("changes holds %d notes, want %d", len(notes), puts)
	}
	seen := map[string]bool{}
	for _, note := range notes {
		n, ok := note.(map[string]any)
		if !ok {
			t.Fatalf("row %v, want an object", note)
		}
		id, ok := n["id"].(string)
		if !ok {
			t.Fatalf("row id: %v, want a string", n["id"])
		}
		seen[id] = true
	}
	for _, id := range ids {
		if !seen[id] {
			t.Errorf("note %s is missing from the changes feed: %v", id, notes)
		}
	}
}

func TestARefusedCommitDoesNotRefuseTheNextWrite(t *testing.T) {
	ts := newServerRefusingCommitsOf(t, "revisions")
	c := client{t, ts.URL}
	status, body := putNote(c, noteA, 0, blobOf("x"))
	if status != 500 || len(body) != 1 || body["error"] != "write note" {
		t.Fatalf("a put whose commit is refused: status %d body %v, want 500 {\"error\": \"write note\"}", status, body)
	}
	status, body = c.do("PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("k")})
	if status != 200 || body == nil || len(body) != 0 {
		t.Errorf("the keyring's put right after: status %d body %v, want 200 {}", status, body)
	}
	status, body = c.do("GET", "/v1/changes?since=0", nil)
	if status != 200 {
		t.Fatalf("changes after the refused put: status %d, want 200", status)
	}
	if notes, ok := body["notes"].([]any); !ok || len(notes) != 0 {
		t.Errorf("changes after the refused put: notes %v, want none: the refused row is not stored", body["notes"])
	}
}

func TestStoreFailuresAnswer500(t *testing.T) {
	c := client{t, newClosedStoreServer(t, io.Discard).URL}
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
			t.Errorf("%s on a failed store: status %d body %v, want 500 {\"error\": %q}", tt.operation, status, body, tt.want)
		}
	}
}

func TestStoreFailureIsLoggedWithItsCause(t *testing.T) {
	logged := newLogLines()
	c := client{t, newClosedStoreServer(t, logged).URL}
	for _, tt := range []struct {
		operation    string
		method, path string
		body         map[string]any
	}{
		{"read changes", "GET", "/v1/changes?since=0", nil},
		{"write note", "PUT", "/v1/notes/" + noteA, map[string]any{"base_version": 0, "deleted": false, "blob": blobOf("x")}},
		{"write note", "PUT", "/v1/notes/" + noteA, map[string]any{"base_version": 0, "deleted": true, "blob": nil}},
		{"read keyring", "GET", "/v1/keyring", nil},
		{"write keyring", "PUT", "/v1/keyring", map[string]any{"base_version": 0, "blob": blobOf("x")}},
	} {
		c.do(tt.method, tt.path, tt.body)
		// The store's line comes first; the request's own line follows it.
		got, requestLine := logged.next(t), logged.next(t)
		if !strings.HasPrefix(requestLine, tt.method+" ") {
			t.Errorf("%s %s on a failed store logged %q second, want the request's own line", tt.method, tt.path, requestLine)
		}
		if !strings.HasPrefix(got, tt.operation+": ") || !strings.HasSuffix(got, ": sql: database is closed") {
			t.Errorf("%s %s on a failed store logged %q first, want a line \"%s: <what failed>: sql: database is closed\"", tt.method, tt.path, got, tt.operation)
		}
	}
}

func TestEachRequestLeavesOneLogLine(t *testing.T) {
	logged := newLogLines()
	c := client{t, newTestServerOver(t, newTestStore(t, ""), time.Now().UnixMilli, logged).URL}
	const blob = "c2VjcmV0"
	const caddy = "203.0.113.7"
	for _, tt := range []struct{ name, forwardedFor, method, path, body, want string }{
		{
			"a write", caddy, "PUT", "/v1/notes/" + noteA, `{"base_version":0,"deleted":false,"blob":"` + blob + `"}`,
			`^PUT /v1/notes/` + noteA + ` 200 \d+ms from 203\.0\.113\.7$`,
		},
		{
			"a stale write", caddy, "PUT", "/v1/notes/" + noteA, `{"base_version":5,"deleted":false,"blob":"` + blob + `"}`,
			`^PUT /v1/notes/` + noteA + ` 409 \d+ms from 203\.0\.113\.7: base_version 5, stored 1$`,
		},
		{
			"a refused write", caddy, "PUT", "/v1/notes/" + noteA, `{"base_version":-1,"deleted":false,"blob":"` + blob + `"}`,
			`^PUT /v1/notes/` + noteA + ` 400 \d+ms from 203\.0\.113\.7: base_version must be >= 0$`,
		},
		{
			"the keyring's create", caddy, "PUT", "/v1/keyring", `{"base_version":0,"blob":"` + blob + `"}`,
			`^PUT /v1/keyring 200 \d+ms from 203\.0\.113\.7$`,
		},
		{
			"a stale keyring write", caddy, "PUT", "/v1/keyring", `{"base_version":3,"blob":"` + blob + `"}`,
			`^PUT /v1/keyring 409 \d+ms from 203\.0\.113\.7: base_version 3, stored 1$`,
		},
		{"an unknown path", caddy, "GET", "/v1/nothing", "", `^GET /v1/nothing 404 \d+ms from 203\.0\.113\.7$`},
		{"an unknown method", caddy, "POST", "/v1/keyring", "", `^POST /v1/keyring 405 \d+ms from 203\.0\.113\.7$`},
		{"a request caddy did not forward", "", "GET", "/healthz", "", `^GET /healthz 200 \d+ms from 127\.0\.0\.1:\d+$`},
	} {
		if _, _, err := c.doFrom(tt.forwardedFor, tt.method, tt.path, []byte(tt.body)); err != nil {
			t.Fatalf("%s: %v", tt.name, err)
		}
		got := logged.next(t)
		if !regexp.MustCompile(tt.want).MatchString(got) || strings.Contains(got, blob) {
			t.Errorf("%s logged %q, want a line matching %q and no blob", tt.name, got, tt.want)
		}
	}
}

func TestRefusalsAreNotHTMLEscaped(t *testing.T) {
	ts := newTestServer(t, "")
	req, err := http.NewRequest("PUT", ts.URL+"/v1/keyring", strings.NewReader(`{"base_version":-1,"blob":"eA=="}`))
	if err != nil {
		t.Fatal(err)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("put keyring: %v", err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read body: %v", err)
	}
	if got, want := string(raw), `{"error":"base_version must be >= 0"}`+"\n"; got != want {
		t.Errorf("a refusal whose message holds > answered %q, want %q", got, want)
	}
}

func TestServeStampsMillisecondsAndAFreshEpochPerStart(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "notes.db")
	first := serveForTest(t, dbPath)
	if status, _ := putNote(first, noteA, 0, blobOf("v1")); status != 200 {
		t.Fatalf("create: status %d, want 200", status)
	}
	now := time.Now().UnixMilli()
	if got := readUpdatedAt(t, first); got < now-30_000 || got > now+30_000 {
		t.Errorf("updated_at %d is not the wall clock in unix ms (now %d)", got, now)
	}
	epochOf := func(c client) string {
		t.Helper()
		_, body := c.do("GET", "/v1/changes?since=0", nil)
		epoch, ok := body["epoch"].(string)
		if !ok || !regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(epoch) {
			t.Fatalf("epoch: %v, want 32 lowercase hex chars", body["epoch"])
		}
		return epoch
	}
	epoch1 := epochOf(first)
	if epoch2 := epochOf(serveForTest(t, dbPath)); epoch2 == epoch1 {
		t.Errorf("a second start over the same database answered the first's epoch %q, want a fresh one", epoch1)
	}
}

func TestTwoServersOnOneDatabaseAnswerEveryWrite(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "notes.db")
	servers := []client{{t, newTestServer(t, dbPath).URL}, {t, newTestServer(t, dbPath).URL}}
	const puts = 32
	errs := make([]error, puts)
	ids := make([]string, puts)
	var wg sync.WaitGroup
	for i := range ids {
		ids[i] = fmt.Sprintf("0b79ec50-%04x-4fbd-8654-%012x", i, i)
		wg.Add(1)
		go func() {
			defer wg.Done()
			status, body, err := servers[i%2].doRaw("PUT", "/v1/notes/"+ids[i], []byte(`{"base_version":0,"deleted":false,"blob":"eA=="}`))
			switch {
			case err != nil:
				errs[i] = err
			case status != 200 || body["version"] != float64(1):
				errs[i] = fmt.Errorf("create %s on server %d: status %d body %v, want 200 with version 1", ids[i], i%2, status, body)
			}
		}()
	}
	wg.Wait()
	for _, err := range errs {
		if err != nil {
			t.Error(err)
		}
	}
	_, body := servers[0].do("GET", "/v1/changes?since=0", nil)
	if notes, ok := body["notes"].([]any); !ok || len(notes) != puts {
		t.Errorf("changes after both servers' writes: %d rows, want %d", len(notes), puts)
	}
}

func TestServeClosesItsDatabaseWhenItStops(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "notes.db")
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	served := make(chan error, 1)
	go func() { served <- serve(listener, dbPath) }()
	if status, _ := putNote(client{t, "http://" + listener.Addr().String()}, noteA, 0, blobOf("v1")); status != 200 {
		t.Fatalf("create: status %d, want 200", status)
	}
	if _, err := os.Stat(dbPath + "-wal"); err != nil {
		t.Fatalf("the served database kept no -wal file to begin with: %v", err)
	}
	if err := listener.Close(); err != nil {
		t.Fatalf("close the listener: %v", err)
	}
	if err := <-served; !errors.Is(err, net.ErrClosed) {
		t.Fatalf("serve returned %v once its listener closed, want %v", err, net.ErrClosed)
	}
	if _, err := os.Stat(dbPath + "-wal"); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("after serve stopped, %s-wal still exists (stat: %v): the database was left open", filepath.Base(dbPath), err)
	}
}
