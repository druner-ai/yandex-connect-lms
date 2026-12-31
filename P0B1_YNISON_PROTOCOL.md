# P0B1_YNISON_PROTOCOL — протокол Ynison и OAuth (верифицировано)

Все факты сверены с открытым кодом `MarshalX/yandex-music-api` (main,
декабрь 2026) и прогоном самой библиотеки (v2.x из PyPI) на изолированном
стенде. Ничего не выведено «из предположений»; wire-формат снят с
реального `to_dict()` эталонной библиотеки.

## 1. OAuth Яндекс ID (device flow)

| шаг | запрос | ответ |
|---|---|---|
| код устройства | `POST https://oauth.yandex.ru/device/code` form: `client_id`, `device_id`, `device_name` | `{device_code, user_code, verification_url=https://ya.ru/device, interval, expires_in}` |
| опрос токена | `POST https://oauth.yandex.ru/token` form: `grant_type=device_code`, `code=<device_code>`, `client_id`, `client_secret` | `{access_token, refresh_token, token_type, expires_in}` либо `error` |

- Креды — публичные, официального Android-приложения Яндекс.Музыки
  (публикуются в открытой библиотеке, секретами не являются):
  - `client_id` = `23cabbbdc6cd418abb4b39c32c41195d`
  - `client_secret` = `53bc75238f0c4d08a118e51fe9203300`
- Ошибки опроса: `authorization_pending` (продолжать по `interval`),
  `slow_down` (увеличить интервал), `access_denied`, `expired_token`.
- **Практика подтверждена на стенде:** `/device/code` вернул `user_code`
  и `verification_url=https://ya.ru/device`; без `client_secret` поллинг
  отвечает `invalid_client` (обязателен секрет).
- Источник: `yandex_music/_client/device_auth.py` (строки 20–22,
  `request_device_code`, `poll_device_token`), docs `ym.marshal.dev/token/`.

## 2. Redirector (GetRedirectToYnison)

1. WebSocket к
   `wss://ynison.music.yandex.ru/redirector.YnisonRedirectService/GetRedirectToYnison`
2. Заголовки WS-рукопожатия:
   - `Origin: https://music.yandex.ru` (обязателен)
   - `Authorization: OAuth <access_token>`
3. Subprotocols: `['Bearer', 'v2', <urlencoded JSON>]`, где JSON:
   ```json
   {"Ynison-Device-Id":"<12 hex>","Ynison-Device-Info":"{\"app_name\":\"<title>\",\"type\":\"1\"}"}
   ```
   (`type` — DeviceType: 1=WEB; вложенный `Ynison-Device-Info` — строковый
   JSON внутри JSON, иначе сервер не принимает.)
4. Запрос НЕ отправляется: сервер сам шлёт один кадр JSON:
   `{host, redirectTicket, sessionId, keepAliveParams{keepAliveTimeSeconds, keepAliveTimeoutSeconds}}`
5. После этого соединение закрывается.

## 3. State-сервис (PutYnisonState)

1. WebSocket к `wss://{host}/ynison_state.YnisonStateService/PutYnisonState`
2. Те же заголовки; subprotocols те же + два поля:
   `Ynison-Redirect-Ticket` и `Ynison-Session-Id` (из redirect-ответа).
3. Формат кадров: **JSON** (camelCase-ключи, enum-значения — СТРОКАМИ,
   нулевые поля опускаются) — кадры v1, subprotocol «v2» относится к
   транспорту, не к кадрам.
4. Первый кадр от клиента — регистрация устройства (точный wire,
   снят с `messages.build_full_state_request(...).to_dict()` эталона):
   ```json
   {"updateFullState":{"playerState":{"status":{"paused":true,"playbackSpeed":1,
     "version":{"deviceId":"..."}},
     "playerQueue":{"entityType":"VARIOUS","currentPlayableIndex":-1,
       "options":{"repeatMode":"NONE"},"version":{"deviceId":"..."},
       "fromOptional":""}},
     "device":{"info":{"deviceId":"...","title":"...","type":"WEB",
       "appName":"yandex-connect"},"capabilities":{"canBeRemoteController":true},
       "volumeInfo":{}}},"rid":"<uuid>"}
   ```
   Для роли плеера дополнительно: `capabilities.canBePlayer=true`,
   `info.appVersion`, `playerState.status` с реальной позицией.
5. Кадры от сервера — `PutYnisonStateResponse` (camelCase):
   `playerState{playerQueue{playableList[{playableId,title,albumIdOptional,
   playableType,from,coverUrlOptional}],currentPlayableIndex,entityType,
   options,version},status{progressMs,durationMs,paused,playbackSpeed,
   version}},devices[...],activeDeviceIdOptional,timestampMs,rid`
6. Команды (одна из `update*`-веток + `rid`):
   - `updatePlayingStatus{playingStatus{progressMs,durationMs,paused,
     playbackSpeed,version{deviceId,version,timestampMs}}}`
   - `updatePlayerState{playerState{playerQueue{...currentPlayableIndex±1},
     status{...}}}`
   - `updateVolumeInfo{deviceId,volumeInfo{volume,version}}`
7. Поведение:
   - `device_id` — 12 hex; детерминированный от токена (`sha256(seed)[:12]`),
     два подключения с одним id: первое вытесняется (`DeviceDisplaced`);
   - позиция на сервере фиксируется в момент события, текущую считать
     `progress_ms + elapsed`;
   - keepalive ping по `keepAliveTimeSeconds` из redirect-ответа;
   - ошибки сервера в кадре: `{error:{message,grpcCode,httpCode,...}}`.
8. Источники: `yandex_music/ynison/_base.py` (216–217, 540–575, 681–693),
   `_protocol/v1.py` (service), `client.py` (355–378), `models/
   ynison_state.py`, `messages.py`.

## 4. Получение файла трека (get-file-info)

```
GET https://api.music.yandex.net/get-file-info
    ?ts=<unix>&trackId=<id>&quality=lossless&codecs=flac,mp3&transports=raw&sign=<sign>
заголовки: X-Yandex-Music-Client: YandexMusicDesktopAppWindows/5.95.0
            Authorization: OAuth <token>
sign = base64(hmac-sha256(key, "{ts}{trackId}lossless" + "flacmp3" + "raw"))[:-1]
key  = "kzqU4XhfCaY6B6JTHODeq5"  (десктопный ключ подписи)
```

- Ответ: `{downloadInfo:[{trackId,quality,codec,bitrate,transport,url,key,
  gain,...}]}` — сервер сам выбирает лучший доступный кодек.
- `quality`: `lossless` / `hq` / `nq`; для lossless нужна подписка Плюс.
- `transport`:
  - `raw` — прямой HTTP-поток с CDN (заголовок `Authorization` нужен);
  - `encraw` — те же байты, но **AES-128-CTR**, ключ — hex-строка в поле
    `key`, счётчик с нуля, смещение — по байтам (можно читать с любого
    места: счётчик = байтовый номер блока). Расшифровка на лету —
    `crypto/aes` + `cipher.NewCTR`, чистый stdlib Go, без CGO.
- **Это та самая причина, по которой YandexMusicLMS 0.86 не отдаёт FLAC**
  (там не было Crypt::Rijndael) — наш хелпер закрывает этот пробел.
- Размер файла: `HEAD` по CDN-URL (`Content-Length`, `Authorization`).
- Источники: `yandex_music/_client/tracks.py` (102–150),
  `yandex_music/utils/sign_request.py`, `yandex_music/utils/decrypt.py`
  (AES-128-CTR), docs `ym.marshal.dev/tracks/`.

## 5. Семантика качеств

- `lossless` — FLAC (по подписке); `hq` — MP3 320; `nq` — ниже.
- Плагин запрашивает `quality=lossless`, `codecs=flac,mp3`: сервер отдаёт
  FLAC, если доступен, иначе лучший MP3. `transport=raw` предпочитается;
  `encraw` обрабатывается расшифровкой.
- Реклама: для бесплатных аккаунтов между треками может потребоваться
  рекламный ролик (`ads_after_track`) — целевой сценарий: подписка Плюс,
  реклама не обрабатывается (документировано как ограничение).

## 6. Реализации для сверки

- `MarshalX/yandex-music-api` (Python) — эталон; каталоги
  `yandex_music/ynison/` и `yandex_music/_client/`.
- Протокол в `yandex_music/ynison/models/ynison_state.py` — полная
  схема `PutYnisonStateRequest/Response` (поле:номер для будущего
  protobuf-v2, если понадобится).
- Прочие: C# `K1llMan/Yandex.Music.Api`, PHP `LuckyWins/yandex-music-api`,
  JS `kontsevoye/ym-api` (перечислены в README библиотеки).

## 7. Что осталось UNKNOWN (честно)

- Живая сессия с настоящим токеном владельца: рукопожатие проверено на
  wire-уровне по эталону, но не прогонялось против реального сервера
  (требует OAuth-входа владельца). План: владелец вводит код на
  странице настроек плагина → helper получает токен → live-проверка.
- Точные тайминги reconnect-политики сервера при реальной работе
  (реализован экспоненциальный backoff до 30с + советы сервера не
  используются в P0-B1).
- protobuf-v2-протокол (`_protocol/v2.py`) не нужен: v1 JSON достаточен
  и используется эталонной библиотекой по умолчанию.
