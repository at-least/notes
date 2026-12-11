package main

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"

	_ "modernc.org/sqlite"
)

type store struct {
	db *sql.DB
}

func openStore(dbPath string) (*store, error) {
	// The busy timeout is set by the driver on every connection it opens: a connection inWriteTransaction discards
	// is replaced by one that also waits 5 s for a lock.
	db, err := sql.Open("sqlite", "file:"+dbPath+"?_pragma=busy_timeout(5000)")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	if _, err := db.Exec("PRAGMA journal_mode=WAL"); err != nil {
		db.Close()
		return nil, fmt.Errorf("PRAGMA journal_mode=WAL: %w", err)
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

func scanNote(scanner rowScanner) (*noteRow, error) {
	var n noteRow
	var deleted int
	if err := scanner.Scan(&n.ID, &n.Version, &n.Seq, &deleted, &n.Blob, &n.UpdatedAt); err != nil {
		return nil, err
	}
	n.Deleted = deleted != 0
	return &n, nil
}

type putResult[T any] struct {
	version  int64
	conflict bool
	current  *T
}

func putWithBase[T any](
	ctx context.Context,
	s *store,
	base int64,
	read func(*sql.Conn) (*T, int64, error),
	write func(*sql.Conn, int64) error,
) (putResult[T], error) {
	var res putResult[T]
	err := s.inWriteTransaction(ctx, func(conn *sql.Conn) error {
		stored, version, err := read(conn)
		if err != nil {
			return err
		}
		if base != version {
			res = putResult[T]{conflict: true, current: stored}
			return nil
		}
		if err := write(conn, version+1); err != nil {
			return err
		}
		res = putResult[T]{version: version + 1}
		return nil
	})
	if err != nil {
		return putResult[T]{}, err
	}
	return res, nil
}

// A *sql.Tx would not do: database/sql marks it done before its COMMIT's result is read, so a COMMIT SQLite refuses
// hands the connection back to the pool still inside its transaction, and the one connection then refuses every later BEGIN.
func (s *store) inWriteTransaction(ctx context.Context, write func(*sql.Conn) error) error {
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return fmt.Errorf("begin: %w", err)
	}
	pooled := false
	defer func() {
		if pooled {
			conn.Close()
			return
		}
		conn.Raw(func(any) error { return driver.ErrBadConn })
	}()
	if _, beginErr := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); beginErr != nil {
		err = fmt.Errorf("begin: %w", beginErr)
	} else if err = write(conn); err == nil {
		if _, commitErr := conn.ExecContext(ctx, "COMMIT"); commitErr != nil {
			err = fmt.Errorf("commit: %w", commitErr)
		}
	}
	if err == nil {
		pooled = true
		return nil
	}
	if _, rolledBack := conn.ExecContext(ctx, "ROLLBACK"); rolledBack == nil {
		pooled = true
	}
	return err
}

func readNote(ctx context.Context, conn *sql.Conn, id string) (*noteRow, int64, error) {
	n, err := scanNote(conn.QueryRowContext(ctx, `SELECT `+noteColumns+` FROM notes WHERE id = ?`, id))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, 0, nil
	}
	if err != nil {
		return nil, 0, fmt.Errorf("read note: %w", err)
	}
	return n, n.Version, nil
}

var errEmptyBlob = errors.New("blob must not be empty")

func (s *store) putNote(ctx context.Context, id string, base int64, blob []byte, nowUnixMilli int64) (putResult[noteRow], error) {
	if len(blob) == 0 {
		return putResult[noteRow]{}, errEmptyBlob
	}
	return s.writeNoteWithBase(ctx, id, base, false, blob, nowUnixMilli)
}

func (s *store) deleteNote(ctx context.Context, id string, base int64, nowUnixMilli int64) (putResult[noteRow], error) {
	return s.writeNoteWithBase(ctx, id, base, true, nil, nowUnixMilli)
}

func (s *store) writeNoteWithBase(ctx context.Context, id string, base int64, deleted bool, blob []byte, nowUnixMilli int64) (putResult[noteRow], error) {
	return putWithBase(ctx, s, base,
		func(conn *sql.Conn) (*noteRow, int64, error) { return readNote(ctx, conn, id) },
		func(conn *sql.Conn, version int64) error {
			return writeNote(ctx, conn, id, version, deleted, blob, nowUnixMilli)
		},
	)
}

func writeNote(ctx context.Context, conn *sql.Conn, id string, version int64, deleted bool, blob []byte, nowUnixMilli int64) error {
	var deletedInt int64
	if deleted {
		deletedInt = 1
	}
	seq, err := nextSeq(ctx, conn)
	if err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx,
		`INSERT INTO notes (id, version, seq, deleted, blob, updated_at) VALUES (?, ?, ?, ?, ?, ?)
		 ON CONFLICT(id) DO UPDATE SET version = excluded.version, seq = excluded.seq,
		 deleted = excluded.deleted, blob = excluded.blob, updated_at = excluded.updated_at`,
		id, version, seq, deletedInt, blob, nowUnixMilli,
	); err != nil {
		return fmt.Errorf("write note: %w", err)
	}
	return insertRevision(ctx, conn, id, version, deletedInt, blob, nowUnixMilli)
}

func nextSeq(ctx context.Context, conn *sql.Conn) (int64, error) {
	var seq int64
	if err := conn.QueryRowContext(ctx, `SELECT COALESCE(MAX(seq), 0) + 1 FROM notes`).Scan(&seq); err != nil {
		return 0, fmt.Errorf("next seq: %w", err)
	}
	return seq, nil
}

func insertRevision(ctx context.Context, conn *sql.Conn, id string, version int64, deleted int64, blob []byte, nowUnixMilli int64) error {
	if _, err := conn.ExecContext(ctx,
		`INSERT INTO revisions (note_id, version, deleted, blob, created_at) VALUES (?, ?, ?, ?, ?)`,
		id, version, deleted, blob, nowUnixMilli,
	); err != nil {
		return fmt.Errorf("insert revision: %w", err)
	}
	return nil
}

const changesPageSize = 500

func (s *store) changes(ctx context.Context, since int64) ([]noteRow, error) {
	rows, err := s.db.QueryContext(ctx,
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
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
}

func readKeyring(ctx context.Context, q rowQuerier) (*keyringRow, int64, error) {
	var k keyringRow
	err := q.QueryRowContext(ctx, `SELECT version, blob FROM keyring WHERE id = 1`).Scan(&k.Version, &k.Blob)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, 0, nil
	}
	if err != nil {
		return nil, 0, fmt.Errorf("read keyring: %w", err)
	}
	return &k, k.Version, nil
}

func (s *store) keyring(ctx context.Context) (*keyringRow, error) {
	k, _, err := readKeyring(ctx, s.db)
	return k, err
}

func (s *store) putKeyring(ctx context.Context, base int64, blob []byte) (putResult[keyringRow], error) {
	if len(blob) == 0 {
		return putResult[keyringRow]{}, errEmptyBlob
	}
	return putWithBase(ctx, s, base,
		func(conn *sql.Conn) (*keyringRow, int64, error) { return readKeyring(ctx, conn) },
		func(conn *sql.Conn, version int64) error { return writeKeyring(ctx, conn, version, blob) },
	)
}

func writeKeyring(ctx context.Context, conn *sql.Conn, version int64, blob []byte) error {
	if _, err := conn.ExecContext(ctx,
		`INSERT INTO keyring (id, version, blob) VALUES (1, ?, ?)
		 ON CONFLICT(id) DO UPDATE SET version = excluded.version, blob = excluded.blob`,
		version, blob,
	); err != nil {
		return fmt.Errorf("write keyring: %w", err)
	}
	return nil
}
