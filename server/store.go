package main

import (
	"database/sql"
	"errors"
	"fmt"

	_ "modernc.org/sqlite"
)

// One connection serializes every access: max(seq)+1 inside the write transaction needs no lock.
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
	ID        string `json:"id"`
	Version   int64  `json:"version"`
	Seq       int64  `json:"-"`
	Deleted   bool   `json:"deleted"`
	Blob      []byte `json:"blob"`
	UpdatedAt int64  `json:"updated_at"`
}

const noteColumns = `id, version, seq, deleted, blob, updated_at`

type rowScanner interface {
	Scan(...any) error
}

var (
	_ rowScanner = (*sql.Row)(nil)
	_ rowScanner = (*sql.Rows)(nil)
)

func scanNote(scanner rowScanner) (*noteRow, error) {
	var n noteRow
	var deleted int
	var blob []byte
	if err := scanner.Scan(&n.ID, &n.Version, &n.Seq, &deleted, &blob, &n.UpdatedAt); err != nil {
		return nil, err
	}
	n.Deleted = deleted != 0
	if len(blob) > 0 {
		n.Blob = blob
	}
	return &n, nil
}

type putResult[T any] struct {
	version  int64
	conflict bool
	current  *T
}

func putWithBase[T any](
	s *store,
	base int64,
	read func(rowQuerier) (*T, int64, error),
	write func(rowWriter, int64) error,
) (putResult[T], error) {
	tx, err := s.db.Begin()
	if err != nil {
		return putResult[T]{}, fmt.Errorf("begin: %w", err)
	}
	defer tx.Rollback()

	stored, version, err := read(tx)
	if err != nil {
		return putResult[T]{}, err
	}
	if base != version {
		return putResult[T]{conflict: true, current: stored}, tx.Commit()
	}
	if err := write(tx, version+1); err != nil {
		return putResult[T]{}, err
	}
	return putResult[T]{version: version + 1}, tx.Commit()
}

func readNote(q rowQuerier, id string) (*noteRow, int64, error) {
	n, err := scanNote(q.QueryRow(`SELECT `+noteColumns+` FROM notes WHERE id = ?`, id))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, 0, nil
	}
	if err != nil {
		return nil, 0, fmt.Errorf("read note: %w", err)
	}
	return n, n.Version, nil
}

func (s *store) putNote(id string, base int64, blob []byte, nowUnixMilli int64) (putResult[noteRow], error) {
	return s.writeNoteWithBase(id, base, false, blob, nowUnixMilli)
}

func (s *store) deleteNote(id string, base int64, nowUnixMilli int64) (putResult[noteRow], error) {
	return s.writeNoteWithBase(id, base, true, nil, nowUnixMilli)
}

func (s *store) writeNoteWithBase(id string, base int64, deleted bool, blob []byte, nowUnixMilli int64) (putResult[noteRow], error) {
	return putWithBase(s, base,
		func(q rowQuerier) (*noteRow, int64, error) { return readNote(q, id) },
		func(tx rowWriter, version int64) error {
			return writeNote(tx, id, version, deleted, blob, nowUnixMilli)
		},
	)
}

func writeNote(tx rowWriter, id string, version int64, deleted bool, blob []byte, nowUnixMilli int64) error {
	var deletedInt int64
	if deleted {
		deletedInt = 1
	}
	seq, err := nextSeq(tx)
	if err != nil {
		return err
	}
	if _, err := tx.Exec(
		`INSERT INTO notes (id, version, seq, deleted, blob, updated_at) VALUES (?, ?, ?, ?, ?, ?)
		 ON CONFLICT(id) DO UPDATE SET version = excluded.version, seq = excluded.seq,
		 deleted = excluded.deleted, blob = excluded.blob, updated_at = excluded.updated_at`,
		id, version, seq, deletedInt, blob, nowUnixMilli,
	); err != nil {
		return fmt.Errorf("write note: %w", err)
	}
	return insertRevision(tx, id, version, deletedInt, blob, nowUnixMilli)
}

func nextSeq(tx rowQuerier) (int64, error) {
	var seq int64
	if err := tx.QueryRow(`SELECT COALESCE(MAX(seq), 0) + 1 FROM notes`).Scan(&seq); err != nil {
		return 0, fmt.Errorf("next seq: %w", err)
	}
	return seq, nil
}

func insertRevision(tx rowWriter, id string, version int64, deleted int64, blob []byte, nowUnixMilli int64) error {
	if _, err := tx.Exec(
		`INSERT INTO revisions (note_id, version, deleted, blob, created_at) VALUES (?, ?, ?, ?, ?)`,
		id, version, deleted, blob, nowUnixMilli,
	); err != nil {
		return fmt.Errorf("insert revision: %w", err)
	}
	return nil
}

const changesPageSize = 500

func (s *store) changes(since int64) ([]noteRow, error) {
	rows, err := s.db.Query(
		`SELECT `+noteColumns+` FROM notes WHERE seq > ? ORDER BY seq LIMIT ?`, since, changesPageSize,
	)
	if err != nil {
		return nil, fmt.Errorf("query changes: %w", err)
	}
	defer rows.Close()
	// Non-nil so an empty page marshals as [] on the wire, not null.
	notes := []noteRow{}
	for rows.Next() {
		n, err := scanNote(rows)
		if err != nil {
			return nil, fmt.Errorf("scan note: %w", err)
		}
		notes = append(notes, *n)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate changes: %w", err)
	}
	return notes, nil
}

type keyringRow struct {
	Version int64  `json:"version"`
	Blob    []byte `json:"blob"`
}

type rowQuerier interface {
	QueryRow(query string, args ...any) *sql.Row
}

var (
	_ rowQuerier = (*sql.DB)(nil)
	_ rowQuerier = (*sql.Tx)(nil)
)

type rowWriter interface {
	rowQuerier
	Exec(query string, args ...any) (sql.Result, error)
}

var _ rowWriter = (*sql.Tx)(nil)

func readKeyring(q rowQuerier) (*keyringRow, int64, error) {
	var k keyringRow
	err := q.QueryRow(`SELECT version, blob FROM keyring WHERE id = 1`).Scan(&k.Version, &k.Blob)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, 0, nil
	}
	if err != nil {
		return nil, 0, fmt.Errorf("read keyring: %w", err)
	}
	return &k, k.Version, nil
}

func (s *store) keyring() (*keyringRow, error) {
	k, _, err := readKeyring(s.db)
	return k, err
}

func (s *store) putKeyring(base int64, blob []byte) (putResult[keyringRow], error) {
	return putWithBase(s, base, readKeyring,
		func(tx rowWriter, version int64) error { return writeKeyring(tx, version, blob) },
	)
}

func writeKeyring(tx rowWriter, version int64, blob []byte) error {
	if _, err := tx.Exec(
		`INSERT INTO keyring (id, version, blob) VALUES (1, ?, ?)
		 ON CONFLICT(id) DO UPDATE SET version = excluded.version, blob = excluded.blob`,
		version, blob,
	); err != nil {
		return fmt.Errorf("write keyring: %w", err)
	}
	return nil
}
