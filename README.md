# Yandex Music Connect for LMS

Native Yandex Music support for [Lyrion Music Server](https://lyrion.org/) (Logitech Media Server) via the Ynison protocol:
your Squeezebox players show up as **Yandex Music Connect devices** in the official Yandex Music app.
Play, pause, seek and volume are controlled from the app; audio streams as lossless FLAC (on-the-fly decryption).

Works on Daphile (x86_64) and any LMS 9.0+ running on x86_64 Linux.

## Install (Daphile / LMS)

1. Open **Settings → Manage Plugins** (Daphile: *Settings → Plugins*).
2. At the bottom, under **Additional Repositories**, add:

   ```
   https://raw.githubusercontent.com/druner-ai/yandex-connect-lms/master/repo/repo.xml
   ```

3. Click **Apply**. Find **Yandex Music Connect (Ynison)** in the plugin list, enable it, **Apply**, then **Restart** LMS.
4. Go to **Settings → Advanced → Yandex Music Connect** and open the OAuth link. Sign in with your Yandex account and enter the code the page gives you.
5. Open the Yandex Music app on your phone → select your player as the playback device.

## Requirements

- LMS 9.0+ on **x86_64 Linux** (Daphile/PC, PiCorePlayer x86_64, plain Linux LMS). ARM (Raspberry Pi), Windows and macOS are **not** supported yet (the Go helper is built for linux/amd64 only).
- Active **Yandex Plus** subscription.

## Disclaimer

Ynison is an undocumented internal protocol of Yandex Music. This plugin is an unofficial integration:
Yandex may change or block it at any time, and using it may violate Yandex's terms of service. Use at your own risk.

## Repository layout

- `Controller.pm`, `ProtocolHandler.pm`, `Plugin.pm`, ... — the Perl plugin
- `helper/` — the Go helper binary (Ynison WebSocket client, OAuth, FLAC decryption, local HTTP proxy)
- `testing/ownership_test.py` — integration test suite (needs a Docker stand: `yc-lms` + `yc-sqz-rt`)
- `repo/repo.xml` — the LMS extension catalog served from this repo

## Building

```sh
make helper          # builds helper/helper (linux/amd64)
make package VERSION=x.y.z   # packages YandexConnect-x.y.z.zip + diagnostic zip
```
