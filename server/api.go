package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"regexp"
	"strconv"
	"time"
)

const maxBodyBytes = 4 << 20

var idPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

type server struct {
	store        *store
	epoch        string
	nowUnixMilli func() int64
	requests     *log.Logger
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.handleHealth)
	mux.HandleFunc("GET /v1/changes", s.handleChanges)
	mux.HandleFunc("PUT /v1/notes/{id}", s.handlePutNote)
	mux.HandleFunc("GET /v1/keyring", s.handleGetKeyring)
	mux.HandleFunc("PUT /v1/keyring", s.handlePutKeyring)
	return s.logRequests(mux)
}

// requestRecord carries a reply's status and, for a refusal, the reason the client was sent, to the request's log line.
type requestRecord struct {
	http.ResponseWriter
	status int
	reason string
}

func (rec *requestRecord) WriteHeader(status int) {
	rec.status = status
	rec.ResponseWriter.WriteHeader(status)
}

// logRequests writes one line per request. It never logs a body: bodies hold blobs.
func (s *server) logRequests(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &requestRecord{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)
		// caddy is the only client of the loopback listener, so RemoteAddr is caddy's; it sends the client's in X-Forwarded-For.
		from := r.Header.Get("X-Forwarded-For")
		if from == "" {
			from = r.RemoteAddr
		}
		line := fmt.Sprintf("%s %s %d %dms from %s", r.Method, r.URL.Path, rec.status, time.Since(start).Milliseconds(), from)
		if rec.status >= http.StatusBadRequest {
			line += ": " + rec.reason
		}
		s.requests.Print(line)
	})
}

func refuse(w http.ResponseWriter, reason string) {
	if rec, ok := w.(*requestRecord); ok {
		rec.reason = reason
	}
}

func writeContext(r *http.Request) context.Context {
	return context.WithoutCancel(r.Context())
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
	refuse(w, message)
	writeJSON(w, status, map[string]string{"error": message})
}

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
	notes, err := s.store.changes(r.Context(), since)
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
	if !req.Deleted && len(req.Blob) == 0 {
		writeError(w, http.StatusBadRequest, "blob must not be empty")
		return
	}
	var res putResult[noteRow]
	var err error
	if req.Deleted {
		res, err = s.store.deleteNote(writeContext(r), id, req.BaseVersion, s.nowUnixMilli())
	} else {
		res, err = s.store.putNote(writeContext(r), id, req.BaseVersion, req.Blob, s.nowUnixMilli())
	}
	if err != nil {
		writeStoreError(w, "write note", err)
		return
	}
	if res.conflict {
		var stored int64
		if res.current != nil {
			stored = res.current.Version
		}
		refuse(w, fmt.Sprintf("base_version %d, stored %d", req.BaseVersion, stored))
		writeJSON(w, http.StatusConflict, conflictResponse{Current: res.current})
		return
	}
	writeJSON(w, http.StatusOK, versionResponse{Version: res.version})
}

func (s *server) handleGetKeyring(w http.ResponseWriter, r *http.Request) {
	k, err := s.store.keyring(r.Context())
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
	res, err := s.store.putKeyring(writeContext(r), req.BaseVersion, req.Blob)
	if err != nil {
		writeStoreError(w, "write keyring", err)
		return
	}
	if res.conflict {
		if res.current == nil {
			writeError(w, http.StatusBadRequest, "base_version must be 0 when no keyring exists")
			return
		}
		refuse(w, fmt.Sprintf("base_version %d, stored %d", req.BaseVersion, res.current.Version))
		writeJSON(w, http.StatusConflict, versionResponse{Version: res.current.Version})
		return
	}
	writeJSON(w, http.StatusOK, versionResponse{Version: res.version})
}
