#!/usr/bin/env python3
"""Assemble the plugin ZIP. Usage: make_zip.py <stage_dir> <out_zip>"""
import hashlib
import os
import sys
import zipfile

stage, out = sys.argv[1], sys.argv[2]
if os.path.exists(out):
    os.remove(out)

z = zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED)
for base, _dirs, files in os.walk(stage):
    for f in files:
        p = os.path.join(base, f)
        arc = os.path.relpath(p, stage)
        info = zipfile.ZipInfo.from_file(p, arc)
        if arc.startswith("Bin/"):
            info.external_attr = 0o755 << 16  # preserve exec bit
        z.writestr(info, open(p, "rb").read())
z.close()

b = open(out, "rb").read()
print("packaged", out)
print("sha1:   " + hashlib.sha1(b).hexdigest())
print("sha256: " + hashlib.sha256(b).hexdigest())
print("size:   " + str(len(b)))
