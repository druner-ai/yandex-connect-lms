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

## FAQ

**Where does the music play?**
The plugin does not create its own audio output — it controls one of your existing LMS players. In
*Settings → Advanced → Yandex Music Connect* you bind the player (its MAC address). Sound goes to
that player's output (DAC/squeezelite output already configured in Daphile). Volume, pause and seek
from the Yandex Music app apply to that player.

**How do I connect my Yandex account?**
*Settings → Advanced → Yandex Music Connect* → **Start sign-in** (OAuth). A code and link appear.
Open `ya.ru/device` on your phone, sign in to Yandex and enter the code. The plugin fetches the token
automatically. The token is stored locally in the plugin's state directory only.

**The device is not visible in the Yandex Music app**
Wait ~30 s after sign-in, open the device list in the app's player screen. The device name is the one
set in the plugin settings (default "Daphile Hi-Fi"). Make sure the plugin is enabled and LMS was
restarted after enabling it.

**What audio quality?**
Lossless FLAC, decoded on the fly — if your account gets FLAC (depends on subscription/region;
otherwise up to MP3 320 kbps).

**Does it work on Raspberry Pi / Windows / macOS?**
No — currently Linux x86_64 only (LMS 9.0+).

**I already have another Yandex plugin (e.g. YandexMusicLMS)**
They can coexist, but it is better to disable the other one so the app doesn't show two competing
devices for the same player.

**The handoff to Daphile keeps reverting to my phone**
Usually the app switched back by itself — pick the Daphile device again. If it repeats right away,
update the plugin: 0.0.26+ holds a paused handoff for 60 s+.

**After Yandex, something else keeps playing (Qobuz etc.)**
Another source is active on the same player. Switching the device inside the Yandex app performs a
normal source switch — the other plugin's queue is paused, not deleted.

**Is this official?**
No. Ynison is an undocumented Yandex protocol. The plugin may break on Yandex updates and its use
may violate Yandex ToS — at your own risk.

**How do updates arrive?**
Like any LMS plugin: the repository catalog (`repo.xml`) advertises new versions; LMS will offer an
update in the plugin manager.

**Does it need internet access?**
Yes — outbound HTTPS to `api.music.yandex.net` and `ynison.music.yandex.ru`.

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
