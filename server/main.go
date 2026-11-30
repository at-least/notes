// Command notes stores opaque encrypted blobs behind a tailnet-only
// listener. See PLAN.md for the design.
package main

import (
	"crypto/rand"
	"encoding/hex"
	"flag"
	"log"
	"net/http"
	"time"
)

func main() {
	addr := flag.String("addr", "127.0.0.1:8790", "listen address")
	dbPath := flag.String("db", "/srv/db/notes/notes.db", "SQLite database path")
	flag.Parse()

	store, err := openStore(*dbPath)
	if err != nil {
		log.Fatalf("open %s: %v", *dbPath, err)
	}
	epoch, err := newEpoch()
	if err != nil {
		log.Fatalf("make epoch: %v", err)
	}
	// A fresh epoch on every start tells clients that seqs may have gone
	// backwards (a database restored from backup): they resync from 0.
	server := &server{
		store: store,
		epoch: epoch,
		now:   func() int64 { return time.Now().UnixMilli() },
	}
	log.Printf("listening on %s", *addr)
	log.Fatal(http.ListenAndServe(*addr, server.routes()))
}

func newEpoch() (string, error) {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw), nil
}
