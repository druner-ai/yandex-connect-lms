# P0C_PROTOCOL_HANDLER_ANALYSIS

## 1. Причина потери `yc://` URL — итог

### 1.1 Точная точка потери (LMS 9.0.3, файл:строка)
`Slim/Control/Commands.pm:1386` (`playlistXitemCommand`):
```perl
my $handler = Slim::Player::ProtocolHandlers->handlerForURL($path) unless $list;
if ( $handler && $handler->can('explodePlaylist') ) {
    $handler->explodePlaylist($client, $path, sub { ... $request->setStatusDone(); });
    return;
}
```
Наша прежняя реализация `sub explodePlaylist { return undef; }` не вызывала
callback → команда play молча терялась, `getNextTrack` не вызывался.

### 1.2 Полная цепочка (фактический путь исполнения)
1. `playlist play yc://play/<opaque>` → `Slim/Control/Request.pm` → `Commands.pm` `playlistXitemCommand`
2. `handlerForURL('yc://...')` → наш ProtocolHandler (зарегистрирован на `yc`)
3. `explodePlaylist($client, $path, $cb)` → `$cb->([$url])` → `playlistXtracksCommand`
4. `Slim/Utils/Scanner/Remote.pm::scanURL` → `Slim/Music/Info.pm::isAudioURL($url)`
   → наш `isAudioURL { 1 }` (иначе LMS делает `HTTP::Request->new(GET => 'yc://...')`)
5. `Slim/Player/Song.pm::getNextSong` → `scanUrl($class, $url, $args)` → `$args->{cb}->($track)`
6. `getNextTrack($class, $song, $successCb, $errorCb)` — асинхронный контракт
   (Song.pm:319-321): резолв opaque → `$song->streamUrl($realUrl)` → `$successCb->()`
7. `Song::open` → `$handler->new({url => 'yc://...', ...})` → **наш `new()`**:
   `args->{url}` заменяется на `http://127.0.0.1:<port>/v1/audio/<handle>.<ext>`
   (LMS сбрасывает `song->streamUrl` на `track->url` после scanUrl — Song.pm:284-285,
   поэтому резолв делается прямо из `currentTrack()->url`)
8. RemoteStream синхронно открывает TCP → helper отдаёт 200 + байты

### 1.3 Ложные следы (что было НЕ причиной)
- `--streamaddr 127.0.0.1`: не требуется плагином. Ошибка
  `Couldn't create socket binding to <addr> - ` печатается HTTP.pm:59 при
  ЛЮБОМ undef из `SUPER::new`, реальная причина тогда была другая (см. 1.4).
  Подтверждено прогоном БЕЗ флага: воспроизведение работает, статус `play`.
- `localStreamAddr` пустой: конструктор `IO::Socket::INET` с пустым LocalAddr
  работает; на Daphile штатный запуск устанавливает его сам.
- `canDirectStream` handler-а: в 9.0.3 решение о direct-стриме принимает
  `$client->canDirectStream($url, $self)` (Song.pm:469), а не handler.

### 1.4 Последняя находка в цепочке: 404 из-за суффикса
Helper хранит handles без расширения (`h8-q1`), а URL нёс суффикс
(`h8-q1.flac` — нужен LMS для `typeFromSuffix`). `serveHTTP` искал handle
«h8-q1.flac» → 404 → RemoteStream::request возвращал undef → HTTP::new
печатал вводящее в заблуждение «Couldn't create socket binding».
Исправлено: `TrimSuffix(".flac"/".mp3")` перед поиском.

## 2. Матрица URI (фактические результаты)

| URI | результат |
|---|---|
| `yc://play/q1` | ✔ воспроизводится (основной маршрут) |
| `yc://play/q1.flac` | ✔ (resolve_opaque: `[A-Za-z0-9]+`, суффикс не мешает; формат по codec) |
| `yc://track/q1.flac` | ✗ отклонён дизайном: схема `yc://play/<opaque>` только; `track/` не резолвится |
| `yc://track:q1` | ✗ отклонён дизайном |
| `yconnect://play/q1` | зарегистрирована как тестовая схема в тестовой конфигурации; резолв идентичен `yc://play/` |
| `yconnect://play/q1.flac` | то же |
| `http://127.0.0.1:<port>/audio/<handle>.flac` | ✔ (маршрут `direct_http`, LMS-стандартный HTTP-трек) |

Примечание: `yconnect` регистрируется только при включённом флаге тестовой
конфигурации; в релизной сборке схема не регистрируется.

## 3. Сверка API с tarball LMS 9.0.3 (фактические runtime-значения)

| вызов | `yc://` | `http://` |
|---|---|---|
| `handlerForProtocol('yc')` | `Plugins::YandexConnect::ProtocolHandler` | n/a |
| `handlerForURL('yc://play/x')` | наш класс | n/a |
| `handlerForURL('http://127.0.0.1:...')` | n/a | `Slim::Player::Protocols::HTTP` |
| `isURL('yc://...')` | true (isValidHandler, Music/Info.pm:1198) | true |
| `isRemoteURL('yc://...')` | true (isValidRemoteHandler: `yc` не в %localHandlers) | true |
| `isAudioURL('yc://...')` | true — ТОЛЬКО благодаря нашему `isAudioURL { 1 }` (иначе suffix-check → false) | true |
| `getFormatForURL('yc://...')` | `flc`/`mp3` из резолва (наш переопределённый метод) | `typeFromSuffix` |

Различие yc:// vs http://: для `yc://` все решения формата/метаданных
идут через наш ProtocolHandler; `http://` обрабатывается штатным
Slim::Player::Protocols::HTTP (это и есть маршрут direct_http).

## 4. Сравнение реализаций (Spotty / Qobuz / TIDAL / YandexMusicLMS 0.86)

| аспект | YandexMusicLMS 0.86 | Spotty | Qobuz/TIDAL | Наш плагин |
|---|---|---|---|---|
| base class | HTTP | HTTP | HTTP | HTTP |
| registerHandler | `yandexmusic` | `spotify` | `qobuz://` / `tidal://` | `yc` (+тестовый `yconnect`) |
| scanUrl | cb с currentTrack | схож | схож | cb с currentTrack |
| scanStream | нет | нет | нет | нет (не нужен: isAudioURL) |
| explodePlaylist | cb | cb | cb | cb |
| getNextTrack | асинхронный: streamUrl + successCb | асинхронный | асинхронный | асинхронный: streamUrl + successCb |
| new() | подмена url на streamUrl | нет (отдельный класс) | зависит от версии | подмена url через resolve_opaque |
| formatOverride | есть | есть | есть | есть (`flc`/`mp3`) |
| getFormatForURL | есть | есть | есть | есть (резолв opaque) |
| track object | RemoteTrack в очереди | RemoteTrack | RemoteTrack | RemoteTrack (yc:// URL) |

Вывод: наш контракт повторяет YandexMusicLMS 0.86 — единственный
проверенный на Daphile путь; методы добавлялись только по подтверждённой
необходимости (isAudioURL — ветка Scanner::Remote; new() — Song::open
передаёт yc:// в RemoteStream).

## 5. Асинхронность добавления элемента
- `tracks:0` сразу после dispatch — НЕ доказательство отказа: добавление
  идёт через explodePlaylist-callback. Подтверждено: tracks:1 появляется,
  newsong приходит асинхронно.
- Статус Request: `play_fixture` POST возвращает 200, `setStatusDone`
  вызывается в callback; исключений LMS нет.
- Владелец очереди: плеер, выбранный на странице настроек (player_id).

## 6. Семантика событий Controller (исправлена)
События (не жёсткая последовательность — LMS асинхронен):
`PREPARED` → `DISPATCHED` → `ENQUEUED` → `RESOLVED` → `STREAM_OPENED` →
`STREAMING` → `PLAYING` → `PAUSED` → `ENDED` | `FAILED`.
- RESOLVED — в getNextTrack после успешного резолва.
- STREAM_OPENED — только фактический HTTP GET от helper origin
  (HEAD и сканер-пробы событий не порождают).
- STREAMING — байты аудио реально переданы (helper stream_progress).
- PLAYING — `isPlaying` + рост позиции (`Slim::Player::Source::songTime`)
  два тика подряд. «started» логируется ТОЛЬКО здесь.
- PAUSED — `$client->isPaused()`.
- ENDED — после PLAYING: стоп на позиции ≥ duration−1.5с.
- Все события коррелированы: item (handle), epoch, generation.

## 7. Ограничения (зафиксированы, не маскируются)
- **Seek по времени**: LMS переоткрывает стрим с `Range: bytes=0-`
  (запрос от 0), так как для RemoteTrack без сканирования
  `sourceStreamOffset` не вычисляется; `audio_size/audio_offset`
  на треке установлены, но seek всё равно стартует с нуля.
  Решение — P1 (WAV-обёртка/seekdata). Не выдаётся за рабочий seek.
- **Прямое соединение плеера к helper**: для http-URL LMS решает direct
  по `$client->canDirectStream`. На Daphile (один хост) 127.0.0.1
  корректен. В Docker-стенде плееры живут в `--network container:yc-lms`.
