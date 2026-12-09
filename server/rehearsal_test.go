//go:build rehearsal

package main

import (
	"net"
	"testing"
)

// Not a test but the app's rehearsal's server (EndToEndTests.swift, NOTES_E2E=1): on lab it serves until killed, and the rehearsal reads its port from serve's log line.
func TestServeForTheRehearsal(t *testing.T) {
	listener, err := net.Listen("tcp", ":0")
	if err != nil {
		t.Fatal(err)
	}
	t.Fatalf("serve = %v", serve(listener, "rehearsal.db"))
}
