package main

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"log"
	"net"
	"net/http"
	"time"
)

const (
	listenAddr = "127.0.0.1:8790"
	dbPath     = "/srv/db/notes/notes.db"
)

func main() {
	listener, err := net.Listen("tcp", listenAddr)
	if err != nil {
		log.Fatal(err)
	}
	log.Fatal(serve(listener, dbPath))
}

// serve answers on listener over the database at path until serving fails.
func serve(listener net.Listener, path string) error {
	store, err := openStore(path)
	if err != nil {
		return fmt.Errorf("open %s: %w", path, err)
	}
	epoch, err := newEpoch()
	if err != nil {
		return fmt.Errorf("make epoch: %w", err)
	}
	server := &server{
		store:        store,
		epoch:        epoch,
		nowUnixMilli: func() int64 { return time.Now().UnixMilli() },
	}
	log.Printf("listening on %s", listener.Addr())
	return http.Serve(listener, server.routes())
}

func newEpoch() (string, error) {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw), nil
}
