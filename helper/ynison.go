// Package main — Ynison client (Yandex Music multiroom protocol) and
// Yandex ID OAuth device flow. The helper acts as a Ynison device so the
// user's official Yandex Music app drives local LMS playback.
//
// P0-B1 scope: connect to Ynison, observe player state / playing queue,
// resolve the current track to a streamable URL (lossless preferred) and
// expose it to the plugin over the existing IPC (opaque prepare handles).
//
// Protocol details come from the open-source research report
// (P0B1_YNISON_PROTOCOL.md); constants marked with the field names used by
// ynison redirector / yandex-music-api.

package main

import (
	"crypto/tls"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// ---- endpoints -------------------------------------------------------------

const (
	ynisonRedirectorHost = "ynison.music.yandex.ru"
	// TODO(research): exact path confirmed by the protocol report.
	ynisonRedirectorPath = "/redirector/YandexMusic"

	apiMusicHost   = "api.music.yandex.net"
	oauthDeviceURL = "https://oauth.yandex.ru/device/code"
	oauthTokenURL  = "https://oauth.yandex.ru/token"

	// Public Yandex.Music client id (non-secret, widely published).
	oauthClientID = "23cabbbdc6cd418abb4b39c32c41195d"
	// TODO(research): exact scope value (e.g. "yandex-music:all") confirmed.
	oauthScope = ""
)

// ---- ynison wire types (JSON, field names per research report) -------------

// ynisonRedirect is the GetRedirectToYnison response.
type ynisonRedirect struct {
	Host   string `json:"host"`
	Port   int    `json:"port"`
	Ticket string `json:"ticket"`
	// TODO(research): confirm fields (OK flag, maybe proto base64).
	OK bool `json:"ok"`
}

// ynisonSessionPayload is sent once after connecting (upsert session).
type ynisonSessionPayload struct {
	DeviceID string `json:"device_id"`
	// TODO(research): exact schema (user_id, session fields, proto encoding).
}

// ynisonEvent is a decoded frame from the server. The wire format may be
// JSON or protobuf — the report decides; this struct is the neutral model.
type ynisonEvent struct {
	// TODO(research): real schema once the report lands.
	PlayerState *ynisonPlayerState `json:"player_state"`
}

type ynisonPlayerState struct {
	// TODO(research): real schema once the report lands.
}

// ---- client -----------------------------------------------------------------

type ynisonClient struct {
	http     *http.Client
	deviceID string
	token    string // OAuth access token (owner-provided via plugin settings)
	host     string // ws host from redirector
	port     int
	ticket   string
}

func newYnisonClient(deviceID, token string) *ynisonClient {
	return &ynisonClient{
		http: &http.Client{
			Timeout: 15 * time.Second,
			Transport: &http.Transport{
				TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12},
			},
		},
		deviceID: deviceID,
		token:    token,
	}
}

// redirect asks the redirector for the Ynison backend address/ticket.
func (c *ynisonClient) redirect() error {
	u := "https://" + ynisonRedirectorHost + ynisonRedirectorPath +
		"?device_id=" + url.QueryEscape(c.deviceID)
	req, err := http.NewRequest(http.MethodGet, u, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "OAuth "+c.token)
	// TODO(research): required X-Yandex-Music-Client and other headers.

	resp, err := c.http.Do(req)
	if err != nil {
		return fmt.Errorf("ynison redirector: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("ynison redirector: HTTP %d", resp.StatusCode)
	}
	var r ynisonRedirect
	if err := json.NewDecoder(resp.Body).Decode(&r); err != nil {
		return fmt.Errorf("ynison redirector: decode: %w", err)
	}
	c.host, c.port, c.ticket = r.Host, r.Port, r.Ticket
	return nil
}

// wsURL builds the WebSocket URL; details confirmed by the report.
func (c *ynisonClient) wsURL() string {
	scheme := "wss"
	// TODO(research): query param names (ticket=, device_id=) — confirm.
	q := url.Values{}
	q.Set("device_id", c.deviceID)
	q.Set("ticket", c.ticket)
	return fmt.Sprintf("%s://%s:%d/?%s", scheme, c.host, c.port, q.Encode())
}

// ---- OAuth device flow -------------------------------------------------------

type oauthDeviceCodeResponse struct {
	DeviceCode      string `json:"device_code"`
	UserCode        string `json:"user_code"`
	VerificationURL string `json:"verification_url"`
	Interval        int    `json:"interval"`
	ExpiresIn       int    `json:"expires_in"`
}

// oauthDeviceFlow is the pending device-code flow state (kept in memory;
// the device_code is not persisted — a restart starts a fresh flow).
type oauthDeviceFlow struct {
	DeviceCode      string
	UserCode        string
	VerificationURL string
	Interval        int
	StartedAt       time.Time
}

type oauthTokenResponse struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	TokenType    string `json:"token_type"`
	ExpiresIn    int    `json:"expires_in"`
	Error        string `json:"error"`
}

// ---- OAuth device flow -------------------------------------------------------

// cmdAuthBegin starts the device flow and returns the user code + URL for
// the plugin settings page. The token itself is never printed/logged.
func (h *helper) cmdAuthBegin(req *request) {
	resp, err := h.authBegin()
	if err != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_BEGIN_FAILED", Detail: err.Error()})
		return
	}
	h.oauth = &oauthDeviceFlow{
		DeviceCode:      resp.DeviceCode,
		UserCode:        resp.UserCode,
		VerificationURL: resp.VerificationURL,
		Interval:        resp.Interval,
		StartedAt:       time.Now(),
	}
	h.sendResponse(req, true, map[string]any{
		"state":            "pending",
		"user_code":        resp.UserCode,
		"verification_url": resp.VerificationURL,
		"interval":         resp.Interval,
	}, nil)
}

// cmdAuthPoll exchanges the device_code; on success persists tokens and
// arms the Ynison client.
func (h *helper) cmdAuthPoll(req *request) {
	if h.oauth == nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_NOT_PENDING", Detail: "no device flow in progress"})
		return
	}
	tok, err := h.authPoll(h.oauth.DeviceCode)
	if err != nil {
		// oauth: authorization_pending / slow_down / access_denied
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_POLL", Detail: err.Error()})
		return
	}
	h.persistTokens(tok)
	h.oauth = nil
	h.mu.Lock()
	deviceID := h.deviceID
	h.mu.Unlock()
	h.ynison = newYnisonClient(deviceID, tok.AccessToken)
	h.sendEvent("auth_changed", map[string]any{"state": "authorized"})
	h.sendResponse(req, true, map[string]any{"state": "authorized"}, nil)
}

func (h *helper) authBegin() (*oauthDeviceCodeResponse, error) {
	form := url.Values{}
	form.Set("client_id", oauthClientID)
	if oauthScope != "" {
		form.Set("scope", oauthScope)
	}
	reqh, err := http.NewRequest(http.MethodPost, oauthDeviceURL,
		strings.NewReader(form.Encode()))
	if err != nil {
		return nil, err
	}
	reqh.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := h.http.Do(reqh)
	if err != nil {
		return nil, fmt.Errorf("oauth device code: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("oauth device code: HTTP %d", resp.StatusCode)
	}
	var r oauthDeviceCodeResponse
	if err := json.NewDecoder(resp.Body).Decode(&r); err != nil {
		return nil, err
	}
	return &r, nil
}

// authPoll exchanges device_code for tokens (or a pending/denied error).
func (h *helper) authPoll(deviceCode string) (*oauthTokenResponse, error) {
	form := url.Values{}
	form.Set("grant_type", "device_code")
	form.Set("code", deviceCode)
	form.Set("client_id", oauthClientID)
	reqh, err := http.NewRequest(http.MethodPost, oauthTokenURL,
		strings.NewReader(form.Encode()))
	if err != nil {
		return nil, err
	}
	reqh.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := h.http.Do(reqh)
	if err != nil {
		return nil, fmt.Errorf("oauth token poll: %w", err)
	}
	defer resp.Body.Close()
	var r oauthTokenResponse
	if err := json.NewDecoder(resp.Body).Decode(&r); err != nil {
		return nil, err
	}
	if r.Error != "" {
		return nil, fmt.Errorf("oauth: %s", r.Error)
	}
	return &r, nil
}

// persistTokens stores tokens in the private state dir (0700), the same
// pattern other LMS plugins use (plaintext tokens in plugin-owned storage).
func (h *helper) persistTokens(tok *oauthTokenResponse) {
	p := filepath.Join(h.stateDir, "auth.json")
	if tok == nil {
		os.Remove(p)
		return
	}
	b, _ := json.Marshal(map[string]any{
		"access_token":  tok.AccessToken,
		"refresh_token": tok.RefreshToken,
		"expires_at":    time.Now().Add(time.Duration(tok.ExpiresIn) * time.Second).Unix(),
	})
	os.WriteFile(p, b, 0600)
}

func (h *helper) loadTokens() *oauthTokenResponse {
	b, err := os.ReadFile(filepath.Join(h.stateDir, "auth.json"))
	if err != nil {
		return nil
	}
	var s struct {
		AccessToken  string `json:"access_token"`
		RefreshToken string `json:"refresh_token"`
		ExpiresAt    int64  `json:"expires_at"`
	}
	if json.Unmarshal(b, &s) != nil || s.AccessToken == "" {
		return nil
	}
	return &oauthTokenResponse{AccessToken: s.AccessToken, RefreshToken: s.RefreshToken}
}
