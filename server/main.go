// Command notes stores opaque encrypted blobs behind a tailnet-only
// listener. See PLAN.md for the design.
package main

import (
	"crypto/rand"
	"encoding/hex"
	"log"
	"net/http"
	"time"
)

// No flags: the one deployment has one address (caddy is the only client)
// and one database path (the systemd unit mounts it). A flag would be a
// way to run a second instance nobody runs.
const (
	listenAddr = "127.0.0.1:8790"
	dbPath     = "/srv/db/notes/notes.db"
)

func main() {
	store, err := openStore(dbPath)
	if err != nil {
		log.Fatalf("open %s: %v", dbPath, err)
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
	log.Printf("listening on %s", listenAddr)
	log.Fatal(http.ListenAndServe(listenAddr, server.routes()))
}

func newEpoch() (string, error) {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw), nil
}
