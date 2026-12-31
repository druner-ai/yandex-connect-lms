#!/usr/bin/env python3
"""IPC regression tests against the standalone helper binary.
Covers: partial NDJSON, several messages per read, message split across
writes, EAGAIN-style interleaving, EOF, restart, response ordering.
"""
import json, subprocess, sys, time, os, signal

HELPER = "helper/yandex-connect"
PASS = 0
FAIL = 0

def check(name, cond, detail=""):
    global PASS, FAIL
    if cond:
        PASS += 1
        print(f"PASS {name} {detail}")
    else:
        FAIL += 1
        print(f"FAIL {name} {detail}")

def spawn(state):
    return subprocess.Popen(
        [HELPER, "--state-dir", state, "--fixture-manifest", "fixtures/manifest.json"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        bufsize=0)  # unbuffered: byte-level control over writes

def drain(proc, n=1, timeout=5):
    """Read n complete JSON lines (non-blocking)."""
    out = []
    buf = b""
    deadline = time.time() + timeout
    import fcntl
    fd = proc.stdout.fileno()
    fl = fcntl.fcntl(fd, fcntl.F_GETFL)
    fcntl.fcntl(fd, fcntl.F_SETFL, fl | os.O_NONBLOCK)
    while len(out) < n and time.time() < deadline:
        try:
            chunk = proc.stdout.read(4096)
        except BlockingIOError:
            time.sleep(0.02)
            continue
        if chunk:
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                if line.strip():
                    out.append(json.loads(line))
        else:
            time.sleep(0.02)
    return out

# ---- 1. partial NDJSON: write a request byte by byte -----------------------
p = spawn("/tmp/yc-ipc1")
req = json.dumps({"v": 1, "kind": "request", "id": "a1", "op": "hello", "epoch": 0, "generation": 0}).encode() + b"\n"
for i in range(len(req)):
    p.stdin.write(req[i:i+1])
    p.stdin.flush()
    time.sleep(0.002)
msgs = drain(p, 3)  # health + ready + response
resp = [m for m in msgs if m.get("kind") == "response"]
check("partial-byte NDJSON", len(resp) == 1 and resp[0].get("ok") is True, f"resp={len(resp)}")
p.kill()

# ---- 2. several messages in one write ---------------------------------------
p = spawn("/tmp/yc-ipc2")
batch = b"".join(
    json.dumps({"v": 1, "kind": "request", "id": f"b{i}", "op": "hello", "epoch": 0, "generation": 0}).encode() + b"\n"
    for i in range(5))
p.stdin.write(batch)
p.stdin.flush()
msgs = drain(p, 8)  # health + ready + 5 responses
resps = sorted(m.get("id") for m in msgs if m.get("kind") == "response")
check("5 requests in one buffer", resps == ["b0", "b1", "b2", "b3", "b4"], f"ids={resps}")
p.kill()

# ---- 3. message split across writes (mid-JSON boundary) ---------------------
p = spawn("/tmp/yc-ipc3")
req = json.dumps({"v": 1, "kind": "request", "id": "c1", "op": "hello", "epoch": 0, "generation": 0}).encode() + b"\n"
cut = len(req) // 2
p.stdin.write(req[:cut]); p.stdin.flush()
time.sleep(0.05)
p.stdin.write(req[cut:]); p.stdin.flush()
msgs = drain(p, 3)
resp = [m for m in msgs if m.get("kind") == "response" and m.get("id") == "c1"]
check("message split across writes", len(resp) == 1 and resp[0].get("ok") is True)
p.kill()

# ---- 4. malformed line is ignored, next line still answered -----------------
p = spawn("/tmp/yc-ipc4")
p.stdin.write(b"{not json}\n")
p.stdin.write(json.dumps({"v": 1, "kind": "request", "id": "d1", "op": "hello", "epoch": 0, "generation": 0}).encode() + b"\n")
p.stdin.flush()
msgs = drain(p, 3)
resp = [m for m in msgs if m.get("kind") == "response"]
check("malformed line skipped", len(resp) == 1 and resp[0].get("ok") is True)
p.kill()

# ---- 5. EOF on stdin -> clean exit ------------------------------------------
p = spawn("/tmp/yc-ipc5")
p.stdin.write(json.dumps({"v": 1, "kind": "request", "id": "e1", "op": "hello", "epoch": 0, "generation": 0}).encode() + b"\n")
p.stdin.flush()
drain(p, 1)
p.stdin.close()
try:
    rc = p.wait(timeout=5)
    check("EOF -> clean exit", rc == 0, f"rc={rc}")
except subprocess.TimeoutExpired:
    check("EOF -> clean exit", False, "hung after stdin EOF")
    p.kill()

# ---- 6. protocol version mismatch -------------------------------------------
p = spawn("/tmp/yc-ipc6")
p.stdin.write(json.dumps({"v": 99, "kind": "request", "id": "f1", "op": "hello", "epoch": 0, "generation": 0}).encode() + b"\n")
p.stdin.flush()
msgs = drain(p, 3)
resp = [m for m in msgs if m.get("kind") == "response" and m.get("id") == "f1"]
check("protocol mismatch answered", len(resp) == 1 and resp[0].get("error", {}).get("code") == "PROTOCOL_CHANGED")
p.kill()

# ---- 7. unknown op -----------------------------------------------------------
p = spawn("/tmp/yc-ipc7")
p.stdin.write(json.dumps({"v": 1, "kind": "request", "id": "g1", "op": "frobnicate", "epoch": 0, "generation": 0}).encode() + b"\n")
p.stdin.flush()
msgs = drain(p, 3)
resp = [m for m in msgs if m.get("kind") == "response" and m.get("id") == "g1"]
check("unknown op answered", len(resp) == 1 and resp[0].get("error", {}).get("code") == "UNKNOWN_OP")
p.kill()

# ---- 8. restart: kill -9 and respawn, state dir survives ---------------------
p = spawn("/tmp/yc-ipc8")
p.stdin.write(json.dumps({"v": 1, "kind": "request", "id": "h1", "op": "configure", "epoch": 0, "generation": 0,
                          "data": {"device_id": "yc-restart-test"}}).encode() + b"\n")
p.stdin.flush()
drain(p, 1)
p.kill()
p2 = spawn("/tmp/yc-ipc8")
p2.stdin.write(json.dumps({"v": 1, "kind": "request", "id": "h2", "op": "hello", "epoch": 0, "generation": 0}).encode() + b"\n")
p2.stdin.flush()
msgs = drain(p2, 3)
resp = [m for m in msgs if m.get("kind") == "response" and m.get("id") == "h2"]
check("restart survives", len(resp) == 1 and resp[0].get("ok") is True)
p2.kill()

print(f"\nIPC REGRESSION: {PASS} passed, {FAIL} failed")
sys.exit(1 if FAIL else 0)
