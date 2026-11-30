package main

// Test fixtures shared by server_test.go (unit tests, which may name the
// store) and acceptance_test.go (build tag acc, HTTP only). The acc tag
// excludes each file from the other's run; this one compiles in both.

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"
)

func newTestServer(t *testing.T, dbPath string) (*httptest.Server, *store) {
	t.Helper()
	return newStampedTestServer(t, dbPath, func() int64 { return time.Now().UnixMilli() })
}

// newStampedTestServer is newTestServer with the clock given: each PUT
// stamps updated_at with the value now returns.
func newStampedTestServer(t *testing.T, dbPath string, now func() int64) (*httptest.Server, *store) {
	t.Helper()
	if dbPath == "" {
		dbPath = filepath.Join(t.TempDir(), "notes.db")
	}
	store, err := openStore(dbPath)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() {
		if closeErr := store.close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	})
	epoch, err := newEpoch()
	if err != nil {
		t.Fatalf("make epoch: %v", err)
	}
	ts := httptest.NewServer((&server{store: store, epoch: epoch, now: now}).routes())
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
