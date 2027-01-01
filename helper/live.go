// Package main — live (Yandex.Music) audio server: resolves track ids to
// CDN streams (lossless preferred, encraw decrypted on the fly) and serves
// them through the same HTTP audio proxy contract as the fixture server:
// HEAD/Range/206/416, seekable, loopback only.

package main

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

type preparedLive struct {
	trackID   string
	title     string
	codec     string
	ctype     string
	src       streamSource
	size      int64
	durationMS int64
	createdAt time.Time
}

type liveServer struct {
	mu      sync.Mutex
	handles map[string]*preparedLive
	events  func(op string, data map[string]any)
	helper  *helper
	port    int
	http    *http.Server
	// throttle: realtime diagnostic delivery (same switch as fixture mode) —
	// rate-limit the body so the stream lasts its real duration.
	throttle bool
}

func newLiveServer(h *helper) *liveServer {
	ls := &liveServer{
		handles: map[string]*preparedLive{},
		events:  h.sendEvent,
		helper:  h,
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		// Loopback-only proxy; failure here is fatal for live mode but
		// fixture mode must keep working.
		fmt.Fprintf(os.Stderr, "live server: cannot listen: %v\n", err)
		return ls
	}
	ls.port = ln.Addr().(*net.TCPAddr).Port
	ls.http = &http.Server{Handler: http.HandlerFunc(ls.serveHTTP)}
	go ls.http.Serve(ln)
	return ls
}

func (ls *liveServer) stop() {
	if ls.http != nil {
		ls.http.Close()
	}
}

func (ls *liveServer) addr() string {
	return fmt.Sprintf("http://127.0.0.1:%d", ls.port)
}

// prepare resolves a track id to a streamable handle.
func (ls *liveServer) prepare(trackID, title, auth string, durationMS int64) (*preparedLive, string, error) {
	fi, err := ls.helper.fetchFileInfo(trackID, "lossless", auth)
	if err != nil {
		return nil, "", err
	}
	entry := pickEntry(fi)
	if entry.URL == "" {
		return nil, "", fmt.Errorf("file-info: empty url")
	}
	var src streamSource
	ctype := contentType(entry.Codec)
	if entry.Transport == "encraw" {
		key := hexKey(entry.Key)
		if key == nil {
			return nil, "", fmt.Errorf("file-info: bad encraw key")
		}
		src = &encrawSource{url: entry.URL, token: auth,
			key: key, ctype: ctype}
	} else {
		src = &cdnSource{url: entry.URL, token: auth, ctype: ctype}
	}
	// HEAD the CDN for size + type (Authorization required).
	size, err := ls.headSize(entry.URL, auth)
	if err != nil {
		return nil, "", err
	}
	// store size on both source kinds
	switch s := src.(type) {
	case *cdnSource:
		s.size = size
	case *encrawSource:
		s.size = size
	}

	ls.mu.Lock()
	defer ls.mu.Unlock()
	handle := fmt.Sprintf("l%s-%s", newRequestID(), shortID(trackID))
	pl := &preparedLive{
		trackID: trackID, title: title, codec: entry.Codec, ctype: ctype,
		src: src, size: size, durationMS: durationMS, createdAt: time.Now(),
	}
	ls.handles[handle] = pl
	return pl, handle, nil
}

func (ls *liveServer) headSize(rawURL, auth string) (int64, error) {
	reqh, err := http.NewRequest(http.MethodHead, rawURL, nil)
	if err != nil {
		return 0, err
	}
	if auth != "" {
		reqh.Header.Set("Authorization", "OAuth "+auth)
	}
	resp, err := ls.helper.http.Do(reqh)
	if err != nil {
		return 0, fmt.Errorf("cdn HEAD: %w", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
		return 0, fmt.Errorf("cdn HEAD: HTTP %d", resp.StatusCode)
	}
	n, _ := strconv.ParseInt(resp.Header.Get("Content-Length"), 10, 64)
	if n <= 0 {
		return 0, fmt.Errorf("cdn HEAD: no Content-Length")
	}
	return n, nil
}

func (ls *liveServer) release(handle string) {
	ls.mu.Lock()
	defer ls.mu.Unlock()
	delete(ls.handles, handle)
}

func (ls *liveServer) trackFor(handle string) (*preparedLive, bool) {
	ls.mu.Lock()
	defer ls.mu.Unlock()
	pl, ok := ls.handles[handle]
	if !ok {
		return nil, false
	}
	// short-lived handles: stale references are refused
	if time.Since(pl.createdAt) > time.Hour {
		delete(ls.handles, handle)
		return nil, false
	}
	return pl, true
}

func (ls *liveServer) emit(op string, data map[string]any) {
	if ls.events != nil {
		ls.events(op, data)
	}
}

func (ls *liveServer) serveHTTP(w http.ResponseWriter, r *http.Request) {
	if !strings.HasPrefix(r.URL.Path, "/v1/audio/") {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	handle := strings.TrimPrefix(r.URL.Path, "/v1/audio/")
	handle = strings.TrimSuffix(handle, ".flac")
	handle = strings.TrimSuffix(handle, ".mp3")
	pl, ok := ls.trackFor(handle)
	if !ok {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	size := pl.size
	w.Header().Set("Content-Type", pl.ctype)
	w.Header().Set("Accept-Ranges", "bytes")

	if r.Method == http.MethodHead {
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
	}
	w.Header().Set("Content-Length", strconv.FormatInt(end-start+1, 10))
	w.WriteHeader(status)

	body, err := pl.src.Open(start)
	if err != nil {
		ls.emit("stream_error", map[string]any{"handle": handle, "detail": err.Error()})
		return
	}
	defer body.Close()

	ls.emit("stream_opened", map[string]any{
		"handle": handle, "item": pl.trackID,
		"range_start": start, "range_end": end, "size": size,
	})
	cr := &countingReader{
		r: body,
		onBytes: func(sent int64) {
			if sent >= 4096 && sent%4096 < 8192 {
				ls.emit("stream_progress", map[string]any{
					"handle": handle, "item": pl.trackID, "bytes": sent,
				})
			}
		},
	}
	total := end - start + 1
	// Realtime diagnostic delivery (same switch as fixture mode): rate-limit
	// the body so the stream lasts its real duration — null-output test
	// players would otherwise consume the whole track in a split second and
	// the plugin's playback watcher never observes PLAYING.
	if ls.throttle && pl.durationMS > 0 {
		rate := float64(size) / (float64(pl.durationMS) / 1000.0)
		if rate > 0 {
			const chunk = 8192
			buf := make([]byte, chunk)
			remaining := total
			for remaining > 0 {
				n := int64(chunk)
				if remaining < n {
					n = remaining
				}
				rn, err := body.Read(buf[:n])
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
			ls.emit("stream_done", map[string]any{
				"handle": handle, "item": pl.trackID, "bytes": cr.sent,
			})
			return
		}
	}
	io.CopyN(w, cr, total)
	ls.emit("stream_done", map[string]any{
		"handle": handle, "item": pl.trackID, "bytes": cr.sent,
	})
}

// shortID keeps handles compact (Yandex ids are long).
func shortID(trackID string) string {
	if len(trackID) <= 12 {
		return trackID
	}
	return trackID[:12]
}

// atoi64 parses a proto3-JSON int64 (string on the wire).
func atoi64(s string) int64 {
	if s == "" {
		return 0
	}
	n, err := strconv.ParseInt(s, 10, 64)
	if err != nil {
		return 0
	}
	return n
}
