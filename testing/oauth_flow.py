#!/usr/bin/env python3
"""Standalone Yandex OAuth device-flow driver for the YandexConnect helper.

Usage: oauth_flow.py <helper-binary> <state-dir>
Drives the helper over stdin/stdout NDJSON: auth.begin -> print user_code,
then polls auth.poll until authorized, then ynison.connect; all helper
events go to <state-dir>/flow.log. Exits 0 on authorized+connected attempt.
"""
import json, subprocess, sys, time, os, signal

BIN, STATE = sys.argv[1], sys.argv[2]
LOG = os.path.join(STATE, "flow.log")

proc = subprocess.Popen([BIN, "--state-dir", STATE],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT, text=True, bufsize=1)

def log(s):
    print(s, flush=True)
    with open(LOG, "a") as f:
        f.write(s + "\n")

seq = [0]
def rpc(op, data=None, rid=None):
    seq[0] += 1
    rid = rid or f"f{seq[0]}"
    proc.stdin.write(json.dumps({"v": 1, "kind": "request", "id": rid,
                                 "op": op, "data": data or {}}) + "\n")
    proc.stdin.flush()
    return rid

def readline(timeout):
    """Read one NDJSON line with timeout; returns None on timeout."""
    import select
    r, _, _ = select.select([proc.stdout], [], [], timeout)
    if not r:
        return None
    line = proc.stdout.readline()
    if not line:
        return ""  # EOF
    return line.strip()

# wait for ready
deadline = time.time() + 15
while time.time() < deadline:
    l = readline(5)
    if l is None:
        continue
    if l == "":
        log("helper exited early"); sys.exit(1)
    log("H: " + l)
    if '"op":"ready"' in l:
        break

rpc("auth.begin")
user_code, interval, pending = None, 5, None
deadline = time.time() + 30
while time.time() < deadline:
    l = readline(5)
    if l is None:
        continue
    log("H: " + l)
    try:
        m = json.loads(l)
    except Exception:
        continue
    if m.get("kind") != "response":
        continue
    d = m.get("data") or {}
    err = m.get("error") or {}
    if m.get("ok"):
        user_code = d.get("user_code")
        interval = int(d.get("interval") or 5)
        pending = True
        break
    else:
        log(f"AUTH_BEGIN_ERROR {err.get('code')} {err.get('detail')}")
        sys.exit(2)

print(f"USER_CODE:{user_code}", flush=True)
log(f"USER_CODE:{user_code}")
log(f"verification_url: https://ya.ru/device")

# poll until authorized or terminal error (max ~12 minutes)
deadline = time.time() + 12 * 60
while time.time() < deadline:
    time.sleep(interval)
    rpc("auth.poll")
    got = None
    t0 = time.time()
    while time.time() - t0 < 30:
        l = readline(10)
        if l is None:
            continue
        log("H: " + l)
        try:
            m = json.loads(l)
        except Exception:
            continue
        if m.get("kind") != "response":
            continue
        if m.get("ok"):
            log("AUTHORIZED")
            got = "authorized"
            break
        err = m.get("error") or {}
        detail = err.get("detail", "")
        if "authorization_pending" in detail:
            got = "pending"; break
        if "slow_down" in detail:
            interval = min(interval + 5, 30); got = "pending"; break
        if "expired_token" in detail or "access_denied" in detail:
            log(f"FLOW_DEAD: {detail}")
            sys.exit(3)
        got = "other"; break
    if got == "authorized":
        # connect ynison and keep the process alive so state events flow in
        rpc("ynison.connect")
        while True:
            l = readline(60)
            if l is None:
                continue
            log("H: " + l)
    if got in ("other", None):
        log(f"POLL_UNKNOWN: {got}")
        sys.exit(4)

log("TIMEOUT_WAITING_FOR_USER")
sys.exit(5)
