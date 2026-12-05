package main

import (
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"regexp"
	"strconv"
)

const maxBodyBytes = 4 << 20

var idPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

type server struct {
	store *store
	epoch string
	// now stamps each note write and its revision in Unix milliseconds (the
	// keyring row carries no time); main wires the wall clock, a test may
	// wire a clock of its own.
	now func() int64
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.handleHealth)
	mux.HandleFunc("GET /v1/changes", s.handleChanges)
	mux.HandleFunc("PUT /v1/notes/{id}", s.handlePutNote)
	mux.HandleFunc("GET /v1/keyring", s.handleGetKeyring)
	mux.HandleFunc("PUT /v1/keyring", s.handlePutKeyring)
	return mux
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(body); err != nil {
		log.Printf("write response: %v", err)
	}
}

func writeError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]string{"error": message})
}

// writeStoreError answers 500 with the operation alone; the cause goes to
// the log, the only place it is heard.
func writeStoreError(w http.ResponseWriter, operation string, err error) {
	log.Printf("%s: %v", operation, err)
	writeError(w, http.StatusInternalServerError, operation)
}

type badRequest struct {
	status  int
	message string
}

func decodeBody(w http.ResponseWriter, r *http.Request, dst any) *badRequest {
	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)
	if err := json.NewDecoder(r.Body).Decode(dst); err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			return &badRequest{status: http.StatusRequestEntityTooLarge, message: "body over 4 MiB"}
		}
		return &badRequest{status: http.StatusBadRequest, message: "bad JSON body"}
	}
	return nil
}

func (s *server) handleHealth(w http.ResponseWriter, r *http.Request) {
	w.Write([]byte("ok\n"))
}

func (s *server) handleChanges(w http.ResponseWriter, r *http.Request) {
	sinceRaw := r.URL.Query().Get("since")
	if sinceRaw == "" {
		writeError(w, http.StatusBadRequest, "since is required")
		return
	}
	since, err := strconv.ParseInt(sinceRaw, 10, 64)
	if err != nil || since < 0 {
		writeError(w, http.StatusBadRequest, "since must be a non-negative integer")
		return
	}
	notes, err := s.store.changes(since)
	if err != nil {
		writeStoreError(w, "read changes", err)
		return
	}
	next := since
	if len(notes) > 0 {
		next = notes[len(notes)-1].Seq
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"epoch": s.epoch,
		"notes": notes,
		"next":  next,
		"more":  len(notes) == changesPageSize,
	})
}

type putBody struct {
	BaseVersion int64  `json:"base_version"`
	Blob        []byte `json:"blob"`
}

func (b putBody) checkBase() *badRequest {
	if b.BaseVersion < 0 {
		return &badRequest{status: http.StatusBadRequest, message: "base_version must be >= 0"}
	}
	return nil
}

type putNoteRequest struct {
	putBody
	Deleted bool `json:"deleted"`
}

type versionResponse struct {
	Version int64 `json:"version"`
}

type conflictResponse struct {
	Current *noteRow `json:"current"`
}

func (s *server) handlePutNote(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !idPattern.MatchString(id) {
		writeError(w, http.StatusBadRequest, "id must be a lowercase UUID")
		return
	}
	var req putNoteRequest
	if bad := decodeBody(w, r, &req); bad != nil {
		writeError(w, bad.status, bad.message)
		return
	}
	if bad := req.checkBase(); bad != nil {
		writeError(w, bad.status, bad.message)
		return
	}
	if (req.Blob == nil) != req.Deleted {
		writeError(w, http.StatusBadRequest, "blob must be null exactly when deleted is true")
		return
	}
	// An empty blob never gets stored: the driver scans an empty stored blob
	// back as nil, indistinguishable from NULL, so a read would answer
	// "blob": null with deleted false. The store relies on the absence.
	if !req.Deleted && len(req.Blob) == 0 {
		writeError(w, http.StatusBadRequest, "blob must not be empty")
		return
	}
	var res putResult[noteRow]
	var err error
	if req.Deleted {
		res, err = s.store.deleteNote(id, req.BaseVersion, s.now())
	} else {
		res, err = s.store.putNote(id, req.BaseVersion, req.Blob, s.now())
	}
	if err != nil {
		writeStoreError(w, "write note", err)
		return
	}
	if res.conflict {
		writeJSON(w, http.StatusConflict, conflictResponse{Current: res.current})
		return
	}
	writeJSON(w, http.StatusOK, versionResponse{Version: res.version})
}

func (s *server) handleGetKeyring(w http.ResponseWriter, r *http.Request) {
	k, err := s.store.keyring()
	if err != nil {
		writeStoreError(w, "read keyring", err)
		return
	}
	if k == nil {
		writeError(w, http.StatusNotFound, "keyring not set up")
		return
	}
	writeJSON(w, http.StatusOK, k)
}

func (s *server) handlePutKeyring(w http.ResponseWriter, r *http.Request) {
	var req putBody
	if bad := decodeBody(w, r, &req); bad != nil {
		writeError(w, bad.status, bad.message)
		return
	}
	if bad := req.checkBase(); bad != nil {
		writeError(w, bad.status, bad.message)
		return
	}
	if len(req.Blob) == 0 {
		writeError(w, http.StatusBadRequest, "blob is required")
		return
	}
	res, err := s.store.putKeyring(req.BaseVersion, req.Blob)
	if err != nil {
		writeStoreError(w, "write keyring", err)
		return
	}
	if res.conflict {
		if res.current == nil {
			// A 400, not a null-current 409: a database restored past the
			// keyring reaches clients as .needsUnlock long before a
			// change-password can run.
			writeError(w, http.StatusBadRequest, "base_version must be 0 when no keyring exists")
			return
		}
		writeJSON(w, http.StatusConflict, versionResponse{Version: res.current.Version})
		return
	}
	writeJSON(w, http.StatusOK, versionResponse{Version: res.version})
}
