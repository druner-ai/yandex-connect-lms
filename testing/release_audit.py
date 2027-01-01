#!/usr/bin/env python3
# Release-ZIP audit (0.0.25 final regression, directive п.3/п.7.7):
#   1. version in install.xml == expected;
#   2. no fixtures/, no test audio, no manifest (=> helper mode=live);
#   3. no secrets (tokens/keys/redirect host credentials);
#   4. Perl sources byte-identical to the git working tree (commit);
#   5. helper binary == freshly built Bin/yandex-connect;
#   6. SHA-256 of the release zip.
import hashlib
import os
import re
import subprocess
import sys
import zipfile

ROOT = "/home/deploy/dev/yandex-connect-lms"
ZIP = sys.argv[1] if len(sys.argv) > 1 else f"{ROOT}/packaging/YandexConnect-0.0.25.zip"
VERSION = sys.argv[2] if len(sys.argv) > 2 else "0.0.25"

fails = []

def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

zip_sha = sha256(ZIP)
print(f"release zip: {ZIP}\nsha256: {zip_sha}")

z = zipfile.ZipFile(ZIP)
names = z.namelist()

# 1. version
with z.open("install.xml") as f:
    xml = f.read().decode()
m = re.search(r'<version>([^<]+)</version>', xml)
ver = m.group(1) if m else "?"
print(f"version in install.xml: {ver}")
if ver != VERSION:
    fails.append(f"version mismatch: {ver} != {VERSION}")

# 2. fixtures / test audio / manifest must be absent
bad = [n for n in names if "fixtures/" in n or n.endswith(".flac") or n.endswith(".mp3")
       or n.endswith("manifest.json") or "diagnostic" in n]
print(f"fixture/test-audio entries: {len(bad)}")
if bad:
    fails.append(f"fixture entries present: {bad}")

# 3. secrets scan
secret_re = re.compile(r"(oauth|secret|token|password|api[_-]?key)\s*[:=]\s*[\"']?[A-Za-z0-9+/_-]{16,}",
                       re.IGNORECASE)
secret_hits = []
for n in names:
    if not n.endswith((".pm", ".txt", ".xml", ".html", ".json")):
        continue
    txt = z.read(n).decode(errors="replace")
    if "client_secret" in txt or "23cabbbdc6cd418abb4b39c32c41195d" in txt:
        secret_hits.append(n)
    if secret_re.search(txt) and "oauth" in txt.lower():
        # flag files mentioning oauth + a long value (config templates are
        # expected to have PLACEHOLDERS, not values)
        secret_hits.append(n)
print(f"secret-suspect files: {secret_hits}")
if secret_hits:
    fails.append(f"secrets suspected in: {secret_hits}")

# 4. perl sources == git working tree (the commit we ship)
for n in ("Controller.pm", "QueueGuard.pm", "Settings.pm", "Supervisor.pm",
          "Plugin.pm", "ProtocolHandler.pm", "strings.txt", "install.xml"):
    if n not in names:
        fails.append(f"{n} missing from zip")
        continue
    zip_bytes = z.read(n)
    with open(os.path.join(ROOT, n), "rb") as f:
        tree_bytes = f.read()
    print(f"source match {n}: {zip_bytes == tree_bytes}")
    if zip_bytes != tree_bytes:
        fails.append(f"{n} differs from working tree")

# 5. helper binary == freshly built
helper_zip = z.read("Bin/yandex-connect")
with open(os.path.join(ROOT, "helper", "yandex-connect"), "rb") as f:
    helper_tree = f.read()
print(f"helper binary match: {helper_zip == helper_tree}")
if helper_zip != helper_tree:
    fails.append("Bin/yandex-connect differs from built binary")

# 6. uncommitted changes (test-safety: nothing changed after the commit)
st = subprocess.run(["git", "-C", ROOT, "status", "--porcelain"], capture_output=True, text=True)
changed = [l for l in st.stdout.splitlines() if not l.startswith("??")]
untracked = [l for l in st.stdout.splitlines() if l.startswith("??")]
print(f"uncommitted changes: {len(changed)}; untracked: {len(untracked)}")
if changed:
    fails.append(f"uncommitted changes: {changed[:5]}")

print("\n=== AUDIT: " + ("FAIL" if fails else "PASS") + " ===")
for f_ in fails:
    print(" -", f_)
sys.exit(1 if fails else 0)
