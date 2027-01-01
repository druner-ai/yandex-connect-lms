// yandex-connect helper: NDJSON IPC with the LMS plugin.
// Only the helper talks to the provider and holds credentials.
// stdout is reserved for IPC; stderr carries diagnostics only.
package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"runtime"
)

const (
	ProtoVersion = 1
	HelperName   = "yandex-connect"
)

var Version = "0.0.1" // set at build time via -ldflags "-X main.Version=..."

func main() {
	selfTest := flag.Bool("self-test", false, "run environment self-test and exit")
	selfTestState := flag.String("self-test-state", "", "state directory for self-test persistence check")
	showVersion := flag.Bool("version", false, "print version and exit")
	stateDir := flag.String("state-dir", "", "persistent state directory")
	fixtureManifest := flag.String("fixture-manifest", "", "path to fixture tracks manifest (test mode)")
	fixtureThrottle := flag.Bool("fixture-throttle", false, "deliver fixture streams in realtime (diagnostic playback tests)")
	deviceName := flag.String("device-name", "", "device title shown in the Yandex Music app")
	deviceID := flag.String("device-id", "", "Ynison device id override (12 hex); derived from the token if empty")
	flag.Parse()

	if *showVersion {
		fmt.Printf("%s %s %s/%s\n", HelperName, Version, runtime.GOOS, runtime.GOARCH)
		return
	}

	if *selfTest {
		os.Exit(runSelfTest(*selfTestState))
	}

	if *stateDir == "" {
		fmt.Fprintln(os.Stderr, "fatal: --state-dir is required")
		os.Exit(2)
	}

	h := newHelper(*stateDir, *fixtureManifest, *fixtureThrottle)
	h.deviceName = *deviceName
	h.deviceID = *deviceID
	// IPC writer must be live before any event is emitted.
	h.out = bufio.NewWriterSize(os.Stdout, 1<<16)
	// Advertise the ACTIVE audio origin's loopback port: the plugin builds
	// stream URLs from this. Fixture mode serves fixtures; live mode serves
	// the yc:// proxy. Without this event in live mode the plugin falls back
	// to port 0 and every resolved stream URL is undialable.
	switch {
	case h.fixture != nil:
		h.sendEvent("health", map[string]any{
			"port":    h.fixture.port,
			"address": "127.0.0.1",
		})
	case h.live != nil:
		h.sendEvent("health", map[string]any{
			"port":    h.live.port,
			"address": "127.0.0.1",
		})
	}
	h.run()
}

// ---- self-test (P0-A) ------------------------------------------------------

func runSelfTest(stateDir string) int {
	ok := true
	report := func(name string, pass bool, detail string) {
		status := "PASS"
		if !pass {
			status = "FAIL"
			ok = false
		}
		fmt.Printf("SELF-TEST %s %s: %s\n", status, name, detail)
	}

	report("abi", runtime.GOARCH == "amd64" || runtime.GOARCH == "arm64",
		fmt.Sprintf("GOOS=%s GOARCH=%s static=%v", runtime.GOOS, runtime.GOARCH, isStatic()))

	caOK, caDetail := checkTLSRoots()
	report("tls-ca", caOK, caDetail)

	if stateDir != "" {
		if err := os.MkdirAll(stateDir, 0700); err != nil {
			report("state-write", false, "cannot create state dir: "+err.Error())
			stateDir = ""
		}
	}
	if stateDir != "" {
		p := stateDir + "/selftest.probe"
		v := fmt.Sprintf("probe-%d", os.Getpid())
		if err := os.WriteFile(p, []byte(v), 0600); err != nil {
			report("state-write", false, err.Error())
		} else {
			b, err := os.ReadFile(p)
			if err != nil || string(b) != v {
				report("state-read", false, fmt.Sprintf("read-back mismatch: %v", err))
			} else {
				report("state-readwrite", true, "value written and read back after restart")
			}
		}
	}

	if ok {
		fmt.Println("SELF-TEST OVERALL: PASS")
		return 0
	}
	fmt.Println("SELF-TEST OVERALL: FAIL")
	return 1
}

// ---- IPC --------------------------------------------------------------------

type request struct {
	V    int             `json:"v"`
	Kind string          `json:"kind"`
	ID   string          `json:"id"`
	Op   string          `json:"op"`
	Epoch int            `json:"epoch"`
	Gen  int             `json:"generation"`
	Data json.RawMessage `json:"data,omitempty"`
}

type response struct {
	V    int             `json:"v"`
	Kind string          `json:"kind"`
	ID   string          `json:"id"`
	OK   bool            `json:"ok"`
	Epoch int            `json:"epoch"`
	Gen  int             `json:"generation"`
	Data json.RawMessage `json:"data,omitempty"`
	Err  *ipcError       `json:"error,omitempty"`
}

type ipcError struct {
	Code      string `json:"code"`
	Retryable bool   `json:"retryable"`
	Detail    string `json:"detail,omitempty"`
}

type event struct {
	V    int             `json:"v"`
	Kind string          `json:"kind"`
	Op   string          `json:"op"`
	Seq  uint64          `json:"seq"`
	Epoch int            `json:"epoch"`
	Data json.RawMessage `json:"data,omitempty"`
}

func (h *helper) run() {
	in := bufio.NewReaderSize(os.Stdin, 1<<20)
	out := bufio.NewWriterSize(os.Stdout, 1<<16)
	h.out = out

	h.sendEvent("ready", map[string]any{
		"version": Version, "protocol": ProtoVersion, "mode": h.mode(),
	})

	for {
		line, err := in.ReadBytes('\n')
		if len(line) == 0 && err != nil {
			// EOF on the control pipe: exit cleanly (LMS closed stdin).
			h.shutdown()
			return
		}
		var req request
		if json.Unmarshal(line, &req) != nil || req.Kind != "request" || req.ID == "" {
			fmt.Fprintln(os.Stderr, "ipc: malformed request line ignored")
			continue
		}
		if req.V != ProtoVersion {
			h.sendResponse(&req, false, nil, &ipcError{Code: "PROTOCOL_CHANGED", Detail: fmt.Sprintf("protocol v%d required", ProtoVersion)})
			continue
		}
		h.dispatch(&req)
	}
}

func (h *helper) sendResponse(req *request, ok bool, data any, err *ipcError) {
	resp := response{V: ProtoVersion, Kind: "response", ID: req.ID, OK: ok, Epoch: req.Epoch, Gen: req.Gen}
	if data != nil {
		b, _ := json.Marshal(data)
		resp.Data = b
	}
	if err != nil {
		resp.Err = err
	}
	b, _ := json.Marshal(resp)
	h.mu.Lock()
	defer h.mu.Unlock()
	h.out.Write(b)
	h.out.WriteByte('\n')
	h.out.Flush()
}
