//go:build acc

package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func newTestServer(t *testing.T, dbPath string) *httptest.Server {
	t.Helper()
	return newTestServerOver(t, newTestStore(t, dbPath), time.Now().UnixMilli, io.Discard)
}

func newStampedTestServer(t *testing.T, nowUnixMilli func() int64) *httptest.Server {
	t.Helper()
	return newTestServerOver(t, newTestStore(t, ""), nowUnixMilli, io.Discard)
}

// newTestServerOver serves store; every line the server logs goes to logged.
func newTestServerOver(t *testing.T, store *store, nowUnixMilli func() int64, logged io.Writer) *httptest.Server {
	t.Helper()
	ts := httptest.NewServer(newTestRoutes(store, nowUnixMilli, logged))
	t.Cleanup(ts.Close)
	return ts
}

// No request makes a store fail, so a test of those answers starts from one that has.
func newClosedStoreServer(t *testing.T, logged io.Writer) *httptest.Server {
	t.Helper()
	return newTestServerOver(t, newClosedStore(t), time.Now().UnixMilli, logged)
}

func newServerRefusingCommitsOf(t *testing.T, table string) *httptest.Server {
	t.Helper()
	return newTestServerOver(t, newStoreRefusingCommitsOf(t, table), time.Now().UnixMilli, io.Discard)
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

func putNote(c client, id string, base int, blob []byte) (int, map[string]any) {
	c.t.Helper()
	return c.do("PUT", "/v1/notes/"+id, map[string]any{"base_version": base, "deleted": false, "blob": blob})
}

func deleteNote(c client, id string, base int) (int, map[string]any) {
	c.t.Helper()
	return c.do("PUT", "/v1/notes/"+id, map[string]any{"base_version": base, "deleted": true, "blob": nil})
}
