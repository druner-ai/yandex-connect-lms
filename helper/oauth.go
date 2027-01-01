// Package main — Yandex ID OAuth device flow (RFC 8628 style as implemented
// by Yandex). Credentials are the public ones of the official Yandex.Music
// Android app (published in the open-source yandex-music-api).
//
// Endpoints (verified):
//   POST https://oauth.yandex.ru/device/code   {client_id, device_id, device_name}
//       -> {device_code, user_code, verification_url, interval, expires_in}
//   POST https://oauth.yandex.ru/token
//       {grant_type=device_code, code, client_id, client_secret}
//       -> {access_token, refresh_token, token_type, expires_in}
//       errors: authorization_pending, slow_down, access_denied, expired_token

package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type oauthDeviceCodeResponse struct {
	DeviceCode      string `json:"device_code"`
	UserCode        string `json:"user_code"`
	VerificationURL string `json:"verification_url"`
	Interval        int    `json:"interval"`
	ExpiresIn       int    `json:"expires_in"`
}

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

// cmdAuthBegin starts the device flow; the token itself is never logged.
func (h *helper) cmdAuthBegin(req *request) {
	form := url.Values{}
	form.Set("client_id", oauthClientID)
	form.Set("device_id", h.deviceID)
	form.Set("device_name", h.deviceName)
	r, err := h.http.Post(oauthDeviceURL, "application/x-www-form-urlencoded",
		strings.NewReader(form.Encode()))
	if err != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_BEGIN_FAILED", Detail: err.Error()})
		return
	}
	defer r.Body.Close()
	if r.StatusCode != http.StatusOK {
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_BEGIN_FAILED",
			Detail: fmt.Sprintf("HTTP %d", r.StatusCode)})
		return
	}
	var resp oauthDeviceCodeResponse
	if err := json.NewDecoder(r.Body).Decode(&resp); err != nil {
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
	form := url.Values{}
	form.Set("grant_type", "device_code")
	form.Set("code", h.oauth.DeviceCode)
	form.Set("client_id", oauthClientID)
	form.Set("client_secret", oauthClientSecret)
	r, err := h.http.Post(oauthTokenURL, "application/x-www-form-urlencoded",
		strings.NewReader(form.Encode()))
	if err != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_POLL", Detail: err.Error()})
		return
	}
	defer r.Body.Close()
	var tok oauthTokenResponse
	if err := json.NewDecoder(r.Body).Decode(&tok); err != nil {
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_POLL", Detail: err.Error()})
		return
	}
	if tok.Error != "" {
		h.sendResponse(req, false, nil, &ipcError{Code: "AUTH_POLL", Detail: "oauth: " + tok.Error})
		return
	}
	h.persistTokens(&tok)
	h.oauth = nil
	h.armYnison(&tok)
	h.sendEvent("auth_changed", map[string]any{"state": "authorized"})
	h.sendResponse(req, true, map[string]any{"state": "authorized"}, nil)
}

// fetchAccountLogin asks the Yandex Music API which account the token
// belongs to. Returns the login, or "" on any failure.
func (h *helper) fetchAccountLogin(token string) string {
	reqh, err := http.NewRequest(http.MethodGet, "https://api.music.yandex.net/account/status", nil)
	if err != nil {
		return ""
	}
	reqh.Header.Set("Authorization", "OAuth "+token)
	reqh.Header.Set("X-Yandex-Music-Client", desktopClientUA)
	r, err := h.http.Do(reqh)
	if err != nil {
		fmt.Fprintf(os.Stderr, "account lookup http: %v\n", err)
		return ""
	}
	defer r.Body.Close()
	if r.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(r.Body, 512))
		fmt.Fprintf(os.Stderr, "account lookup status %d: %s\n", r.StatusCode, strings.TrimSpace(string(body)))
		return ""
	}
	var st struct {
		Account struct {
			Login string `json:"login"`
			Uid   int64  `json:"uid"`
		} `json:"account"`
	}
	// No read limit: the status response is larger than a few KiB and a
	// truncated body fails to decode.
	if err := json.NewDecoder(r.Body).Decode(&st); err != nil {
		fmt.Fprintf(os.Stderr, "account lookup decode: %v\n", err)
		return ""
	}
	return st.Account.Login
}

// armYnison (re)creates the Ynison client with the given token.
func (h *helper) armYnison(tok *oauthTokenResponse) {
	h.mu.Lock()
	deviceID := h.deviceID
	title := h.deviceName
	if title == "" {
		title = "Daphile Hi-Fi"
	}
	h.mu.Unlock()
	if deviceID == "" {
		// 0.0.26 F1 (P0, astra-6.3 validation): the derived ID must become
		// THE identity everywhere. h.deviceID stays empty unless we store
		// it here, so is_active (helper.go) compared against "" and every
		// handoff frame was misread mirror-like: empty active_device meant
		// "we are active", our own real ID meant "someone else is".
		deviceID = h.deriveDeviceID(tok)
		h.mu.Lock()
		h.deviceID = deviceID
		h.mu.Unlock()
	}
	h.ynison = newYnisonClient(deviceID, title, tok.AccessToken)

	// Best-effort: report which account this token belongs to. Never
	// blocks or fails the connection — diagnostics only.
	go func() {
		login := h.fetchAccountLogin(tok.AccessToken)
		if login == "" {
			// One retry after a short pause (transient network).
			time.Sleep(2 * time.Second)
			login = h.fetchAccountLogin(tok.AccessToken)
		}
		if login != "" {
			h.sendEvent("account_info", map[string]any{"login": login})
		} else {
			fmt.Fprintf(os.Stderr, "account lookup failed (see above); diagnostics skipped\n")
		}
	}()
	h.ynison.onState = h.onYnisonState
	h.ynison.onError = func(msg string) {
		h.sendEvent("ynison_error", map[string]any{"detail": msg})
	}
}

// deriveDeviceID returns a stable 12-hex Ynison device id: persisted in the
// state dir, derived from the token on first use (same approach as the
// reference yandex-music-api: sha256 of the token, first 12 hex chars).
func (h *helper) deriveDeviceID(tok *oauthTokenResponse) string {
	p := filepath.Join(h.stateDir, "device_id")
	if b, err := os.ReadFile(p); err == nil && len(b) >= 12 {
		return string(b[:12])
	}
	sum := sha256.Sum256([]byte("ynison-device:" + tok.AccessToken))
	id := hex.EncodeToString(sum[:6]) // 12 hex chars
	os.WriteFile(p, []byte(id), 0600)
	return id
}

// persistTokens stores tokens in the private state dir (0600), the same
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
	}
	if json.Unmarshal(b, &s) != nil || s.AccessToken == "" {
		return nil
	}
	return &oauthTokenResponse{AccessToken: s.AccessToken, RefreshToken: s.RefreshToken}
}
