package main

import (
	"database/sql"
	"errors"
	"fmt"

	_ "modernc.org/sqlite"
)

// store serializes every access through one connection: writes cannot race,
// so max(seq)+1 inside the write transaction is safe without a separate lock.
type store struct {
	db *sql.DB
}

func openStore(path string) (*store, error) {
	db, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, fmt.Errorf("open: %w", err)
	}
	db.SetMaxOpenConns(1)
	for _, pragma := range []string{
		"PRAGMA journal_mode=WAL",
		"PRAGMA busy_timeout=5000",
	} {
		if _, err := db.Exec(pragma); err != nil {
			db.Close()
			return nil, fmt.Errorf("%s: %w", pragma, err)
		}
	}
	const schema = `
CREATE TABLE IF NOT EXISTS notes (
  id         TEXT PRIMARY KEY,
  version    INTEGER NOT NULL,
  seq        INTEGER NOT NULL UNIQUE,
  deleted    INTEGER NOT NULL,
  blob       BLOB,
  updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS revisions (
  note_id    TEXT NOT NULL,
  version    INTEGER NOT NULL,
  deleted    INTEGER NOT NULL,
  blob       BLOB,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (note_id, version)
);
CREATE TABLE IF NOT EXISTS keyring (
  id      INTEGER PRIMARY KEY CHECK (id = 1),
  version INTEGER NOT NULL,
  blob    BLOB NOT NULL
);`
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, fmt.Errorf("create schema: %w", err)
	}
	return &store{db: db}, nil
}

func (s *store) close() error { return s.db.Close() }

type noteRow struct {
	ID      string `json:"id"`
	Version int64  `json:"version"`
	// Seq never reaches a response (json:"-"): it is the paging anchor for
	// changes and the ordering key, and the client cursor comes from next.
	Seq       int64  `json:"-"`
	Deleted   bool   `json:"deleted"`
	Blob      []byte `json:"blob"`
	UpdatedAt int64  `json:"updated_at"`
}

const noteColumns = `id, version, seq, deleted, blob, updated_at`

func scanNote(scanner interface{ Scan(...any) error }) (*noteRow, error) {
	var n noteRow
	var deleted int
	var blob []byte
	if err := scanner.Scan(&n.ID, &n.Version, &n.Seq, &deleted, &blob, &n.UpdatedAt); err != nil {
		return nil, err
	}
	n.Deleted = deleted != 0
	// An empty stored blob never occurs (the API rejects the combination), so
	// nil here means SQL NULL, which is exactly the deleted case.
	if len(blob) > 0 {
		n.Blob = blob
	}
	return &n, nil
}

type writeResult struct {
	version  int64
	conflict bool
	current  *noteRow
}

func (s *store) putNote(id string, base int64, deleted bool, blob []byte, now int64) (writeResult, error) {
	var deletedInt int64
	if deleted {
		deletedInt = 1
	}
	tx, err := s.db.Begin()
	if err != nil {
		return writeResult{}, fmt.Errorf("begin: %w", err)
	}
	defer tx.Rollback()

	stored, err := scanNote(tx.QueryRow(`SELECT `+noteColumns+` FROM notes WHERE id = ?`, id))
	switch {
	case errors.Is(err, sql.ErrNoRows):
		if base != 0 {
			// The server database was restored and lost this note.
			return writeResult{conflict: true}, tx.Commit()
		}
		return writeNote(tx, id, 1, deletedInt, now, blob)
	case err != nil:
		return writeResult{}, fmt.Errorf("read note: %w", err)
	}
	if base == 0 || base != stored.Version {
		return writeResult{conflict: true, current: stored}, tx.Commit()
	}
	return writeNote(tx, id, stored.Version+1, deletedInt, now, blob)
}

// writeNote assigns the next seq, upserts the note row, appends its revision
// and commits; the transaction is over when it returns.
func writeNote(tx *sql.Tx, id string, version int64, deletedInt int64, now int64, blob []byte) (writeResult, error) {
	seq, err := nextSeq(tx)
	if err != nil {
		return writeResult{}, err
	}
	if _, err := tx.Exec(
		`INSERT INTO notes (id, version, seq, deleted, blob, updated_at) VALUES (?, ?, ?, ?, ?, ?)
		 ON CONFLICT(id) DO UPDATE SET version = excluded.version, seq = excluded.seq,
		 deleted = excluded.deleted, blob = excluded.blob, updated_at = excluded.updated_at`,
		id, version, seq, deletedInt, blob, now,
	); err != nil {
		return writeResult{}, fmt.Errorf("write note: %w", err)
	}
	if err := insertRevision(tx, id, version, deletedInt, blob, now); err != nil {
		return writeResult{}, err
	}
	return writeResult{version: version}, tx.Commit()
}

func nextSeq(tx *sql.Tx) (int64, error) {
	var seq int64
	if err := tx.QueryRow(`SELECT COALESCE(MAX(seq), 0) + 1 FROM notes`).Scan(&seq); err != nil {
		return 0, fmt.Errorf("next seq: %w", err)
	}
	return seq, nil
}

func insertRevision(tx *sql.Tx, id string, version int64, deleted int64, blob []byte, now int64) error {
	if _, err := tx.Exec(
		`INSERT INTO revisions (note_id, version, deleted, blob, created_at) VALUES (?, ?, ?, ?, ?)`,
		id, version, deleted, blob, now,
	); err != nil {
		return fmt.Errorf("insert revision: %w", err)
	}
	return nil
}

// changesPageSize is the fixed changes page: one value, no client option.
const changesPageSize = 500

func (s *store) changes(since int64) ([]noteRow, error) {
	rows, err := s.db.Query(
		`SELECT `+noteColumns+` FROM notes WHERE seq > ? ORDER BY seq LIMIT ?`, since, changesPageSize,
	)
	if err != nil {
		return nil, fmt.Errorf("query changes: %w", err)
	}
	defer rows.Close()
	notes := []noteRow{}
	for rows.Next() {
		n, err := scanNote(rows)
		if err != nil {
			return nil, fmt.Errorf("scan note: %w", err)
		}
		notes = append(notes, *n)
	}
	return notes, rows.Err()
}

type keyringRow struct {
	Version int64  `json:"version"`
	Blob    []byte `json:"blob"`
}

// rowQuerier is *sql.DB or *sql.Tx.
type rowQuerier interface {
	QueryRow(query string, args ...any) *sql.Row
}

func readKeyring(q rowQuerier) (*keyringRow, error) {
	var k keyringRow
	if err := q.QueryRow(`SELECT version, blob FROM keyring WHERE id = 1`).Scan(&k.Version, &k.Blob); err != nil {
		return nil, fmt.Errorf("read keyring: %w", err)
	}
	return &k, nil
}

func (s *store) getKeyring() (*keyringRow, error) {
	k, err := readKeyring(s.db)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return k, nil
}

type keyringResult struct {
	version        int64
	conflict       bool
	currentVersion int64
}

// errNoKeyring: a PUT keyring with base > 0 arrived while the keyring row is
// missing. The handler answers 400, not 409 with a null current: a database
// restored past the keyring reaches clients as .needsUnlock long before a
// change-password can run, so no client ever sees the old conflict branch.
var errNoKeyring = errors.New("no keyring row")

func (s *store) putKeyring(base int64, blob []byte) (keyringResult, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return keyringResult{}, fmt.Errorf("begin: %w", err)
	}
	defer tx.Rollback()

	stored, err := readKeyring(tx)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		if base != 0 {
			return keyringResult{}, fmt.Errorf("base %d: %w", base, errNoKeyring)
		}
		return writeKeyring(tx, 1, blob)
	case err != nil:
		return keyringResult{}, err
	}
	if base == 0 || base != stored.Version {
		return keyringResult{conflict: true, currentVersion: stored.Version}, tx.Commit()
	}
	return writeKeyring(tx, stored.Version+1, blob)
}

// writeKeyring upserts the single keyring row and commits; the transaction is
// over when it returns.
func writeKeyring(tx *sql.Tx, version int64, blob []byte) (keyringResult, error) {
	if _, err := tx.Exec(
		`INSERT INTO keyring (id, version, blob) VALUES (1, ?, ?)
		 ON CONFLICT(id) DO UPDATE SET version = excluded.version, blob = excluded.blob`,
		version, blob,
	); err != nil {
		return keyringResult{}, fmt.Errorf("write keyring: %w", err)
	}
	return keyringResult{version: version}, tx.Commit()
}
