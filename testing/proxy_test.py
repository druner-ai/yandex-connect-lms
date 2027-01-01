#!/usr/bin/env python3
"""P0-C audio proxy tests: standalone fixture helper, HTTP behaviour."""
import json, subprocess, sys, hashlib, time
from urllib import request as urlreq

HELPER = "helper/yandex-connect"
MANIFEST = "fixtures/manifest.json"
from pathlib import Path
manifest = Path(MANIFEST)
SRC = manifest.parent / next(t["path"] for t in json.loads(manifest.read_text())["queue"] if t["id"] == "q1")

proc = subprocess.Popen(
    [HELPER, "--state-dir", "/tmp/yc-proxy-test", "--fixture-manifest", MANIFEST],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    text=True, bufsize=1)

def rpc(op, data=None, rpc_id="r1"):
    global port
    payload = {"v": 1, "kind": "request", "id": rpc_id, "op": op, "epoch": 0, "generation": 0}
    if data:
        payload["data"] = data
    proc.stdin.write(json.dumps(payload) + "\n")
    proc.stdin.flush()
    while True:
        line = proc.stdout.readline().strip()
        if not line:
            break
        msg = json.loads(line)
        if msg.get("kind") == "event" and msg.get("op") == "health":
            port = msg["data"]["port"]
        if msg.get("kind") == "response" and msg.get("id") == rpc_id:
            return msg

port = None
r1 = rpc("hello")
r2 = rpc("prepare", {"item": "q1"}, "r2")
handle = r2["data"]["handle"]
size = r2["data"]["size"]
url = f"http://127.0.0.1:{port}/v1/audio/{handle}.flac"

def get(url, headers=None):
    req = urlreq.Request(url, headers=headers or {})
    try:
        with urlreq.urlopen(req, timeout=10) as r:
            return r.status, dict(r.headers), r.read()
    except urlreq.HTTPError as e:
        return e.code, dict(e.headers), e.read()

def sha(b):
    return hashlib.sha256(b).hexdigest()

print(f"prepared size={size}")

# 1. full GET
st, h, body = get(url)
print(f"GET full: {st} bytes={len(body)} ct={h.get('Content-Type')} cl={h.get('Content-Length')} ar={h.get('Accept-Ranges')}")
src = open(SRC, "rb").read()
print(f"SHA-256 source : {sha(src)}")
print(f"SHA-256 proxy  : {sha(body)}")
print(f"SHA-256 match  : {'PASS' if sha(src) == sha(body) and len(src) == len(body) else 'FAIL'}")

# 2. HEAD via raw http.client
import http.client
conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
conn.request("HEAD", f"/v1/audio/{handle}.flac")
resp = conn.getresponse()
hdrs = {k: v for k, v in resp.getheaders()}
print(f"HEAD: {resp.status} ct={hdrs.get('Content-Type')} cl={hdrs.get('Content-Length')} ar={hdrs.get('Accept-Ranges')} " +
      f"{'PASS' if resp.status == 200 and hdrs.get('Content-Length') == str(size) else 'FAIL'}")
conn.close()

# 3. Range 1000-1999 -> 206
st, h, body = get(url, {"Range": "bytes=1000-1999"})
ok = st == 206 and len(body) == 1000 and body == src[1000:2000]
print(f"Range 1000-1999: {st} bytes={len(body)} cr={h.get('Content-Range')} identity={'PASS' if ok else 'FAIL'}")

# 4. Range 5000- -> 206, rest of file
st, h, body = get(url, {"Range": "bytes=5000-"})
ok = st == 206 and len(body) == size - 5000 and body == src[5000:]
print(f"Range 5000-: {st} bytes={len(body)} identity={'PASS' if ok else 'FAIL'}")

# 5. Range beyond size -> 416
st, h, body = get(url, {"Range": f"bytes={size+100}-"})
print(f"Range {size+100}-: {st} {'PASS' if st == 416 else 'FAIL'} (cr={h.get('Content-Range')})")

# 6. invalid range -> 416
st, h, body = get(url, {"Range": "bytes=5-2"})
print(f"Range 5-2: {st} {'PASS' if st == 416 else 'FAIL'}")

# 7. bad handle -> 404
st, h, body = get(f"http://127.0.0.1:{port}/v1/audio/NO-SUCH.flac")
print(f"bad handle: {st} {'PASS' if st == 404 else 'FAIL'}")

# 8. reopen same handle
st, h, body = get(url)
print(f"reopen: {st} sha-match={'PASS' if sha(body) == sha(src) else 'FAIL'}")

# 9. release then GET -> 404
rpc("release", {"handle": handle}, "r3")
time.sleep(0.3)
st, h, body = get(url)
print(f"after release: {st} {'PASS' if st == 404 else 'FAIL'}")

rpc("shutdown", None, "r9")
proc.wait(timeout=5)
print("DONE")
