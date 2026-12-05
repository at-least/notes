//go:build acc

package main

import (
	"net/http/httptest"
	"testing"
)

// newClosedStoreServer answers through a server whose store is closed: no request makes a store fail, so a test of those answers starts from one that has.
func newClosedStoreServer(t *testing.T) *httptest.Server {
	t.Helper()
	ts, store := newTestServer(t, "")
	if err := store.close(); err != nil {
		t.Fatalf("close store: %v", err)
	}
	return ts
}
