package main

import (
	"net/http"
	"path/filepath"
	"testing"
)

// newTestStore opens a store of its own: a new database at dbPath, or one in a directory of the test's own.
func newTestStore(t *testing.T, dbPath string) *store {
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
	return store
}

// newTestRoutes is the server's routes over store and its clock, answering in process.
func newTestRoutes(t *testing.T, store *store, nowUnixMilli func() int64) http.Handler {
	t.Helper()
	epoch, err := newEpoch()
	if err != nil {
		t.Fatalf("make epoch: %v", err)
	}
	return (&server{store: store, epoch: epoch, nowUnixMilli: nowUnixMilli}).routes()
}

// newClosedStore is a store no statement can run on.
func newClosedStore(t *testing.T) *store {
	t.Helper()
	store := newTestStore(t, "")
	closeStore(t, store)
	return store
}

func closeStore(t *testing.T, store *store) {
	t.Helper()
	if err := store.db.Close(); err != nil {
		t.Fatalf("close store: %v", err)
	}
}

// newStoreRefusingCommitsOf opens a store that refuses to commit every insert into table: a TEMP trigger on it breaks
// a deferred foreign key, which SQLite checks at COMMIT and at nothing before.
func newStoreRefusingCommitsOf(t *testing.T, table string) *store {
	t.Helper()
	store := newTestStore(t, "file:"+filepath.Join(t.TempDir(), "notes.db")+"?_pragma=foreign_keys(1)")
	for _, q := range []string{
		`CREATE TEMP TABLE deferred (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES deferred(id) DEFERRABLE INITIALLY DEFERRED)`,
		"CREATE TEMP TRIGGER refuse_commit AFTER INSERT ON " + table + " BEGIN INSERT INTO deferred VALUES (1, 2); END",
	} {
		if _, err := store.db.Exec(q); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	return store
}

// json.Marshal base64-encodes []byte, which is the wire format.
func blobOf(s string) []byte { return []byte(s) }

const (
	noteA = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
	noteB = "0b79ec50-2222-4fbd-8654-4566a6b1a222"
)
