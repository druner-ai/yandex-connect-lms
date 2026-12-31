# P0C_AUDIO_TEST_REPORT

Стенд: Docker (VPS A), LMS 9.0.3 (официальный tarball) + squeezelite
`-o null -d all=info`, плеер в `--network container:yc-lms` (общий
loopback, как на Daphile). Фикстуры — собственные сигналы: 440+554 Гц,
−18 dBFS, fade 0.3с in / 0.8с out, 20 с. Realtime-отдача включена
(`fixture_realtime=1`, только diagnostic-сборка).

## 1. Прокси-тесты (testing/proxy_test.py, все PASS)

| проверка | результат |
|---|---|
| GET полный | 200, 250 043 Б, `Content-Type: audio/flac`, `Content-Length`, `Accept-Ranges: bytes` |
| SHA-256 тела == SHA-256 файла | **PASS** (6e7d84c5…) |
| HEAD | 200, ct/cl/ar корректны |
| Range 0-0 | 206, `Content-Range: bytes 0-0/250043` |
| Range 1000-1999 | 206, 1000 Б, **побайтовая идентичность** срезом файла |
| Range 5000- | 206, 245 043 Б, идентичность |
| Range за размером | **416** + `Content-Range: bytes */250043` |
| Range 5-2 | **416** |
| неизвестный handle | 404 |
| повторное открытие handle | 200, SHA совпал |
| GET после release | 404 (освобождение ресурсов) |

## 2. Playback: q1 FLAC 16/44.1 (custom_protocol, yc://)

| пункт | результат |
|---|---|
| добавление в очередь | tracks: 1 |
| открытие потока | STREAM_OPENED (GET подтверждён), 250 043 Б |
| декодирование | squeezelite: `codec_open 'f'`, `track start sample rate: 44100`, decode complete |
| формат LMS | FLAC native (formatOverride `flc`), ретрансляция `/stream.mp3` |
| фактическое воспроизведение | mode play, time растёт (1.36 → 5.7 → …) |
| pause | mode pause, позиция заморожена (5.74 → 5.74 за 3 с) |
| resume | mode play, продолжение |
| seek | частично: LMS переоткрывает с `Range: bytes=0-` (см. P0C_PROTOCOL_HANDLER_ANALYSIS §7) — UNKNOWN/ограничение |
| stop (ручной) | плеер останавливается, Controller: «stopped by user» → IDLE (не FAILED) |
| естественное завершение (EOF) | PLAYING → ENDED (позиция ≥ duration−1.5с) |
| освобождение handle | release → 404 |

События Controller для q1 (факт из лога):
`PREPARING → PREPARED → RESOLVED → DISPATCHED → STREAM_OPENED → STREAMING
→ PLAYING (started) → PAUSED → PLAYING → ENDED`

## 3. q2 FLAC 24/96 (custom_protocol)

| пункт | результат |
|---|---|
| кодек / частота / разрядность | flac / 96000 / 24 (исходник: FLAC 24/96) |
| Content-Type | audio/flac |
| формат LMS | flc native |
| формат у Squeezelite | codec 'f', **track start sample rate: 96000** |
| воспроизведение | play, PLAYING → ENDED |
| транскодер | не запускался (native flc) |

## 4. q3 MP3 320 (custom_protocol)

| пункт | результат |
|---|---|
| кодек / частота | mp3 / 44100, ~320 кбит/с |
| Content-Type | audio/mpeg |
| формат LMS | mp3 native |
| формат у Squeezelite | codec 'm', track start 44100 |
| воспроизведение | play, PLAYING → ENDED |

## 5. direct_http (диагностический маршрут)

q1/q2/q3 через прямой helper URL: все три — play с правильными
кодеками (f/44100, f/96000, m/44100). Маршрут работает как
диагностический; custom_protocol остаётся основным.

## 6. Смена форматов (custom_protocol)

| переход | кодек/частота у плеера | залипание formatOverride/MIME |
|---|---|---|
| q1 → q2 | f/44100 → f/**96000** | нет |
| q2 → q1 | f/96000 → f/44100 | нет |
| q1 → q3 | f → **m**/44100 | нет |
| q3 → q1 | m → f/44100 | нет |
| q1 → q1 | f/44100 → f/44100 | нет |

## 7. Ненаблюдаемые параметры — UNKNOWN

- Точное число байт, полученное squeezelite по ретрансляции LMS
  (равно 250 043 по helper-стороне; на плеере — end of stream 250043,
  см. его лог — фактически подтверждено).
- Запуск транскодера: не запускался (native) — наблюдаемо по
  отсутствию транскодер-процесса; отмечено как «не запускался».
- Bit-perfect подтверждение на реальной Daphile 25.05 RT — требует
  прогона на целевой платформе (отдельно согласуется).

## 8. Вывод
Аудиотракт P0-C на изолированном стенде пройден: оба маршрута,
все три формата, pause/resume/EOF/смена форматов, прокси-контракт
(HEAD/Range/206/416/SHA-256). Ограничение: seek по времени
переоткрывает трек с начала (зафиксировано, не маскируется).
