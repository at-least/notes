//go:build rehearsal

package main

import (
	"net"
	"testing"
)

// The app's end-to-end rehearsal (EndToEndTests.swift) builds this package's test binary on lab and runs it in a
// directory of its own: main takes no address and no path, so a second instance beside the deployed one starts
// here, on a port the system picks and serve logs, over a database in the working directory.
func TestServeForTheRehearsal(t *testing.T) {
	listener, err := net.Listen("tcp", ":0")
	if err != nil {
		t.Fatal(err)
	}
	t.Fatalf("serve = %v", serve(listener, "rehearsal.db"))
}
