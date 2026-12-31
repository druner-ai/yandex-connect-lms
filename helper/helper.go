package main

// helper state, dispatch and command handlers.
//
// Mode semantics: --fixture-manifest enables FIXTURE mode explicitly.
// If the fixture cannot be loaded the helper stays in fixture_error
// mode and every provider-facing command answers with the classified
// FIXTURE_* code — the live provider is NEVER contacted from fixture
// mode. Without the flag the helper runs in live mode (P1 wiring).

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sync"
)

type helper struct {
	mu       sync.Mutex
	epoch    int
	seq      uint64
	out      *bufio.Writer
	stateDir string

	deviceName string
	deviceID   string
	quality    string

	fixture      *fixtureServer
	fixtureErr   string // "" | FIXTURE_* code
	fixtureError string // human detail for fixtureErr

	http   *http.Client     // shared for Yandex API / OAuth / redirector
	ynison *ynisonClient    // nil until ynison mode is configured
	oauth  *oauthDeviceFlow // pending device-code flow

	connMode string // "fixture" | "" (not connected)
}

func newHelper(stateDir, manifest string, throttle bool) *helper {
	h := &helper{stateDir: stateDir}
	os.MkdirAll(stateDir, 0700)
	h.http = &http.Client{Timeout: 15e9}
	if manifest != "" {
		fs, ferr := loadFixture(manifest)
		if ferr != nil {
			// Explicit fixture mode, no fallback: keep the diagnostic
			// error for every subsequent provider-facing command.
			h.fixtureErr = ferr.Code
			h.fixtureError = ferr.Detail
			fmt.Fprintf(os.Stderr, "fixture load failed: %s: %s\n", ferr.Code, ferr.Detail)
		} else {
			h.fixture = fs
			fs.throttle = throttle
			fs.events = h.sendEvent // route stream events over IPC
		}
	}
	return h
}

func (h *helper) mode() string {
	if h.fixture != nil {
		return "fixture"
	}
	if h.fixtureErr != "" {
		return "fixture_error"
	}
	return "live"
}

// sendEvent is safe from any goroutine (HTTP handlers included).
func (h *helper) sendEvent(op string, data map[string]any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.seq++
	b, _ := json.Marshal(data)
	ev := event{V: ProtoVersion, Kind: "event", Op: op, Seq: h.seq, Epoch: h.epoch, Data: b}
	out, _ := json.Marshal(ev)
	if h.out != nil {
		h.out.Write(out)
		h.out.WriteByte('\n')
		h.out.Flush()
	}
}

func (h *helper) shutdown() {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.fixture != nil {
		h.fixture.stop()
	}
}

// fixtureModeError returns the classified error for provider commands
// while fixture setup failed. Never touches the network.
func (h *helper) fixtureModeError() *ipcError {
	if h.fixtureErr != "" {
		return &ipcError{Code: h.fixtureErr, Detail: h.fixtureError}
	}
	return nil
}

func (h *helper) dispatch(req *request) {
	switch req.Op {
	case "hello":
		h.cmdHello(req)
	case "configure":
		h.cmdConfigure(req)
	case "auth.begin", "auth.poll", "auth.status", "auth.logout":
		h.cmdAuth(req)
	case "connect":
		h.cmdConnect(req)
	case "resync":
		h.cmdResync(req)
	case "prepare":
		h.cmdPrepare(req)
	case "cancel":
		h.cmdCancel(req)
	case "release":
		h.cmdRelease(req)
	case "report":
		h.cmdReport(req)
	case "command":
		h.cmdCommand(req)
	case "shutdown":
		h.sendResponse(req, true, map[string]any{"ack": true}, nil)
		h.shutdown()
		os.Exit(0)
	default:
		h.sendResponse(req, false, nil, &ipcError{Code: "UNKNOWN_OP", Detail: req.Op})
	}
}

func (h *helper) cmdHello(req *request) {
	data := map[string]any{
		"version":      Version,
		"protocol":     ProtoVersion,
		"name":         HelperName,
		"mode":         h.mode(),
		"capabilities": []string{"prepare", "cancel", "release", "resync", "report", "command", "auth", "ynison"},
	}
	if h.fixtureErr != "" {
		data["fixture_error"] = map[string]any{
			"code":   h.fixtureErr,
			"detail": h.fixtureError,
		}
	}
	h.sendResponse(req, true, data, nil)
}

func (h *helper) cmdConfigure(req *request) {
	var d struct {
		DeviceName string `json:"device_name"`
		DeviceID   string `json:"device_id"`
		Quality    string `json:"quality"`
	}
	if json.Unmarshal(req.Data, &d) != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "BAD_REQUEST"})
		return
	}
	h.mu.Lock()
	if d.DeviceName != "" {
		h.deviceName = d.DeviceName
	}
	if d.DeviceID != "" {
		h.deviceID = d.DeviceID
	}
	if d.Quality != "" {
		h.quality = d.Quality
	}
	h.mu.Unlock()
	h.sendResponse(req, true, map[string]any{"ok": true}, nil)
}

func (h *helper) cmdAuth(req *request) {
	if req.Op != "auth.status" && h.fixtureErr != "" {
		h.sendResponse(req, false, nil, h.fixtureModeError())
		return
	}
	h.mu.Lock()
	mode := h.mode()
	h.mu.Unlock()
	switch req.Op {
	case "auth.status":
		if mode == "fixture" {
			h.sendResponse(req, true, map[string]any{"state": "fixture", "account": "test-fixture"}, nil)
		} else if mode == "fixture_error" {
			h.sendResponse(req, true, map[string]any{"state": "fixture_error", "error": h.fixtureModeError()}, nil)
		} else {
			h.sendResponse(req, true, map[string]any{"state": "none"}, nil)
		}
	case "auth.begin":
		if mode == "fixture" {
			h.sendResponse(req, true, map[string]any{"state": "fixture"}, nil)
		} else if h.fixtureErr != "" {
			h.sendResponse(req, false, nil, h.fixtureModeError())
		} else {
			h.cmdAuthBegin(req)
		}
	case "auth.poll":
		h.cmdAuthPoll(req)
	case "auth.logout":
		h.ynison = nil
		h.persistTokens(nil)
		h.sendResponse(req, true, map[string]any{"state": "none"}, nil)
	}
}

func (h *helper) cmdConnect(req *request) {
	h.mu.Lock()
	if h.fixtureErr != "" {
		h.mu.Unlock()
		h.sendResponse(req, false, nil, h.fixtureModeError())
		return
	}
	if h.fixture != nil {
		h.connMode = "fixture"
	} else {
		h.connMode = ""
	}
	mode := h.connMode
	h.mu.Unlock()
	if mode == "" {
		h.sendResponse(req, false, nil, &ipcError{Code: "NETWORK_TIMEOUT", Detail: "ynison connect not implemented (P1)"})
		return
	}
	h.sendResponse(req, true, map[string]any{"connected": true, "mode": mode}, nil)
	h.emitSnapshot()
}

func (h *helper) cmdResync(req *request) {
	h.emitSnapshot()
	h.sendResponse(req, true, map[string]any{"ok": true}, nil)
}

func (h *helper) emitSnapshot() {
	h.mu.Lock()
	fs := h.fixture
	pos := 0
	if fs != nil && len(fs.queue) > 0 {
		pos = fs.pos
	}
	h.mu.Unlock()
	if fs == nil || len(fs.queue) == 0 {
		h.sendEvent("snapshot", map[string]any{
			"active": false, "item": nil, "revision": nil,
		})
		return
	}
	cur := fs.queue[pos]
	h.sendEvent("snapshot", map[string]any{
		"active": true, "paused": false,
		"item": cur.ID, "track": cur.ID,
		"position_ms": 0, "revision": fs.rev,
	})
}

func (h *helper) cmdPrepare(req *request) {
	var d struct {
		Item       string `json:"item"`
		Quality    string `json:"quality"`
		PositionMS int64  `json:"position_ms"`
	}
	if json.Unmarshal(req.Data, &d) != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "BAD_REQUEST"})
		return
	}
	h.mu.Lock()
	if h.fixtureErr != "" {
		err := h.fixtureModeError()
		h.mu.Unlock()
		h.sendResponse(req, false, nil, err)
		return
	}
	if h.fixture == nil {
		h.mu.Unlock()
		h.sendResponse(req, false, nil, &ipcError{Code: "PROVIDER_NOT_IMPLEMENTED", Detail: "live provider lands in P1; no fixture manifest supplied"})
		return
	}
	tr, found := h.fixture.find(d.Item)
	if !found {
		h.mu.Unlock()
		h.sendResponse(req, false, nil, &ipcError{Code: "FIXTURE_FORMAT_INVALID", Detail: "unknown fixture item " + d.Item})
		return
	}
	handle, err := h.fixture.prepare(tr)
	h.mu.Unlock()
	if err != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "FIXTURE_FORMAT_INVALID", Detail: err.Error()})
		return
	}
	var size int64
	if st, err := os.Stat(tr.Path); err == nil {
		size = st.Size()
	}
	h.sendResponse(req, true, map[string]any{
		"handle": handle, "codec": tr.Codec, "rate_hz": tr.RateHz,
		"bits": tr.Bits, "channels": tr.Channels, "duration_ms": tr.DurationMS,
		"size": size, "seekable": true,
	}, nil)
}

func (h *helper) cmdCancel(req *request) {
	var d struct {
		Handle string `json:"handle"`
	}
	json.Unmarshal(req.Data, &d)
	h.mu.Lock()
	if h.fixture != nil {
		h.fixture.cancel(d.Handle)
	}
	h.mu.Unlock()
	h.sendResponse(req, true, map[string]any{"ok": true}, nil)
}

func (h *helper) cmdRelease(req *request) {
	var d struct {
		Handle string `json:"handle"`
	}
	json.Unmarshal(req.Data, &d)
	h.mu.Lock()
	if h.fixture != nil {
		h.fixture.release(d.Handle)
	}
	h.mu.Unlock()
	h.sendResponse(req, true, map[string]any{"ok": true}, nil)
}

func (h *helper) cmdReport(req *request) {
	// Actual playback state reported by the plugin (position/state).
	h.sendResponse(req, true, map[string]any{"ok": true}, nil)
}

func (h *helper) cmdCommand(req *request) {
	// Remote control from the app (play/pause/next/previous/seek/volume)
	// is handled by the Ynison state machine (P1). Acknowledge for now.
	var d struct {
		Action     string `json:"action"`
		PositionMS int64  `json:"position_ms"`
	}
	json.Unmarshal(req.Data, &d)
	h.sendResponse(req, true, map[string]any{"ok": true, "handled_by": "controller"}, nil)
}

// helpers for filesystem state
func (h *helper) statePath(name string) string {
	return filepath.Join(h.stateDir, name)
}
