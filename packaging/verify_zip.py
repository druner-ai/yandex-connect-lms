#!/usr/bin/env python3
"""Structural checks on the plugin ZIP: required files + exec bit."""
import sys
import zipfile

z = zipfile.ZipFile(sys.argv[1])
names = z.namelist()
required = ["install.xml", "Plugin.pm", "strings.txt", "Bin/yandex-connect",
            "HTML/EN/plugins/YandexConnect/settings/basic.html"]
missing = [n for n in required if n not in names]
assert not missing, "missing in zip: %s" % missing
info = z.getinfo("Bin/yandex-connect")
mode = (info.external_attr >> 16) & 0o777
assert mode & 0o111, "helper lacks exec bit"
print("zip structure OK:", len(names), "entries; helper mode", oct(mode))
