package main

// helper state, dispatch and command handlers.

import (
	"bufio"
	"encoding/json"
	"fmt"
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

	fixture *fixtureServer

	connMode string // "fixture" | "" (not connected)
}

func newHelper(stateDir, manifest string) *helper {
	h := &helper{stateDir: stateDir}
	os.MkdirAll(stateDir, 0700)
	if manifest != "" {
		if fs, err := loadFixture(manifest); err == nil {
			h.fixture = fs
		} else {
			fmt.Fprintf(os.Stderr, "fixture load failed: %v\n", err)
		}
	}
	return h
}

func (h *helper) mode() string {
	if h.fixture != nil {
		return "fixture"
	}
	return "live"
}

func (h *helper) shutdown() {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.fixture != nil {
		h.fixture.stop()
	}
}

func (h *helper) dispatch(req *request) {
	switch req.Op {
	case "hello":
		h.cmdHello(req)
	case "configure":
		h.cmdConfigure(req)
	case "auth.begin", "auth.status", "auth.logout":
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
	h.sendResponse(req, true, map[string]any{
		"version":      Version,
		"protocol":     ProtoVersion,
		"name":         HelperName,
		"mode":         h.mode(),
		"capabilities": []string{"prepare", "cancel", "release", "resync", "report", "command", "auth", "ynison"},
	}, nil)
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
	h.mu.Lock()
	mode := h.mode()
	h.mu.Unlock()
	switch req.Op {
	case "auth.status":
		if mode == "fixture" {
			h.sendResponse(req, true, map[string]any{"state": "fixture", "account": "test-fixture"}, nil)
		} else {
			h.sendResponse(req, true, map[string]any{"state": "none"}, nil)
		}
	case "auth.begin":
		if mode == "fixture" {
			h.sendResponse(req, true, map[string]any{"state": "fixture"}, nil)
		} else {
			// Live mode: interactive provider sign-in is not implemented yet (P1).
			h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_REQUIRED", Detail: "interactive sign-in lands in P1"})
		}
	case "auth.logout":
		h.sendResponse(req, true, map[string]any{"state": "none"}, nil)
	}
}

func (h *helper) cmdConnect(req *request) {
	h.mu.Lock()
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
	defer h.mu.Unlock()
	if h.fixture == nil || len(h.fixture.queue) == 0 {
		h.sendEvent("snapshot", map[string]any{
			"active": false, "item": nil, "revision": nil,
		})
		return
	}
	cur := h.fixture.queue[h.fixture.pos]
	h.sendEvent("snapshot", map[string]any{
		"active": true, "paused": false,
		"item": cur.ID, "track": cur.ID,
		"position_ms": 0, "revision": h.fixture.rev,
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
	if h.fixture == nil {
		h.mu.Unlock()
		h.sendResponse(req, false, nil, &ipcError{Code: "FORMAT_UNAVAILABLE", Detail: "no fixture manifest"})
		return
	}
	tr, found := h.fixture.find(d.Item)
	if !found {
		h.mu.Unlock()
		h.sendResponse(req, false, nil, &ipcError{Code: "FORMAT_UNAVAILABLE", Detail: "unknown item " + d.Item})
		return
	}
	handle, err := h.fixture.prepare(tr)
	h.mu.Unlock()
	if err != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "FORMAT_UNAVAILABLE", Detail: err.Error()})
		return
	}
	h.sendResponse(req, true, map[string]any{
		"handle": handle, "codec": tr.Codec, "rate_hz": tr.RateHz,
		"bits": tr.Bits, "channels": tr.Channels, "duration_ms": tr.DurationMS,
		"seekable": true,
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
