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
	"strconv"
	"sync"
	"time"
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

	lastState map[string]any // last compact ynison_state payload (resync re-emit)

	fixture      *fixtureServer
	fixtureErr   string // "" | FIXTURE_* code
	fixtureError string // human detail for fixtureErr

	live  *liveServer // live-mode audio proxy (Yandex CDN streams)
	http  *http.Client
	ynison *ynisonClient    // nil until authorized
	oauth  *oauthDeviceFlow // pending device-code flow

	connMode string // "fixture" | "" (not connected)
}

func newHelper(stateDir, manifest string, throttle bool) *helper {
	h := &helper{stateDir: stateDir}
	os.MkdirAll(stateDir, 0700)
	h.http = &http.Client{Timeout: 15e9}
	h.live = newLiveServer(h)
	h.live.throttle = throttle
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
	if h.live != nil {
		h.live.stop()
	}
	if h.ynison != nil {
		h.ynison.stop()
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
	case "ynison.connect":
		h.cmdConnect(req)
	case "ynison.disconnect":
		h.cmdDisconnect(req)
	case "ynison.report":
		h.cmdYnisonReport(req)
	case "ynison.command":
		h.cmdYnisonCommand(req)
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
		} else if h.loadTokens() != nil {
			h.sendResponse(req, true, map[string]any{"state": "authorized"}, nil)
		} else {
			h.sendResponse(req, true, map[string]any{"state": "none"}, nil)
		}
	case "auth.begin":
		if mode == "fixture" {
			// OAuth sign-in is orthogonal to the audio provider mode, but a
			// fixture stand's playback must never touch the real provider;
			// auth.begin reaching oauth.yandex.ru from fixture mode is
			// explicitly refused (no fixture->live fallback, ever).
			h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_IN_FIXTURE_MODE",
				Detail: "fixture stand: sign-in disabled; use a release build"})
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
		h.mu.Unlock()
		h.sendResponse(req, true, map[string]any{"connected": true, "mode": "fixture"}, nil)
		h.emitSnapshot()
		return
	}
	yn := h.ynison
	h.mu.Unlock()
	if yn == nil {
		if tok := h.loadTokens(); tok != nil {
			// NB: armYnison takes h.mu internally — call it unlocked
			// (cmdConnect must not hold h.mu here or it deadlocks).
			h.armYnison(tok)
			h.mu.Lock()
			yn = h.ynison
			h.mu.Unlock()
		}
	}
	if yn == nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_REQUIRED", Detail: "sign in first"})
		return
	}
	// Start (or restart) the state connection in the background.
	go h.ynisonLoop(yn)
	h.sendResponse(req, true, map[string]any{"connected": true, "mode": "ynison"}, nil)
}

// ynisonLoop keeps the Ynison state connection alive with backoff. A
// server-requested go-away (400090001 ban) overrides the backoff: hammering
// the frontends while banned only extends the ban.
func (h *helper) ynisonLoop(yn *ynisonClient) {
	backoff := time.Second
	for {
		err := yn.run()
		if err == nil {
			return // clean stop
		}
		h.sendEvent("ynison_connection_lost", map[string]any{"detail": err.Error()})
		wait := backoff
		yn.mu.Lock()
		if yn.goAway > wait {
			wait = yn.goAway
		}
		yn.goAway = 0
		yn.mu.Unlock()
		select {
		case <-yn.stopCh:
			return
		case <-time.After(wait):
		}
		if backoff < 30*time.Second {
			backoff *= 2
		}
		h.sendEvent("ynison_reconnecting", map[string]any{"backoff_s": int(backoff.Seconds())})
	}
}

func (h *helper) cmdDisconnect(req *request) {
	h.mu.Lock()
	yn := h.ynison
	h.connMode = ""
	h.mu.Unlock()
	if yn != nil {
		yn.stop()
	}
	h.sendResponse(req, true, map[string]any{"connected": false}, nil)
}

// cmdYnisonReport pushes our local playback status to Ynison (player role).
func (h *helper) cmdYnisonReport(req *request) {
	// The Perl side (JSON::XS) may encode the int64 fields as JSON
	// STRINGS ("60000"); a typed int64 target then fails the unmarshal
	// and silently zeros the whole struct (observed on the stand).
	// Parse field-by-field, accepting number-or-string.
	var raw map[string]json.RawMessage
	_ = json.Unmarshal(req.Data, &raw)
	parseInt64 := func(key string) int64 {
		raw, ok := raw[key]
		if !ok {
			return 0
		}
		var n int64
		if err := json.Unmarshal(raw, &n); err != nil {
			var s string
			if err2 := json.Unmarshal(raw, &s); err2 != nil {
				return 0
			}
			v, err3 := strconv.ParseInt(s, 10, 64)
			if err3 != nil {
				return 0
			}
			return v
		}
		return n
	}
	var pausedN int
	_ = json.Unmarshal(raw["paused"], &pausedN)
	paused := pausedN != 0
	progressMS := parseInt64("progress_ms")
	durationMS := parseInt64("duration_ms")
	var interception string
	_ = json.Unmarshal(raw["interception"], &interception)
	var confirmN int
	_ = json.Unmarshal(raw["confirm_active"], &confirmN)
	h.mu.Lock()
	yn := h.ynison
	deviceID := h.deviceID
	title := h.deviceName
	h.mu.Unlock()
	if yn == nil {
		// 0.0.25: on the fixture stand there is no live Ynison channel —
		// simulate the transport stage with a mock write so the T22 chain
		// (Controller -> IPC -> Helper -> transport) is observable end to
		// end. The release/live path is unchanged (AUTH_REQUIRED).
		if h.mode() == "fixture" {
			fmt.Fprintf(os.Stderr,
				"[fixture-mock-transport] ynison.report received paused=%v progress_ms=%d duration_ms=%d interception=%q confirm_active=%d -> mock WS write OK\n",
				paused, progressMS, durationMS, interception, confirmN)
			h.sendEvent("ynison_report_transport", map[string]any{
				"paused":         paused,
				"progress_ms":    progressMS,
				"duration_ms":    durationMS,
				"interception":   interception,
				"confirm_active": confirmN,
				"transport":      "fixture-mock",
				"raw":            string(req.Data),
			})
			h.sendResponse(req, true, map[string]any{"ok": true, "transport": "fixture-mock"}, nil)
			return
		}
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_REQUIRED"})
		return
	}
	st := &ynisonStatus{
		ProgressMS:    fmt.Sprintf("%d", progressMS),
		DurationMS:    fmt.Sprintf("%d", durationMS),
		Paused:        paused,
		PlaybackSpeed: 1,
	}
	var out ynisonRequest
	if confirmN != 0 {
		// Active-confirmation path (0.0.26): a handoff must be ANSWERED
		// as an active player, not as a passive status observer. The app
		// otherwise treats the transfer as failed and revokes it after
		// the takeover timeout (~10 s, MarshalX _TAKEOVER_TIMEOUT_MS).
		out = ynisonFullStateRequest(deviceID, title, true, st, interception)
	} else {
		out = ynisonStatusRequest(deviceID, st, interception)
	}
	if err := yn.send(out); err != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "YNS_DISCONNECTED", Detail: err.Error()})
		return
	}
	h.sendResponse(req, true, map[string]any{"ok": true}, nil)
}

// cmdYnisonCommand: next/prev/pause/resume against the active device.
func (h *helper) cmdYnisonCommand(req *request) {
	var d struct {
		Action string `json:"action"`
	}
	json.Unmarshal(req.Data, &d)
	h.mu.Lock()
	yn := h.ynison
	deviceID := h.deviceID
	h.mu.Unlock()
	if yn == nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_REQUIRED"})
		return
	}
	state := yn.currentState()
	if state == nil || state.PlayerState == nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "YNS_NO_STATE", Detail: "no server state yet"})
		return
	}
	var err error
	switch d.Action {
	case "pause", "resume":
		st := state.PlayerState.Status
		paused := d.Action == "pause"
		if st == nil {
			h.sendResponse(req, false, nil, &ipcError{Code: "YNS_NO_STATE"})
			return
		}
		err = yn.send(ynisonStatusRequest(deviceID, &ynisonStatus{
			ProgressMS: st.ProgressMS, DurationMS: st.DurationMS,
			Paused: paused, PlaybackSpeed: 1,
		}, ""))
	case "next":
		req2, ok := ynisonChangeTrackRequest(deviceID, state.PlayerState, 1)
		if !ok {
			h.sendResponse(req, false, nil, &ipcError{Code: "YNS_QUEUE_BOUNDARY"})
			return
		}
		err = yn.send(req2)
	case "prev":
		req2, ok := ynisonChangeTrackRequest(deviceID, state.PlayerState, -1)
		if !ok {
			h.sendResponse(req, false, nil, &ipcError{Code: "YNS_QUEUE_BOUNDARY"})
			return
		}
		err = yn.send(req2)
	default:
		h.sendResponse(req, false, nil, &ipcError{Code: "BAD_REQUEST", Detail: "unknown action " + d.Action})
		return
	}
	if err != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "YNS_DISCONNECTED", Detail: err.Error()})
		return
	}
	h.sendResponse(req, true, map[string]any{"ok": true}, nil)
}

// onYnisonState forwards a compact, plugin-friendly view of the state.
func (h *helper) onYnisonState(st *ynisonStateFrame) {
	if st.PlayerState == nil || st.PlayerState.PlayerQueue == nil {
		return
	}
	q := st.PlayerState.PlayerQueue
	data := map[string]any{
		"paused":    false,
		"has_state": true,
		"rid":       st.Rid,
	}
	var activeID string
	if st.ActiveDeviceID != nil {
		activeID = *st.ActiveDeviceID
	}
	data["active_device_id"] = activeID
	data["is_active"] = activeID == h.deviceID
	if st.PlayerState.Status != nil {
		s := st.PlayerState.Status
		data["paused"] = s.Paused
		data["progress_ms"] = atoi64(s.ProgressMS)
		data["duration_ms"] = atoi64(s.DurationMS)
		data["playback_speed"] = s.PlaybackSpeed
	}
	if q.CurrentPlayableIdx >= 0 && q.CurrentPlayableIdx < len(q.PlayableList) {
		p := q.PlayableList[q.CurrentPlayableIdx]
		data["playable"] = map[string]any{
			"playable_id":   p.PlayableID,
			"title":         p.Title,
			"album_id":      p.AlbumID,
			"playable_type": p.PlayableType,
			"from":          p.From,
			"cover_url":     p.CoverURL,
		}
	}
	data["queue_len"] = len(q.PlayableList)
	data["queue_index"] = q.CurrentPlayableIdx
	h.mu.Lock()
	h.lastState = data
	h.mu.Unlock()
	h.sendEvent("ynison_state", data)
}

func (h *helper) cmdResync(req *request) {
	h.emitSnapshot()
	// Re-emit the last known Ynison state so the plugin can re-validate
	// after a rebind (player appeared in LMS) without waiting for the
	// next server frame. None in fixture mode — the plugin keeps its own
	// pending latch there.
	h.mu.Lock()
	ls := h.lastState
	h.mu.Unlock()
	if ls != nil {
		h.sendEvent("ynison_state", ls)
	}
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
		TrackID    string `json:"track_id"`
		Title      string `json:"title"`
		Quality    string `json:"quality"`
		PositionMS int64  `json:"position_ms"`
		DurationMS int64  `json:"duration_ms"`
	}
	if json.Unmarshal(req.Data, &d) != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "BAD_REQUEST"})
		return
	}

	// Live path: resolve a real Yandex.Music track.
	if d.TrackID != "" {
		h.mu.Lock()
		fixtureMode := h.fixture != nil
		h.mu.Unlock()
		if fixtureMode {
			// 0.0.25: fixture stand must exercise the LIVE Controller path
			// (ynison_state -> _play_ynison_track -> prepare(track_id)).
			// Content acquisition differs (fixture), LMS management does
			// not: map the numeric track_id onto a deterministic fixture
			// item. "0" stays a deliberate FAIL for recovery tests.
			if !isDigits(d.TrackID) || d.TrackID == "0" {
				h.sendResponse(req, false, nil, &ipcError{Code: "FIXTURE_TRACK_NOT_FOUND",
					Detail: "fixture stand: no fixture for track_id " + d.TrackID})
				return
			}
			d.Item = fixtureItemForTrackID(d.TrackID)
		} else {
			if h.ynison == nil {
				if tok := h.loadTokens(); tok != nil {
					h.armYnison(tok)
				}
			}
			if h.ynison == nil {
				h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_REQUIRED", Detail: "no Yandex token"})
				return
			}
			pl, handle, err := h.live.prepare(d.TrackID, d.Title, d.DurationMS)
			if err != nil {
				h.sendResponse(req, false, nil, &ipcError{Code: "TRACK_RESOLVE_FAILED", Detail: err.Error()})
				return
			}
			h.sendResponse(req, true, map[string]any{
				"handle": handle, "codec": pl.codec, "title": pl.title,
				"size": pl.size, "seekable": true, "track_id": d.TrackID,
				// rate_hz/bits/channels are not advertised by file-info: UNKNOWN
				"rate_hz": 0, "bits": 0, "channels": 0, "duration_ms": d.DurationMS,
			}, nil)
			return
		}
	}

	// Fixture path (unchanged).
	h.mu.Lock()
	if h.fixtureErr != "" {
		err := h.fixtureModeError()
		h.mu.Unlock()
		h.sendResponse(req, false, nil, err)
		return
	}
	if h.fixture == nil {
		h.mu.Unlock()
		h.sendResponse(req, false, nil, &ipcError{Code: "PROVIDER_NOT_IMPLEMENTED", Detail: "no fixture manifest and no track_id supplied"})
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
	if h.live != nil {
		h.live.release(d.Handle)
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
	if h.live != nil {
		h.live.release(d.Handle)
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
