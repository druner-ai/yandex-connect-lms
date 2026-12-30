package main

// Fixture origin server (P0-C): serves local test files over HTTP on
// 127.0.0.1 only, GET/HEAD with Range support. No arbitrary URLs —
// only tracks from the manifest, only while prepared.

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
)

type fixtureTrack struct {
	ID         string `json:"id"`
	Path       string `json:"path"`
	Codec      string `json:"codec"` // flac | mp3
	RateHz     int    `json:"rate_hz"`
	Bits       int    `json:"bits"`
	Channels   int    `json:"channels"`
	DurationMS int64  `json:"duration_ms"`
	Title      string `json:"title"`
	Artist     string `json:"artist"`
	Album      string `json:"album"`
}

type fixtureManifest struct {
	Queue []fixtureTrack `json:"queue"`
}

type fixtureServer struct {
	mu      sync.Mutex
	rev     string
	queue   []fixtureTrack
	pos     int
	handles map[string]*preparedTrack
	http    *http.Server
	port    int
}

type preparedTrack struct {
	track fixtureTrack
	path  string
}

func loadFixture(manifestPath string) (*fixtureServer, error) {
	b, err := os.ReadFile(manifestPath)
	if err != nil {
		return nil, fmt.Errorf("read manifest: %w", err)
	}
	var m fixtureManifest
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, fmt.Errorf("parse manifest: %w", err)
	}
	if len(m.Queue) == 0 {
		return nil, fmt.Errorf("manifest queue is empty")
	}
	for _, t := range m.Queue {
		if st, err := os.Stat(t.Path); err != nil || st.IsDir() {
			return nil, fmt.Errorf("track %s: path not readable: %s", t.ID, t.Path)
		}
	}
	fs := &fixtureServer{
		rev:     "fixture-1",
		queue:   m.Queue,
		handles: map[string]*preparedTrack{},
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, fmt.Errorf("listen: %w", err)
	}
	fs.port = ln.Addr().(*net.TCPAddr).Port
	fs.http = &http.Server{Handler: http.HandlerFunc(fs.serveHTTP)}
	go fs.http.Serve(ln)
	return fs, nil
}

func (fs *fixtureServer) stop() {
	if fs.http != nil {
		fs.http.Close()
	}
}

func (fs *fixtureServer) find(id string) (fixtureTrack, bool) {
	for _, t := range fs.queue {
		if t.ID == id {
			return t, true
		}
	}
	return fixtureTrack{}, false
}

func (fs *fixtureServer) prepare(t fixtureTrack) (string, error) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	handle := fmt.Sprintf("h%d-%s", os.Getpid(), t.ID)
	fs.handles[handle] = &preparedTrack{track: t, path: t.Path}
	return handle, nil
}

func (fs *fixtureServer) cancel(handle string) { fs.release(handle) }

func (fs *fixtureServer) release(handle string) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	delete(fs.handles, handle)
}

func (fs *fixtureServer) addr() string {
	return fmt.Sprintf("http://127.0.0.1:%d", fs.port)
}

func (fs *fixtureServer) trackFor(handle string) (*preparedTrack, bool) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	pt, ok := fs.handles[handle]
	return pt, ok
}

func contentType(codec string) string {
	switch codec {
	case "flac":
		return "audio/flac"
	case "mp3":
		return "audio/mpeg"
	default:
		return "application/octet-stream"
	}
}

func (fs *fixtureServer) serveHTTP(w http.ResponseWriter, r *http.Request) {
	if !strings.HasPrefix(r.URL.Path, "/v1/audio/") {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	handle := strings.TrimPrefix(r.URL.Path, "/v1/audio/")
	pt, ok := fs.trackFor(handle)
	if !ok {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	f, err := os.Open(pt.path)
	if err != nil {
		http.Error(w, "unavailable", http.StatusInternalServerError)
		return
	}
	defer f.Close()
	st, _ := f.Stat()
	size := st.Size()
	w.Header().Set("Content-Type", contentType(pt.track.Codec))
	w.Header().Set("Accept-Ranges", "bytes")

	if r.Method == http.MethodHead {
		w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
		w.WriteHeader(http.StatusOK)
		return
	}

	rangeHdr := r.Header.Get("Range")
	if rangeHdr == "" {
		w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
		w.WriteHeader(http.StatusOK)
		io.CopyN(w, f, size)
		return
	}

	// "bytes=start-end" (single range only — LMS/players use one range).
	var start, end int64 = 0, size - 1
	if _, err := fmt.Sscanf(rangeHdr, "bytes=%d-%d", &start, &end); err != nil {
		if _, err2 := fmt.Sscanf(rangeHdr, "bytes=%d-", &start); err2 != nil {
			http.Error(w, "unsatisfiable", http.StatusRequestedRangeNotSatisfiable)
			return
		}
		end = size - 1
	}
	if start >= size || start < 0 || end < start {
		w.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", size))
		http.Error(w, "range not satisfiable", http.StatusRequestedRangeNotSatisfiable)
		return
	}
	if end >= size {
		end = size - 1
	}
	w.Header().Set("Content-Length", strconv.FormatInt(end-start+1, 10))
	w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, size))
	w.WriteHeader(http.StatusPartialContent)
	f.Seek(start, io.SeekStart)
	io.CopyN(w, f, end-start+1)
}
