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
	log          *log.Logger
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", handleHealth)
	mux.Handle("GET /v1/changes", route{s, s.handleChanges})
	mux.Handle("PUT /v1/notes/{id}", route{s, s.handlePutNote})
	mux.Handle("GET /v1/keyring", route{s, s.handleGetKeyring})
	mux.Handle("PUT /v1/keyring", route{s, s.handlePutKeyring})
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if h, _ := mux.Handler(r); isRoute(h) {
			mux.ServeHTTP(w, r)
			return
		}
		// What no route answers (health, a 404, a 405, a redirect) the mux writes itself, so its status is read off the writer.
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		mux.ServeHTTP(rec, r)
		s.logRequest(r, rec.status, "", time.Since(start))
	})
}

func isRoute(h http.Handler) bool {
	_, ok := h.(route)
	return ok
}

// reply is a route's answer: its status, the body written as JSON, and for a refusal the reason its log line gives.
type reply struct {
	status int
	body   any
	reason string
}

func answer(body any) reply {
	return reply{status: http.StatusOK, body: body}
}

func refuse(status int, message string) reply {
	return reply{status: status, body: map[string]string{"error": message}, reason: message}
}

func conflict(body any, base, stored int64) reply {
	return reply{status: http.StatusConflict, body: body, reason: fmt.Sprintf("base_version %d, stored %d", base, stored)}
}

func (s *server) storeFailed(operation string, err error) reply {
	s.log.Printf("%s: %v", operation, err)
	return refuse(http.StatusInternalServerError, operation)
}

// route serves one of the API's patterns: its handler returns the reply, which ServeHTTP writes and logs.
type route struct {
	s      *server
	handle func(*http.Request) reply
}

func (rt route) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	rep := rt.handle(r)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(rep.status)
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(rep.body); err != nil {
		rt.s.log.Printf("write response: %v", err)
	}
	rt.s.logRequest(r, rep.status, rep.reason, time.Since(start))
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (rec *statusRecorder) WriteHeader(status int) {
	rec.status = status
	rec.ResponseWriter.WriteHeader(status)
}

// logRequest writes one line per request. It never logs a body: bodies hold blobs.
func (s *server) logRequest(r *http.Request, status int, reason string, took time.Duration) {
	// caddy is the only client of the loopback listener, so RemoteAddr is caddy's; it sends the client's in X-Forwarded-For.
	from := r.Header.Get("X-Forwarded-For")
	if from == "" {
		from = r.RemoteAddr
	}
	line := fmt.Sprintf("%s %s %d %dms from %s", r.Method, r.URL.Path, status, took.Milliseconds(), from)
	if reason != "" {
		line += ": " + reason
	}
	s.log.Print(line)
}

func writeContext(r *http.Request) context.Context {
	return context.WithoutCancel(r.Context())
}

// decodeBody returns the refusal of a body over 4 MiB or not JSON, nil once dst holds it. MaxBytesReader is given no
// writer: given the route's raw writer it would add Connection: close to every 413.
func decodeBody(r *http.Request, dst any) *reply {
	if err := json.NewDecoder(http.MaxBytesReader(nil, r.Body, maxBodyBytes)).Decode(dst); err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			refused := refuse(http.StatusRequestEntityTooLarge, "body over 4 MiB")
			return &refused
		}
		refused := refuse(http.StatusBadRequest, "bad JSON body")
		return &refused
	}
	return nil
}

func handleHealth(w http.ResponseWriter, _ *http.Request) {
	w.Write([]byte("ok\n"))
}

func (s *server) handleChanges(r *http.Request) reply {
	sinceRaw := r.URL.Query().Get("since")
	if sinceRaw == "" {
		return refuse(http.StatusBadRequest, "since is required")
	}
	since, err := strconv.ParseInt(sinceRaw, 10, 64)
	if err != nil || since < 0 {
		return refuse(http.StatusBadRequest, "since must be a non-negative integer")
	}
	notes, err := s.store.changes(r.Context(), since)
	if err != nil {
		return s.storeFailed("read changes", err)
	}
	next := since
	if len(notes) > 0 {
		next = notes[len(notes)-1].Seq
	}
	return answer(map[string]any{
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

func (b putBody) checkBase() *reply {
	if b.BaseVersion < 0 {
		refused := refuse(http.StatusBadRequest, "base_version must be >= 0")
		return &refused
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

func (s *server) handlePutNote(r *http.Request) reply {
	id := r.PathValue("id")
	if !idPattern.MatchString(id) {
		return refuse(http.StatusBadRequest, "id must be a lowercase UUID")
	}
	var req putNoteRequest
	if refused := decodeBody(r, &req); refused != nil {
		return *refused
	}
	if refused := req.checkBase(); refused != nil {
		return *refused
	}
	if (req.Blob == nil) != req.Deleted {
		return refuse(http.StatusBadRequest, "blob must be null exactly when deleted is true")
	}
	var res putResult[noteRow]
	var err error
	if req.Deleted {
		res, err = s.store.deleteNote(writeContext(r), id, req.BaseVersion, s.nowUnixMilli())
	} else {
		res, err = s.store.putNote(writeContext(r), id, req.BaseVersion, req.Blob, s.nowUnixMilli())
	}
	if errors.Is(err, errEmptyBlob) {
		return refuse(http.StatusBadRequest, "blob must not be empty")
	}
	if err != nil {
		return s.storeFailed("write note", err)
	}
	if res.conflict {
		var stored int64
		if res.current != nil {
			stored = res.current.Version
		}
		return conflict(conflictResponse{Current: res.current}, req.BaseVersion, stored)
	}
	return answer(versionResponse{Version: res.version})
}

func (s *server) handleGetKeyring(r *http.Request) reply {
	k, err := s.store.keyring(r.Context())
	if err != nil {
		return s.storeFailed("read keyring", err)
	}
	if k == nil {
		return refuse(http.StatusNotFound, "keyring not set up")
	}
	return answer(k)
}

func (s *server) handlePutKeyring(r *http.Request) reply {
	var req putBody
	if refused := decodeBody(r, &req); refused != nil {
		return *refused
	}
	if refused := req.checkBase(); refused != nil {
		return *refused
	}
	res, err := s.store.putKeyring(writeContext(r), req.BaseVersion, req.Blob)
	if errors.Is(err, errEmptyBlob) {
		return refuse(http.StatusBadRequest, "blob is required")
	}
	if err != nil {
		return s.storeFailed("write keyring", err)
	}
	if res.conflict {
		if res.current == nil {
			return refuse(http.StatusBadRequest, "base_version must be 0 when no keyring exists")
		}
		return conflict(struct{}{}, req.BaseVersion, res.current.Version)
	}
	return answer(struct{}{})
}
