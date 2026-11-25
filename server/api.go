package main

import (
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"regexp"
	"strconv"
	"time"
)

const maxBodyBytes = 4 << 20 // 4 MiB

const changesLimit = 500 // default and maximum for /v1/changes

// Clients create lowercase UUIDs; anything else in the path is a client bug,
// rejected before it can enter the database.
var idPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

type server struct {
	store *store
	epoch string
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

// decodeBody parses the request body into dst, writing the error status
// itself when the body is too large or not valid JSON.
func decodeBody(w http.ResponseWriter, r *http.Request, dst any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)
	if err := json.NewDecoder(r.Body).Decode(dst); err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			writeError(w, http.StatusRequestEntityTooLarge, "body over 4 MiB")
		} else {
			writeError(w, http.StatusBadRequest, "bad JSON body")
		}
		return false
	}
	return true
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
	limit := changesLimit
	if raw := r.URL.Query().Get("limit"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			writeError(w, http.StatusBadRequest, "limit must be an integer")
			return
		}
		limit = min(max(n, 1), changesLimit)
	}
	notes, err := s.store.changes(since, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "read changes")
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
		"more":  len(notes) == limit,
	})
}

type putNoteReq struct {
	BaseVersion int64  `json:"base_version"`
	Deleted     bool   `json:"deleted"`
	Blob        []byte `json:"blob"`
}

type putNoteResp struct {
	Version int64 `json:"version"`
	Seq     int64 `json:"seq"`
}

type conflictResp[T any] struct {
	Current *T `json:"current"`
}

func (s *server) handlePutNote(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !idPattern.MatchString(id) {
		writeError(w, http.StatusBadRequest, "id must be a lowercase UUID")
		return
	}
	var req putNoteReq
	if !decodeBody(w, r, &req) {
		return
	}
	if req.BaseVersion < 0 {
		writeError(w, http.StatusBadRequest, "base_version must be >= 0")
		return
	}
	// blob is null exactly when deleted is true.
	if (req.Blob == nil) != req.Deleted {
		writeError(w, http.StatusBadRequest, "blob must be null exactly when deleted is true")
		return
	}
	res, err := s.store.putNote(id, req.BaseVersion, req.Deleted, req.Blob, time.Now().UnixMilli())
	if err != nil {
		writeError(w, http.StatusInternalServerError, "write note")
		return
	}
	if res.conflict {
		writeJSON(w, http.StatusConflict, conflictResp[noteRow]{Current: res.current})
		return
	}
	writeJSON(w, http.StatusOK, putNoteResp{Version: res.version, Seq: res.seq})
}

func (s *server) handleGetKeyring(w http.ResponseWriter, r *http.Request) {
	k, err := s.store.getKeyring()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "read keyring")
		return
	}
	if k == nil {
		writeError(w, http.StatusNotFound, "keyring not set up")
		return
	}
	writeJSON(w, http.StatusOK, k)
}

type putKeyringReq struct {
	BaseVersion int64  `json:"base_version"`
	Blob        []byte `json:"blob"`
}

type putKeyringResp struct {
	Version int64 `json:"version"`
}

func (s *server) handlePutKeyring(w http.ResponseWriter, r *http.Request) {
	var req putKeyringReq
	if !decodeBody(w, r, &req) {
		return
	}
	if req.BaseVersion < 0 {
		writeError(w, http.StatusBadRequest, "base_version must be >= 0")
		return
	}
	if len(req.Blob) == 0 {
		writeError(w, http.StatusBadRequest, "blob is required")
		return
	}
	res, err := s.store.putKeyring(req.BaseVersion, req.Blob)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "write keyring")
		return
	}
	if res.conflict {
		writeJSON(w, http.StatusConflict, conflictResp[keyringRow]{Current: res.current})
		return
	}
	writeJSON(w, http.StatusOK, putKeyringResp{Version: res.version})
}
