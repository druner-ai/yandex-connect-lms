package main

import (
	"bufio"
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

// T34 exercises the actual wire decoder and serialized IPC, not test_frame.
func TestT34Frames(t *testing.T) {
	var output bytes.Buffer
	h := &helper{deviceID: "stand", out: bufio.NewWriter(&output)}
	send := func(frame string) map[string]any {
		t.Helper()
		output.Reset()
		var st ynisonStateFrame
		if err := json.Unmarshal([]byte(frame), &st); err != nil {
			t.Fatal(err)
		}
		h.onYnisonState(&st)
		var e struct {
			Op   string
			Data map[string]any
		}
		if json.Unmarshal(output.Bytes(), &e) != nil || e.Op != "ynison_state" {
			t.Fatalf("missing state: %s", frame)
		}
		return e.Data
	}
	for i := 0; i < 2; i++ {
		d := send(`{"active_device_id_optional":"stand","timestamp_ms":"900","player_state":{"player_queue":{"playable_list":[{"playable_id":"300"}],"version":{"device_id":"peer","version":"7"}},"status":{"paused":true,"progress_ms":"35000","duration_ms":"60000","version":{"device_id":"stand","version":"8","timestamp_ms":"800"}}}}`)
		if d["is_active"] != true || d["status_self"] != true || d["progress_ms"] != float64(35000) || d["queue_version"] != "7" || d["status_version"] != "8" || d["status_ts"] != "800" || d["server_ts"] != "900" {
			t.Fatal(d)
		}
	}
	d := send(`{"active_device_id_optional":"stand","player_state":{"player_queue":{}}}`)
	if d["has_queue"] != true || d["paused"] != nil || d["playable"] != nil {
		t.Fatal(d)
	}
	d = send(`{"active_device_id_optional":"stand","player_state":{"status":{"paused":false,"progress_ms":"0"}}}`)
	if d["has_queue"] != false || d["paused"] != false || d["progress_ms"] != float64(0) || d["duration_ms"] != nil {
		t.Fatal(d)
	}
	d = send(`{"active_device_id_optional":"stand","player_state":{"status":{"duration_ms":"60000"}}}`)
	if d["paused"] != nil || d["progress_ms"] != nil {
		t.Fatal(d)
	}
	for _, frame := range []string{`{"active_device_id_optional":""}`, `{}`, `{"active_device_id_optional":"peer"}`} {
		if d = send(frame); d["is_active"] != false {
			t.Fatal(d)
		}
	}
	if d = send(`{"active_device_id_optional":"stand"}`); d["is_active"] != true || d["paused"] != nil {
		t.Fatal(d)
	}
	h.deviceID = ""
	if d = send(`{"active_device_id_optional":"","player_state":{"player_queue":{}}}`); d["is_active"] != false {
		t.Fatal(d)
	}
}

func TestT34SeekRange(t *testing.T) {
	// Synthetic bytes only. Exercise the real live-source reader on loopback,
	// including a CDN that ignores Range, at a non-block-aligned offset.
	plain := bytes.Repeat([]byte("test fixture bytes"), 64)
	key := make([]byte, 16)
	b, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	encrypted := make([]byte, len(plain))
	cipher.NewCTR(b, make([]byte, 16)).XORKeyStream(encrypted, plain)
	for _, ignore := range []bool{true, false} {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if !ignore {
				http.ServeContent(w, r, "fixture", time.Time{}, bytes.NewReader(encrypted))
				return
			}
			w.Write(encrypted)
		}))
		defer server.Close()
		source := &encrawSource{url: server.URL, key: key, size: int64(len(plain))}
		for _, off := range []int64{0, 83, 128} {
			body, err := source.Open(off)
			if err != nil {
				t.Fatal(err)
			}
			got, err := io.ReadAll(body)
			body.Close()
			if err != nil || !bytes.Equal(got, plain[off:]) {
				t.Errorf("wrong range: ignore=%v offset=%d bytes=%d", ignore, off, len(got))
			}
		}
	}
}

// Local transport only: the helper must emit a status request (never a
// partial full-state claim), with distinct IPC and write evidence.
func TestT34StatusWrite(t *testing.T) {
	messages := make(chan map[string]any, 2)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var up websocket.Upgrader
		ws, err := up.Upgrade(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer ws.Close()
		_ = ws.SetReadDeadline(time.Now().Add(3 * time.Second))
		var frame map[string]any
		if err := ws.ReadJSON(&frame); err != nil {
			t.Error(err)
			return
		}
		messages <- frame
	}))
	defer server.Close()
	var output bytes.Buffer
	h := &helper{deviceID: "stand", out: bufio.NewWriter(&output)}
	for i := 0; i < 2; i++ {
		output.Reset()
		yn := newYnisonClient(h.deviceID, "stand", "")
		ws, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(server.URL, "http"), nil)
		if err != nil {
			t.Fatal(err)
		}
		yn.ws = ws
		h.ynison = yn
		h.cmdYnisonReport(&request{ID: "p1", Data: json.RawMessage(`{"paused":1,"progress_ms":"35000","duration_ms":60000,"confirm_active":1}`)})
		select {
		case m := <-messages:
			if m["updateFullState"] != nil || m["activityInterceptionType"] != "DO_NOT_INTERCEPT_BY_DEFAULT" {
				t.Fatal(m)
			}
			st := m["updatePlayingStatus"].(map[string]any)["playingStatus"].(map[string]any)
			if st["version"].(map[string]any)["deviceId"] != "stand" || st["paused"] != true || st["progressMs"] != "35000" {
				t.Fatal(st)
			}
			if !strings.Contains(output.String(), "ynison_report_received") || !strings.Contains(output.String(), "ws-written") || strings.Contains(output.String(), "server_echo") {
				t.Fatal(output.String())
			}
		case <-time.After(4 * time.Second):
			t.Fatal("no status")
		}
		h.lastState = map[string]any{"is_active": true}
		h.cmdDisconnect(&request{ID: "p2"})
		if h.lastState != nil || h.ynison != nil {
			t.Fatal("replay survived disconnect")
		}
	}
}
