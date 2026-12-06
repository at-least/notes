package main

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

func newStampedTestServer(t *testing.T, dbPath string, nowUnixMilli func() int64) (*httptest.Server, *store) {
	t.Helper()
	if dbPath == "" {
		dbPath = filepath.Join(t.TempDir(), "notes.db")
	}
	store, err := openStore(dbPath)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() {
		if closeErr := store.db.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	})
	epoch, err := newEpoch()
	if err != nil {
		t.Fatalf("make epoch: %v", err)
	}
	ts := httptest.NewServer((&server{store: store, epoch: epoch, nowUnixMilli: nowUnixMilli}).routes())
	t.Cleanup(ts.Close)
	return ts, store
}

// newClosedStoreServer answers through a server whose store is closed: no request makes a store fail, so a test of those answers starts from one that has.
func newClosedStoreServer(t *testing.T) *httptest.Server {
	t.Helper()
	ts, store := newTestServer(t, "")
	if err := store.db.Close(); err != nil {
		t.Fatalf("close store: %v", err)
	}
	return ts
}

// newServerRefusingCommitsOf answers through a server whose store refuses to commit every insert into table: a TEMP
// trigger on it breaks a deferred foreign key, which SQLite checks at COMMIT and at nothing before.
func newServerRefusingCommitsOf(t *testing.T, table string) (*httptest.Server, *store) {
	t.Helper()
	ts, store := newTestServer(t, "file:"+filepath.Join(t.TempDir(), "notes.db")+"?_pragma=foreign_keys(1)")
	for _, q := range []string{
		`CREATE TEMP TABLE deferred (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES deferred(id) DEFERRABLE INITIALLY DEFERRED)`,
		"CREATE TEMP TRIGGER refuse_commit AFTER INSERT ON " + table + " BEGIN INSERT INTO deferred VALUES (1, 2); END",
	} {
		if _, err := store.db.Exec(q); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	return ts, store
}

type client struct {
	t  *testing.T
	ts *httptest.Server
}

func (c client) do(method, path string, body any) (int, map[string]any) {
	c.t.Helper()
	var raw []byte
	if body != nil {
		var err error
		if raw, err = json.Marshal(body); err != nil {
			c.t.Fatalf("marshal body: %v", err)
		}
	}
	status, parsed, err := c.doRaw(method, path, raw)
	if err != nil {
		c.t.Fatalf("%s %s: %v", method, path, err)
	}
	return status, parsed
}

func (c client) doRaw(method, path string, body []byte) (int, map[string]any, error) {
	req, err := http.NewRequest(method, c.ts.URL+path, bytes.NewReader(body))
	if err != nil {
		return 0, nil, err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return 0, nil, err
	}
	var parsed map[string]any
	if len(raw) > 0 && raw[0] == '{' {
		if err := json.Unmarshal(raw, &parsed); err != nil {
			return 0, nil, err
		}
	}
	return resp.StatusCode, parsed, nil
}

// json.Marshal base64-encodes []byte, which is the wire format.
func blobOf(s string) []byte { return []byte(s) }

const (
	noteA = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
	noteB = "0b79ec50-2222-4fbd-8654-4566a6b1a222"
)

func putNote(c client, id string, base int, blob []byte) (int, map[string]any) {
	c.t.Helper()
	return c.do("PUT", "/v1/notes/"+id, map[string]any{"base_version": base, "deleted": false, "blob": blob})
}

func deleteNote(c client, id string, base int) (int, map[string]any) {
	c.t.Helper()
	return c.do("PUT", "/v1/notes/"+id, map[string]any{"base_version": base, "deleted": true, "blob": nil})
}
