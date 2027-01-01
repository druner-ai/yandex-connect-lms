// Package main — Ynison client (Yandex Music sync protocol) and Yandex ID
// OAuth device flow. The helper connects to Ynison as a PLAYER device so the
// user's official Yandex Music app can drive local LMS playback.
//
// Protocol facts (verified against yandex-music-api, see
// research/P0B1_YNISON_PROTOCOL.md):
//   - Redirector: WebSocket to
//     wss://ynison.music.yandex.ru/redirector.YnisonRedirectService/GetRedirectToYnison
//     with headers Origin + Authorization, subprotocols
//     ['Bearer','v2',<urlencoded device-info JSON>]; the server answers with a
//     single JSON frame {host, redirectTicket, sessionId, keepAliveParams}.
//   - State service: wss://{host}/ynison_state.YnisonStateService/PutYnisonState
//     with the same subprotocols plus Ynison-Redirect-Ticket and
//     Ynison-Session-Id. Frames are JSON (camelCase keys, enum names).
//   - Wire request captured from the reference library (betterproto to_dict).

package main

import (
	"crypto/rand"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

const (
	ynisonBaseHost    = "ynison.music.yandex.ru"
	ynisonRedirectURI = "wss://" + ynisonBaseHost + "/redirector.YnisonRedirectService/GetRedirectToYnison"
	ynisonStatePath   = "/ynison_state.YnisonStateService/PutYnisonState"
	ynisonOrigin      = "https://music.yandex.ru"

	ynisonAppName = "yandex-connect" // our app name in the device list
	ynisonType    = "WEB"            // DeviceType enum name (proto3 JSON)

	// Public OAuth credentials of the official Yandex.Music Android app
	// (published in the open-source yandex-music-api; not secret).
	oauthClientID     = "23cabbbdc6cd418abb4b39c32c41195d"
	oauthClientSecret = "53bc75238f0c4d08a118e51fe9203300"

	oauthDeviceURL = "https://oauth.yandex.ru/device/code"
	oauthTokenURL  = "https://oauth.yandex.ru/token"
)

// ---- redirect ----------------------------------------------------------------

type ynisonRedirect struct {
	Host           string           `json:"host"`
	RedirectTicket string           `json:"redirect_ticket"`
	SessionID      string           `json:"session_id"` // string on the wire
	KeepAlive      *ynisonKeepAlive `json:"keep_alive_params"`
}

type ynisonKeepAlive struct {
	TimeSeconds    int `json:"keep_alive_time_seconds"`
	TimeoutSeconds int `json:"keep_alive_timeout_seconds"`
}

// ---- ynison wire models (server frames, snake_case; requests are camelCase) ----

type ynisonStateFrame struct {
	PlayerState    *ynisonPlayerState `json:"player_state"`
	Devices        []ynisonDevice     `json:"devices"`
	ActiveDeviceID *string            `json:"active_device_id_optional"`
	TimestampMS    string             `json:"timestamp_ms"`
	Rid            string             `json:"rid"`
	Error          *ynisonServerError `json:"error"`
}

type ynisonServerError struct {
	Message    string `json:"message"`
	GRPCCode   int    `json:"grpc_code"`
	HTTPCode   int    `json:"http_code"`
	ErrorCode  string `json:"error_code"`
	BackoffMS  int    `json:"backoff_ms"`
	GoAwaySec  int    `json:"go_away_seconds"`
	// Wire format carries these NESTED under details with snake_case keys,
	// e.g. {"details":{"ynison-error-code":"400090001","ynison-go-away-for-seconds":"3600"}}.
	Details *struct {
		YnisonErrorCode  string `json:"ynison-error-code"`
		GoAwayForSeconds string `json:"ynison-go-away-for-seconds"`
		BackoffMillis    string `json:"ynison-backoff-millis"`
	} `json:"details"`
}

// goAwaySeconds returns the server-requested backoff in seconds, checking
// both the nested wire format and the legacy flat fields.
func (e *ynisonServerError) goAwaySeconds() int {
	if e.Details != nil && e.Details.GoAwayForSeconds != "" {
		if n, err := strconv.Atoi(e.Details.GoAwayForSeconds); err == nil && n > 0 {
			return n
		}
	}
	return e.GoAwaySec
}

type ynisonPlayerState struct {
	PlayerQueue *ynisonPlayerQueue `json:"player_queue"`
	Status      *ynisonStatus      `json:"status"`
	Device      *ynisonDevice      `json:"device"`
}

type ynisonPlayerQueue struct {
	EntityID           string           `json:"entity_id"`
	EntityType         string           `json:"entity_type"`
	CurrentPlayableIdx int              `json:"current_playable_index"`
	PlayableList       []ynisonPlayable `json:"playable_list"`
	Options            *ynisonOptions   `json:"options"`
	Version            *ynisonVersion   `json:"version"`
	FromOptional       string           `json:"from_optional"`
}

type ynisonPlayable struct {
	PlayableID       string  `json:"playable_id"`
	AlbumID          *string `json:"album_id_optional"`
	PlayableType     string  `json:"playable_type"`
	From             string  `json:"from"`
	Title            string  `json:"title"`
	CoverURL         *string `json:"cover_url_optional"`
	NavigationID     *string `json:"navigation_id_optional"`
	PlaybackActionID *string `json:"playback_action_id_optional"`
}

type ynisonOptions struct {
	RepeatMode string `json:"repeat_mode"`
}

type ynisonStatus struct {
	// int64 fields arrive as JSON strings (proto3 JSON convention)
	ProgressMS    string         `json:"progress_ms"`
	DurationMS    string         `json:"duration_ms"`
	Paused        bool           `json:"paused"`
	PlaybackSpeed float64        `json:"playback_speed"`
	Version       *ynisonVersion `json:"version"`
}

type ynisonVersion struct {
	DeviceID    string `json:"device_id"`
	Version     string `json:"version"`
	TimestampMS string `json:"timestamp_ms"`
}

type ynisonDevice struct {
	Info              *ynisonDeviceInfo   `json:"info"`
	Capabilities      *ynisonDeviceCaps   `json:"capabilities"`
	VolumeInfo        *ynisonDeviceVolume `json:"volume_info"`
	IsCurrentlyActive bool                `json:"is_currently_active"`
}

type ynisonDeviceInfo struct {
	DeviceID   string `json:"device_id"`
	Title      string `json:"title"`
	Type       string `json:"type"`
	AppName    string `json:"app_name"`
	AppVersion string `json:"app_version"`
}

type ynisonDeviceCaps struct {
	CanBePlayer           bool `json:"can_be_player"`
	CanBeRemoteController bool `json:"can_be_remote_controller"`
	VolumeGranularity     int  `json:"volume_granularity"`
}

type ynisonDeviceVolume struct {
	Volume  float64        `json:"volume"`
	Version *ynisonVersion `json:"version"`
}

// ---- outbound request builders (mirror of the reference library JSON) ---------

type ynisonRequest map[string]any

func ynisonFullStateRequest(deviceID, title string, active bool, status *ynisonStatus, interception string) ynisonRequest {
	playerStatus := map[string]any{
		"paused":        true,
		"playbackSpeed": 1,
		"version":       map[string]any{"deviceId": deviceID},
	}
	playerState := map[string]any{"status": playerStatus}
	if status != nil {
		playerStatus = map[string]any{
			"paused":        status.Paused,
			"progressMs":    status.ProgressMS,
			"durationMs":    status.DurationMS,
			"playbackSpeed": status.PlaybackSpeed,
			"version": map[string]any{
				"deviceId":    deviceID,
				"version":     fmt.Sprintf("%d", newVersionNumber()),
				"timestampMs": fmt.Sprintf("%d", nowMS()),
			},
		}
		playerState = map[string]any{"status": playerStatus}
	} else {
		// Cold-start registration only: declare an empty queue so the
		// server has our baseline (active confirmation omits it — absence
		// means "no queue change" in proto3).
		playerState["playerQueue"] = map[string]any{
			"entityType":           "VARIOUS",
			"currentPlayableIndex": -1,
			"options":              map[string]any{"repeatMode": "NONE"},
			"version":              map[string]any{"deviceId": deviceID},
			"fromOptional":         "",
		}
	}
	req := ynisonRequest{
		"updateFullState": map[string]any{
			"playerState": playerState,
			"device": map[string]any{
				"info": map[string]any{
					"deviceId":   deviceID,
					"title":      title,
					"type":       ynisonType,
					"appName":    ynisonAppName,
					"appVersion": Version,
				},
				"capabilities": map[string]any{
					"canBePlayer":           true,
					"canBeRemoteController": true,
				},
				"volumeInfo": map[string]any{},
			},
			"isCurrentlyActive": active,
		},
		"rid": newRequestID(),
	}
	if interception != "" {
		req["activityInterceptionType"] = interception
	}
	// playerActionTimestampMs: the epoch of the LAST player action. Cold
	// start (registration) has no prior action — MarshalX sends 0 there.
	// Status confirmations carry the current action time.
	if status == nil {
		req["playerActionTimestampMs"] = "0"
	} else {
		req["playerActionTimestampMs"] = fmt.Sprintf("%d", nowMS())
	}
	return req
}

func ynisonStatusRequest(deviceID string, status *ynisonStatus, interception string) ynisonRequest {
	req := ynisonRequest{
		"updatePlayingStatus": map[string]any{
			"playingStatus": map[string]any{
				// proto3 JSON: int64 fields travel as strings
				"progressMs":    status.ProgressMS,
				"durationMs":    status.DurationMS,
				"paused":        status.Paused,
				"playbackSpeed": 1,
				"version": map[string]any{
					"deviceId":    deviceID,
					"version":     fmt.Sprintf("%d", newVersionNumber()),
					"timestampMs": fmt.Sprintf("%d", nowMS()),
				},
			},
		},
		"playerActionTimestampMs": fmt.Sprintf("%d", nowMS()),
		"rid":                     newRequestID(),
	}
	if interception != "" {
		req["activityInterceptionType"] = interception
	}
	return req
}

func ynisonChangeTrackRequest(deviceID string, state *ynisonPlayerState, delta int) (ynisonRequest, bool) {
	q := state.PlayerQueue
	if q == nil {
		return nil, false
	}
	newIdx := q.CurrentPlayableIdx + delta
	if newIdx < 0 || newIdx >= len(q.PlayableList) {
		return nil, false
	}
	return ynisonRequest{
		"updatePlayerState": map[string]any{
			"playerState": map[string]any{
				"playerQueue": map[string]any{
					"entityType":           q.EntityType,
					"currentPlayableIndex": newIdx,
					"playableList":         []map[string]any{},
					"options":              map[string]any{"repeatMode": "NONE"},
					"version": map[string]any{
						"deviceId":    deviceID,
						"version":     fmt.Sprintf("%d", newVersionNumber()),
						"timestampMs": fmt.Sprintf("%d", nowMS()),
					},
					"fromOptional": q.FromOptional,
				},
				"status": map[string]any{
					"progressMs":    "0", // proto3 JSON: int64 as string
					"durationMs":    "0",
					"paused":        false,
					"playbackSpeed": 1,
					"version": map[string]any{
						"deviceId":    deviceID,
						"version":     fmt.Sprintf("%d", newVersionNumber()),
						"timestampMs": fmt.Sprintf("%d", nowMS()),
					},
				},
			},
		},
		"rid": newRequestID(),
	}, true
}

// ---- client -------------------------------------------------------------------

type ynisonClient struct {
	http     *http.Client
	deviceID string
	title    string
	token    string

	mu         sync.Mutex
	ws         *websocket.Conn
	running    bool
	stopCh     chan struct{}
	state      *ynisonStateFrame
	onState    func(*ynisonStateFrame) // set by the helper
	onError    func(string)
	// goAway is the server-requested quiet period (400090001 etc.); the
	// reconnect loop must honor it instead of hammering the frontends.
	goAway time.Duration
}

func newYnisonClient(deviceID, title, token string) *ynisonClient {
	return &ynisonClient{
		http: &http.Client{
			Timeout: 30 * time.Second,
			Transport: &http.Transport{
				TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12},
			},
		},
		deviceID: deviceID,
		title:    title,
		token:    token,
		stopCh:   make(chan struct{}),
	}
}

func (c *ynisonClient) deviceInfoJSON(redirect *ynisonRedirect) string {
	inner := map[string]any{
		"app_name": c.title,
		"type":     ynisonType,
	}
	innerB, _ := json.Marshal(inner)
	out := map[string]any{
		"Ynison-Device-Id":   c.deviceID,
		"Ynison-Device-Info": string(innerB),
	}
	if redirect != nil {
		out["Ynison-Redirect-Ticket"] = redirect.RedirectTicket
		out["Ynison-Session-Id"] = redirect.SessionID
	}
	b, _ := json.Marshal(out)
	return string(b)
}

func (c *ynisonClient) headers() http.Header {
	return http.Header{
		"Origin":        []string{ynisonOrigin},
		"Authorization": []string{"OAuth " + c.token},
	}
}

func (c *ynisonClient) subprotocols(redirect *ynisonRedirect) []string {
	return []string{"Bearer", "v2", url.QueryEscape(c.deviceInfoJSON(redirect))}
}

func (c *ynisonClient) dial(uri string, redirect *ynisonRedirect) (*websocket.Conn, error) {
	d := websocket.Dialer{
		Subprotocols:    c.subprotocols(redirect),
		HandshakeTimeout: 10 * time.Second,
		TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12},
	}
	conn, _, err := d.Dial(uri, c.headers())
	if err != nil {
		return nil, err
	}
	conn.SetReadLimit(16 << 20) // long queues exceed default limits
	return conn, nil
}

// redirect asks the redirector for the state backend.
func (c *ynisonClient) redirect() (*ynisonRedirect, error) {
	conn, err := c.dial(ynisonRedirectURI, nil)
	if err != nil {
		return nil, fmt.Errorf("ynison redirect dial: %w", err)
	}
	defer conn.Close()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	_, frame, err := conn.ReadMessage()
	if err != nil {
		return nil, fmt.Errorf("ynison redirect read: %w", err)
	}
	var r ynisonRedirect
	if err := json.Unmarshal(frame, &r); err != nil {
		return nil, fmt.Errorf("ynison redirect decode: %w", err)
	}
	if r.Host == "" || r.RedirectTicket == "" {
		return nil, fmt.Errorf("ynison redirect: incomplete response")
	}
	return &r, nil
}

// run connects to the state service and pumps frames until stop.
func (c *ynisonClient) run() error {
	redir, err := c.redirect()
	if err != nil {
		return err
	}
	uri := "wss://" + redir.Host + ynisonStatePath
	conn, err := c.dial(uri, redir)
	if err != nil {
		return fmt.Errorf("ynison state dial: %w", err)
	}
	c.mu.Lock()
	c.ws = conn
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		if c.ws == conn {
			c.ws = nil
		}
		c.mu.Unlock()
		conn.Close()
	}()

	// register as a player device
	req := ynisonFullStateRequest(c.deviceID, c.title, false, nil, "")
	b, _ := json.Marshal(req)
	if err := conn.WriteMessage(websocket.TextMessage, b); err != nil {
		return err
	}

	// Keepalive pings: the server answers every ping with a PONG and keeps
	// the session alive while pings flow (verified by the /tmp/ynprobe probe).
	// Start it UNCONDITIONALLY — if the redirect response omits
	// keep_alive_params, fall back to the default 60s, otherwise the
	// connection goes radio-silent and the server eventually closes it
	// (close 1005) or our own watchdog would have to kill it.
	ka := 60
	if redir.KeepAlive != nil && redir.KeepAlive.TimeSeconds > 0 {
		ka = redir.KeepAlive.TimeSeconds
	}
	go c.keepAlive(conn, time.Duration(ka)*time.Second)

	for {
		select {
		case <-c.stopCh:
			return nil
		default:
		}
		// NOTE: no read deadline here. The server pushes frames only on
		// state changes and can stay silent for a long time; a hard
		// deadline (previously 2 minutes) is both unnecessary — keepalive
		// pings every 60s are answered with PONGs (verified by probe) —
		// and harmful when the ping path hiccups: it killed healthy idle
		// sessions with "i/o timeout", the reconnect thrash then got the
		// device kicked with 400090001 go-away. Dead peers are detected by
		// TCP keepalive and the server's own close.
		_, frame, err := conn.ReadMessage()
		if err != nil {
			return err
		}
		var st ynisonStateFrame
		if err := json.Unmarshal(frame, &st); err != nil {
			c.emitError("bad frame: " + err.Error())
			continue
		}
		if st.Error != nil {
			if sec := st.Error.goAwaySeconds(); sec > 0 {
				c.mu.Lock()
				c.goAway = time.Duration(sec) * time.Second
				c.mu.Unlock()
				c.emitError(fmt.Sprintf("server error %s (grpc %d, http %d) — go away for %ds",
					st.Error.Message, st.Error.GRPCCode, st.Error.HTTPCode, sec))
			} else {
				c.emitError(fmt.Sprintf("server error %s (grpc %d, http %d)",
					st.Error.Message, st.Error.GRPCCode, st.Error.HTTPCode))
			}
			continue
		}
		c.mu.Lock()
		c.state = &st
		c.mu.Unlock()
		if c.onState != nil {
			c.onState(&st)
		}
	}
}

func (c *ynisonClient) keepAlive(conn *websocket.Conn, interval time.Duration) {
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-c.stopCh:
			return
		case <-t.C:
			conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(10*time.Second))
		}
	}
}

func (c *ynisonClient) emitError(msg string) {
	if c.onError != nil {
		c.onError(msg)
	}
}

// send marshals a request; safe to call from the IPC goroutine.
func (c *ynisonClient) send(req ynisonRequest) error {
	c.mu.Lock()
	conn := c.ws
	c.mu.Unlock()
	if conn == nil {
		return fmt.Errorf("ynison: not connected")
	}
	b, _ := json.Marshal(req)
	return conn.WriteMessage(websocket.TextMessage, b)
}

func (c *ynisonClient) stop() {
	close(c.stopCh)
	c.mu.Lock()
	if c.ws != nil {
		c.ws.Close()
	}
	c.mu.Unlock()
}

func (c *ynisonClient) currentState() *ynisonStateFrame {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.state
}

// ---- small helpers ------------------------------------------------------------

func newRequestID() string {
	// UUIDv4-shaped request id (astra-6.3 validation: MarshalX uses
	// random UUID4s; server-side correlation expects a proper UUID).
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return fmt.Sprintf("r%d", time.Now().UnixNano())
	}
	b[6] = (b[6] & 0x0f) | 0x40 // version 4
	b[8] = (b[8] & 0x3f) | 0x80 // variant 10
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

var rndCounter uint64

func newVersionNumber() int64 {
	rndCounter++
	return int64(time.Now().UnixNano()<<1) + int64(rndCounter&0xffff)
}

func nowMS() int64 { return time.Now().UnixMilli() }
func nowNS() uint64 { return uint64(time.Now().UnixNano()) }
