package main

import (
	"crypto/rand"
	"encoding/hex"
	"log"
	"net/http"
	"time"
)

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
	server := &server{
		store:        store,
		epoch:        epoch,
		nowUnixMilli: func() int64 { return time.Now().UnixMilli() },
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
