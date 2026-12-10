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
	listenAddr     = "127.0.0.1:8790"
	deployedDBPath = "/srv/db/notes/notes.db"
)

func main() {
	listener, err := net.Listen("tcp", listenAddr)
	if err != nil {
		log.Fatal(err)
	}
	log.Fatal(serve(listener, deployedDBPath))
}

func serve(listener net.Listener, dbPath string) error {
	store, err := openStore(dbPath)
	if err != nil {
		return fmt.Errorf("open %s: %w", dbPath, err)
	}
	defer store.db.Close()
	server := &server{
		store:        store,
		epoch:        newEpoch(),
		nowUnixMilli: func() int64 { return time.Now().UnixMilli() },
		log:          log.Default(),
	}
	log.Printf("listening on %s", listener.Addr())
	return http.Serve(listener, server.routes())
}

// newEpoch cannot fail: crypto/rand.Read never returns an error.
func newEpoch() string {
	raw := make([]byte, 16)
	rand.Read(raw)
	return hex.EncodeToString(raw)
}
