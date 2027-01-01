package main

// Fixture origin server (P0-C): serves local test files over HTTP on
// 127.0.0.1 only, GET/HEAD with Range support. No arbitrary URLs —
// only tracks from the manifest, only while prepared.
//
// Fixture mode is EXPLICIT: --fixture-manifest enables it; any problem
// with the manifest or the audio files yields a classified diagnostic
// error (FIXTURE_*). There is no automatic fallback to the live
// provider, and the live provider is never contacted in fixture mode.

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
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

// fixtureError carries a classified diagnostic code (FIXTURE_*).
type fixtureError struct {
	Code   string
	Detail string
}

func (e *fixtureError) Error() string { return e.Code + ": " + e.Detail }

// isDigits reports whether s is a non-empty string of decimal digits.
func isDigits(s string) bool {
	if s == "" {
		return false
	}
	for _, c := range s {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

// fixtureItemForTrackID maps a numeric track_id onto a deterministic
// fixture item (q1..q3) so the fixture stand can exercise the live
// Controller path. "0" is reserved as a deliberate FAIL (never mapped).
func fixtureItemForTrackID(trackID string) string {
	var n int64
	for _, c := range trackID {
		n = n*10 + int64(c-'0')
	}
	switch n % 3 {
	case 0:
		return "q1"
	case 1:
		return "q2"
	}
	return "q3"
}

type fixtureServer struct {
	mu       sync.Mutex
	rev      string
	queue    []fixtureTrack
	pos      int
	handles  map[string]*preparedTrack
	http     *http.Server
	port     int
	throttle bool // realtime delivery (diagnostic): rate-limit body to track duration
	events   func(op string, data map[string]any) // helper event sink (set after load)
}

type preparedTrack struct {
	track fixtureTrack
	path  string
}

// resolveFixturePath: relative paths are resolved against the manifest
// directory, never against the process working directory.
func resolveFixturePath(manifestPath, trackPath string) string {
	if filepath.IsAbs(trackPath) {
		return trackPath
	}
	return filepath.Join(filepath.Dir(manifestPath), trackPath)
}

func loadFixture(manifestPath string) (*fixtureServer, *fixtureError) {
	b, err := os.ReadFile(manifestPath)
	if err != nil {
		return nil, &fixtureError{Code: "FIXTURE_MANIFEST_NOT_FOUND",
			Detail: fmt.Sprintf("manifest not readable: %s: %v", manifestPath, err)}
	}
	var m fixtureManifest
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, &fixtureError{Code: "FIXTURE_MANIFEST_INVALID",
			Detail: fmt.Sprintf("manifest JSON invalid: %v", err)}
	}
	if len(m.Queue) == 0 {
		return nil, &fixtureError{Code: "FIXTURE_MANIFEST_INVALID",
			Detail: "manifest queue is empty"}
	}
	seen := map[string]bool{}
	for _, t := range m.Queue {
		if t.ID == "" {
			return nil, &fixtureError{Code: "FIXTURE_MANIFEST_INVALID",
				Detail: "track with empty id"}
		}
		if seen[t.ID] {
			return nil, &fixtureError{Code: "FIXTURE_MANIFEST_INVALID",
				Detail: "duplicate track id " + t.ID}
		}
		seen[t.ID] = true
		if t.Codec != "flac" && t.Codec != "mp3" {
			return nil, &fixtureError{Code: "FIXTURE_FORMAT_INVALID",
				Detail: fmt.Sprintf("track %s: unsupported codec %q", t.ID, t.Codec)}
		}
		if t.RateHz <= 0 || t.Channels <= 0 || t.DurationMS <= 0 {
			return nil, &fixtureError{Code: "FIXTURE_FORMAT_INVALID",
				Detail: fmt.Sprintf("track %s: rate_hz/channels/duration_ms must be positive", t.ID)}
		}
		if t.Codec == "flac" && t.Bits <= 0 {
			return nil, &fixtureError{Code: "FIXTURE_FORMAT_INVALID",
				Detail: fmt.Sprintf("track %s: flac requires bits > 0", t.ID)}
		}
		p := resolveFixturePath(manifestPath, t.Path)
		if st, err := os.Stat(p); err != nil || st.IsDir() {
			return nil, &fixtureError{Code: "FIXTURE_AUDIO_NOT_FOUND",
				Detail: fmt.Sprintf("track %s: audio not readable: %s", t.ID, p)}
		}
	}
	fs := &fixtureServer{
		rev:     "fixture-1",
		queue:   m.Queue,
		handles: map[string]*preparedTrack{},
	}
	// Store resolved absolute paths so serving never depends on cwd.
	for i := range fs.queue {
		fs.queue[i].Path = resolveFixturePath(manifestPath, fs.queue[i].Path)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, &fixtureError{Code: "FIXTURE_FORMAT_INVALID",
			Detail: fmt.Sprintf("cannot start fixture HTTP listener: %v", err)}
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
	handle := fmt.Sprintf("h%s-%s", newRequestID(), t.ID)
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

func (fs *fixtureServer) emit(op string, data map[string]any) {
	if fs.events != nil {
		fs.events(op, data)
	}
}

// countingReader reports progress to the helper event bus.
type countingReader struct {
	r        io.Reader
	onBytes  func(int64)
	sent     int64
	lastEmit int64
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	if n > 0 {
		c.sent += int64(n)
		if c.onBytes != nil && c.sent-c.lastEmit >= 65536 {
			c.onBytes(c.sent)
			c.lastEmit = c.sent
		}
	}
	return n, err
}

func (fs *fixtureServer) serveHTTP(w http.ResponseWriter, r *http.Request) {
	if !strings.HasPrefix(r.URL.Path, "/v1/audio/") {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	handle := strings.TrimPrefix(r.URL.Path, "/v1/audio/")
	// URLs carry a format suffix (.flac/.mp3) for LMS format detection;
	// the handle key is stored without it.
	handle = strings.TrimSuffix(handle, ".flac")
	handle = strings.TrimSuffix(handle, ".mp3")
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
		// HEAD is metadata only — never a playback confirmation.
		w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
		w.WriteHeader(http.StatusOK)
		return
	}

	rangeHdr := r.Header.Get("Range")
	var start, end int64 = 0, size - 1
	status := http.StatusOK
	if rangeHdr != "" {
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
		status = http.StatusPartialContent
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, size))
		f.Seek(start, io.SeekStart)
	}
	w.Header().Set("Content-Length", strconv.FormatInt(end-start+1, 10))
	w.WriteHeader(status)

	// A GET request confirms the stream was requested; the first byte
	// confirms actual data transfer. These map to STREAM_OPENED /
	// STREAMING events on the LMS side. HEAD and scanner probes never
	// emit them (no GET -> no event).
	if status == http.StatusPartialContent {
		fs.emit("stream_opened", map[string]any{
			"handle": handle, "item": pt.track.ID,
			"range_start": start, "range_end": end, "size": size,
		})
	} else {
		fs.emit("stream_opened", map[string]any{
			"handle": handle, "item": pt.track.ID,
			"range_start": int64(0), "range_end": size - 1, "size": size,
		})
	}
	cr := &countingReader{
		r: f,
		onBytes: func(sent int64) {
			// emit streaming progress at coarse milestones
			if sent >= 4096 && sent%4096 < 8192 {
				fs.emit("stream_progress", map[string]any{
					"handle": handle, "item": pt.track.ID, "bytes": sent,
				})
			}
		},
	}
	// Realtime diagnostic delivery: limit the body rate so the stream
	// lasts its real duration (test-bed players with null output would
	// otherwise "play" a 20s fixture in a split second). Headers are
	// always sent immediately; only the body is throttled.
	if fs.throttle && pt.track.DurationMS > 0 {
		rate := float64(size) / (float64(pt.track.DurationMS) / 1000.0)
		if rate > 0 {
			const chunk = 8192
			buf := make([]byte, chunk)
			remaining := end - start + 1
			for remaining > 0 {
				n := int64(chunk)
				if remaining < n {
					n = remaining
				}
				rn, err := f.Read(buf[:n])
				if rn > 0 {
					if _, err := w.Write(buf[:rn]); err != nil {
						return
					}
					cr.sent += int64(rn)
					if cr.sent-cr.lastEmit >= 65536 {
						cr.onBytes(cr.sent)
						cr.lastEmit = cr.sent
					}
					remaining -= int64(rn)
				}
				if err != nil || rn == 0 {
					break
				}
				time.Sleep(time.Duration(float64(rn) / rate * float64(time.Second)))
			}
			fs.emit("stream_done", map[string]any{
				"handle": handle, "item": pt.track.ID, "bytes": cr.sent,
			})
			return
		}
	}
	io.CopyN(w, cr, end-start+1)
	fs.emit("stream_done", map[string]any{
		"handle": handle, "item": pt.track.ID, "bytes": cr.sent,
	})
}
