// Package main — track file resolution and streaming from Yandex.Music CDN.
//
// Flow (verified against yandex-music-api):
//   GET https://api.music.yandex.net/get-file-info
//     ?ts=<unix>&trackId=<id>&quality=<quality>&codecs=<c1,c2>&transports=<transport>&sign=<sign>
//     headers: X-Yandex-Music-Client: YandexMusicDesktopAppWindows/5.95.0,
//              Authorization: OAuth <token>
//   sign = b64(hmac-sha256(key, fmt("%d%s%s%s%s", ts, trackId, quality, codecsJoined, transport)))[:-1]
//   key  = "kzqU4XhfCaY6B6JTHODeq5" (desktop sign key)
//
// Response download_info entries carry {codec, bitrate, transport, url(s), key}.
// transport "raw"  = plain audio bytes over HTTP;
// transport "encraw" = AES-128-CTR encrypted (zero counter), key is hex —
//   this is why the legacy YandexMusicLMS plugin could not serve FLAC; we
//   decrypt on the fly with crypto/aes + cipher.NewCTR (stdlib, no CGO).

package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	fileInfoURL     = "https://api.music.yandex.net/get-file-info"
	desktopSignKey  = "kzqU4XhfCaY6B6JTHODeq5"
	desktopClientUA = "YandexMusicDesktopAppWindows/5.95.0"
)

type fileInfoEntry struct {
	TrackID   string   `json:"trackId"`
	Quality   string   `json:"quality"`
	Codec     string   `json:"codec"`
	Bitrate   int      `json:"bitrate"`
	Transport string   `json:"transport"`
	URL       string   `json:"url"`
	URLs      []string `json:"urls"`
	Key       string   `json:"key"`
	Gain      bool     `json:"gain"`
}

type fileInfoResponse struct {
	// The API wraps the answer in "result" and may return downloadInfo as
	// a single object OR an array; parse raw and normalize below.
	Result struct {
		DownloadInfo json.RawMessage `json:"downloadInfo"`
	} `json:"result"`
	DownloadInfoFlat json.RawMessage `json:"downloadInfo"`
	InvocationInfo   json.RawMessage `json:"invocationInfo"`

	// Parsed and normalized entries (filled by fetchFileInfo).
	Entries []fileInfoEntry `json:"-"`
}

// parseEntries normalizes downloadInfo (object or array) into a slice.
func parseEntries(raw json.RawMessage) ([]fileInfoEntry, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	var entries []fileInfoEntry
	if err := json.Unmarshal(raw, &entries); err == nil {
		return entries, nil
	}
	var single fileInfoEntry
	if err := json.Unmarshal(raw, &single); err != nil {
		return nil, err
	}
	return []fileInfoEntry{single}, nil
}

// fileInfoSign mirrors get_file_info_sign from the reference library.
func fileInfoSign(trackID, quality, codecsJoined, transport string) (int64, string) {
	ts := time.Now().Unix()
	msg := fmt.Sprintf("%d%s%s%s%s", ts, trackID, quality, codecsJoined, transport)
	mac := hmac.New(sha256.New, []byte(desktopSignKey))
	mac.Write([]byte(msg))
	sig := base64.StdEncoding.EncodeToString(mac.Sum(nil))
	return ts, sig[:len(sig)-1] // strip trailing '='
}

func (h *helper) fetchFileInfo(trackID, quality, auth string) (*fileInfoResponse, error) {
	if auth == "" {
		return nil, fmt.Errorf("not authorized")
	}
	codecs := []string{"flac", "mp3"}
	transport := "raw"
	ts, sign := fileInfoSign(trackID, quality, strings.Join(codecs, ""), transport)
	u := fileInfoURL + "?" + url.Values{
		"ts":         []string{strconv.FormatInt(ts, 10)},
		"trackId":    []string{trackID},
		"quality":    []string{quality},
		"codecs":     []string{strings.Join(codecs, ",")},
		"transports": []string{transport},
		"sign":       []string{sign},
	}.Encode()

	reqh, err := http.NewRequest(http.MethodGet, u, nil)
	if err != nil {
		return nil, err
	}
	reqh.Header.Set("X-Yandex-Music-Client", desktopClientUA)
	reqh.Header.Set("Authorization", "OAuth "+auth)
	resp, err := h.http.Do(reqh)
	if err != nil {
		return nil, fmt.Errorf("get-file-info: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("get-file-info: HTTP %d", resp.StatusCode)
	}
	var fi fileInfoResponse
	if err := json.NewDecoder(resp.Body).Decode(&fi); err != nil {
		return nil, err
	}
	raw := fi.Result.DownloadInfo
	if len(raw) == 0 {
		raw = fi.DownloadInfoFlat
	}
	entries, err := parseEntries(raw)
	if err != nil {
		return nil, fmt.Errorf("get-file-info: %w", err)
	}
	if len(entries) == 0 {
		return nil, fmt.Errorf("get-file-info: no download options")
	}
	// The API may send only `urls` (array) without `url` — the first one wins.
	for i := range entries {
		if entries[i].URL == "" && len(entries[i].URLs) > 0 {
			entries[i].URL = entries[i].URLs[0]
		}
	}
	fi.Entries = entries
	return &fi, nil
}

// pickEntry chooses the best entry: flac over mp3, raw over encraw.
func pickEntry(fi *fileInfoResponse) *fileInfoEntry {
	best := -1
	for i := range fi.Entries {
		e := &fi.Entries[i]
		score := 0
		if e.Codec == "flac" {
			score = 100
		} else if e.Codec == "mp3" {
			score = 50
		} else {
			continue
		}
		if e.Transport == "raw" {
			score += 10
		}
		if score > best {
			best = score
		}
	}
	for i := range fi.Entries {
		e := &fi.Entries[i]
		score := 0
		if e.Codec == "flac" {
			score = 100
		} else if e.Codec == "mp3" {
			score = 50
		} else {
			continue
		}
		if e.Transport == "raw" {
			score += 10
		}
		if score == best {
			return e
		}
	}
	return &fi.Entries[0]
}

// streamSource is the abstraction the audio proxy serves: seekable bytes.
type streamSource interface {
	Open(offset int64) (io.ReadCloser, error) // start reading at offset (encraw: offset in PLAIN bytes)
	Size() (int64, error)
	ContentType() string
}

// cdnSource serves a raw CDN URL (transport=raw).
type cdnSource struct {
	url   string
	token string
	size  int64
	ctype string
}

// outHTTP bounds every external call: http.DefaultClient has no timeout, and
// a stalled CDN/Yandex peer would block the single-threaded helper forever
// (the plugin's rpc then hangs until the peer gives up).
var outHTTP = &http.Client{Timeout: 15 * time.Second}

func (s *cdnSource) Open(offset int64) (io.ReadCloser, error) {
	reqh, err := http.NewRequest(http.MethodGet, s.url, nil)
	if err != nil {
		return nil, err
	}
	if s.token != "" {
		reqh.Header.Set("Authorization", "OAuth "+s.token)
	}
	if offset > 0 {
		reqh.Header.Set("Range", fmt.Sprintf("bytes=%d-", offset))
	}
	resp, err := outHTTP.Do(reqh)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
		resp.Body.Close()
		return nil, fmt.Errorf("cdn: HTTP %d", resp.StatusCode)
	}
	// A 200 response to a range request starts at byte zero. Never
	// feed it to a decoder (or a CTR reader) as if it started at offset.
	if offset > 0 {
		if resp.StatusCode == http.StatusPartialContent {
			if !strings.HasPrefix(resp.Header.Get("Content-Range"), fmt.Sprintf("bytes %d-", offset)) {
				resp.Body.Close()
				return nil, fmt.Errorf("cdn: unexpected Content-Range")
			}
		} else if _, err := io.CopyN(io.Discard, resp.Body, offset); err != nil {
			resp.Body.Close()
			return nil, err
		}
	}
	return resp.Body, nil
}

func (s *cdnSource) Size() (int64, error) { return s.size, nil }
func (s *cdnSource) ContentType() string  { return s.ctype }

// encrawSource decrypts AES-128-CTR on the fly (key hex from file-info).
type encrawSource struct {
	url   string
	token string
	key   []byte
	size  int64 // plaintext size
	ctype string
}

func (s *encrawSource) Open(offset int64) (io.ReadCloser, error) {
	raw, err := (&cdnSource{url: s.url, token: s.token, size: s.size, ctype: s.ctype}).Open(offset)
	if err != nil {
		return nil, err
	}
	return &ctrReadCloser{r: raw, key: s.key, skip: offset, src: raw}, nil
}

func (s *encrawSource) Size() (int64, error) { return s.size, nil }
func (s *encrawSource) ContentType() string  { return s.ctype }

type ctrReadCloser struct {
	r      io.ReadCloser
	src    io.Closer
	key    []byte
	skip   int64
	block  cipher.Block
	stream cipher.Stream
	buf    []byte
}

func (c *ctrReadCloser) Read(p []byte) (int, error) {
	if c.block == nil {
		block, err := aes.NewCipher(c.key)
		if err != nil {
			return 0, err
		}
		c.block = block
		blockNum := c.skip / aes.BlockSize
		blockOff := c.skip % aes.BlockSize
		iv := make([]byte, aes.BlockSize)
		big := blockNum
		for i := aes.BlockSize - 1; i >= 0; i-- {
			iv[i] = byte(big & 0xff)
			big >>= 8
		}
		c.stream = cipher.NewCTR(c.block, iv)
		if blockOff > 0 {
			dummy := make([]byte, blockOff)
			c.stream.XORKeyStream(dummy, dummy)
		}
	}
	n, err := c.r.Read(p)
	if n > 0 {
		c.stream.XORKeyStream(p[:n], p[:n])
	}
	return n, err
}

func (c *ctrReadCloser) Close() error { return c.src.Close() }

// hexKey decodes the hex key from file-info.
func hexKey(hexStr string) []byte {
	b, err := hex.DecodeString(hexStr)
	if err != nil {
		return nil
	}
	return b
}
