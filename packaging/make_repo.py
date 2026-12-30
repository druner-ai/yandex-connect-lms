#!/usr/bin/env python3
"""Emit repo.xml for the plugin repository. Usage: make_repo.py <zip> <version> <base_url>"""
import hashlib
import sys

zip_path, version, base_url = sys.argv[1], sys.argv[2], sys.argv[3]
sha = hashlib.sha1(open(zip_path, "rb").read()).hexdigest()

xml = f"""<?xml version='1.0' standalone='yes'?>
<extensions>
\t<plugins>
\t\t<plugin name="YandexConnect" creator="Andrei Tochenyi" email="druner@gmail.com"
\t\t\tminTarget="8.0" maxTarget="*" version="{version}"
\t\t\tsha="{sha}" url="{base_url}/YandexConnect-{version}.zip"
\t\t\ttitle="Yandex Connect" desc="Yandex Music Connect for LMS (Ynison, experimental)"/>
\t</plugins>
</extensions>
"""
open("packaging/repo.xml", "w").write(xml)
print("packaging/repo.xml written with sha1", sha)
