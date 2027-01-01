# Ресёрч: почему приложение отзывает paused-хэндофф через ~11 секунд (0.0.25, прод 01.01.2027)

Собран из транскрипта ресёрч-субагента (astra 6.3, 17 шагов, источники ниже) + сверка с кодом
проекта. Субагент не успел сформировать финал (биллинг routerai), синтез выполнен лидом.

## Факты живого теста (13:05:39–13:05:50 UTC, прод)

- #40 13:05:39.39: active=1 paused=1 playable=157896414 progress_ms=124093 — приложение передало нам трек в паузе.
- 13:05:40: dispatch → PREPARING → PREPARED → DISPATCHED; QueueGuard-снэпшот (9 чужих qobuz-треков сохранены).
- 13:05:41.79: наш ACK — `updatePlayingStatus` (paused=1, progress=124093, duration=239990).
- #41 13:05:42.32: active=1 paused=1 — всё ещё наш. LMS стримил наш поток (STREAM_OPENED/STREAMING).
- #43 13:05:50.40 (+11.01 c от #40, +8.61 c от ACK): active=0, adev=телефон, ТОТ ЖЕ playable_id,
  но progress_ms=0 — приложение забрало воспроизведение и сбросило позицию в ноль.

## Гипотеза-первопричина

**Наш «paused handoff ACK» не подтверждает ЗАХВАТ активности — мы отвечаем голым
`updatePlayingStatus` без тактики перехвата (activity_interception_type) и без подтверждения
активности, поэтому приложение считает передачу несостоявшейся и по таймауту возвращает
активность себе.**

Протокол (эталон MarshalX/yandex-music-api, `ynison_state.py`):
```
PutYnisonStateRequestActivityInterceptionType:
  DO_NOT_INTERCEPT_BY_DEFAULT = 0  — устройство НЕ пытается перехватить активность
  INTERCEPT_IF_NO_ONE_ACTIVE     = 1  — перехват, если нет активного устройства
  INTERCEPT_EAGER                = 2  — перехват всегда
```
Наш helper шлёт (helper/ynison.go: `ynisonStatusRequest`): `{updatePlayingStatus: {playingStatus:
{progressMs, durationMs, paused, playbackSpeed, version{deviceId, version, timestampMs}}}}` —
полей `activityInterceptionType`, `updateActiveDevice`, `isCurrentlyActive` НЕТ.
Итог: сообщение трактуется как пассивный статус устройства, не претендующего на активность.

## Механизм «11 секунд»

MarshalX `session.py`: **`_TAKEOVER_TIMEOUT_MS = 10_000`** — таймаут захвата активности.
Документация yandex-music-api (docs/source/ynison.md, коммит #777): «Ответа на activate и
release плеер ждёт 5 секунд, на запуск очереди 10 секунд».
Наблюдение: 11.01 c от #40 до #43 = 10 000 мс (TAKEOVER_TIMEOUT) + ~1 c доставки/тиков.
Корреляция с keep_alive_timeout_seconds=10 в redirect — косвенная: WS жив часами (ping/pong
работают), разрыв — не транспортный, а логический: не дождавшись activate-подтверждения,
приложение отзывает активность на телефон.

## Почему progress_ms=0 в кадре отзыва

Приложение, не признав передачу состоявшейся, восстанавливает собственный локальный
снапшот сессии (позиция на момент передачи у телефона — 0: трек передавался «из паузы
с начала», телефон не принимал нашу позицию 124093 как владеемую). Наш отчёт не создал
у сервера версии состояния от нашего устройства как АКТИВНОГО владельца.

## Что отсутствует в нашей реализации (по эталонам)

1. **Тактика перехвата активности**: при получении active=1 кадра мы должны слать
   `PutYnisonState` с `activityInterceptionType = INTERCEPT_EAGER` (или IF_NO_ONE_ACTIVE),
   как минимум в первых сообщениях после хэндоффа.
2. **Подтверждение активности**: эталон jrfrigat/YandexMusic (YnisonPlayer.State.cs) шлёт
   `UpdateFullState` с `IsCurrentlyActive=true`; у нас updateFullState не используется вообще
   (только регистрация при коннекте — проверить helper.go run/connect).
3. **Периодические статусы активного устройства**: YandexMusicLMS (issue #5) — heartbeat_status
   каждые 30 c; .NET-эталон: пассивные молчат (MuteEventsIfPassive), активные — регулярно шлют
   статус. У нас — РАЗОВЫЙ ACK и молчание до следующего события (наши тики — только чтение).
4. **Версия-эхо**: приложение ждёт, что версии изменений идут от владельца активности
   (status.version.device_id). В живом transfer-кейсе (trudenboy research): телефон передаёт
   активность, оставляя version.device_id=PHONE; устройство должно отвечать СВОИМИ версиями.

## Рекомендации (ранжированы, только НАША сторона; QobuzConnect НЕ трогаем)

1. **(высокая уверенность, низкий риск)** В helper `ynisonStatusRequest`/команде `ynison.report`
   добавить поле тактики перехвата: при отправке ACK сразу после active=1 хэндоффа —
   `activityInterceptionType: "INTERCEPT_EAGER"` (проверить JSON-имя по betterproto: в
   snake_case-кадре сервера — `activity_interception_type_optional`? имя уточнить по эталону
   ynison_state.py, НЕ выдумывать).
2. **(высокая уверенность, средний риск)** Включить полноценное подтверждение активности:
   вместо/вместе с updatePlayingStatus слать `updateActiveDevice`/`updateFullState`
   (IsCurrentlyActive=true, capabilities canBePlayer) при хэндоффе; как минимум — каждые
   первые 1–2 сообщения после active=1.
3. **(средняя уверенность, низкий риск)** Пока мы владеем активностью (OWNED и owned-кадр
   active=1), слать периодический статус каждые ~15–30 c (heartbeat_status), как эталоны;
   в паузе — paused=1 + текущая позиция. Это удерживает сессию и синхронизирует позицию.
4. **(низкая уверенность, низкий риск)** Не открывать LMS-поток (не слать playlist play) до
   resume-кадра в paused-хэндоффе: держать трек загруженным в плейлисте на паузе. Это не
   протокольный фикс, а защита от побочных эффектов (и НЕ даёт QobuzConnect повода
   просыпаться — побочно, без каких-либо действий против QobuzConnect).
5. **(валидация)** Перед фиксом — снять сырой кадр/ответ: полный JSON нашего PutYnisonState
   и ответ сервера (PutYnisonStateResponse) при живом хэндоффе; убедиться, что сервер
   принимает INTERCEPT_EAGER от нашей роли (player). Стенд с fixture не даст этого — нужен
   один живой прогон с полным логированием payload (не секретов).

## Источники

- MarshalX/yandex-music-api (betterproto-эталон): yandex_music/ynison/models/ynison_state.py
  (PutYnisonStateRequestActivityInterceptionType, UpdateVersion), _core/session.py
  (_TAKEOVER_TIMEOUT_MS=10_000, _ACTIVITY_TIMEOUT_MS=5_000), _core/versions.py,
  docs/source/ynison.md (activate/release 5 c, запуск очереди 10 c; таблица report_progress),
  commit 6f5349e (комментарий таймаутов).
- trudenboy/ma-provider-yandex-ynison: docs/research/2026-09-01-live-ynison-official-client.md
  (Device transfer: active_device_id_optional=DEVICE, paused=true, version.device_id=PHONE),
  specs/done/0011-ynison-official-client-alignment.md, provider.py (update_playing_status,
  post-reconnect settle 2 c).
- music-assistant/server: music_assistant/providers/yandex_ynison/provider.py, ynison_client.py.
- jrfrigat/YandexMusic (.NET): YnisonPlayer.State.cs (UpdateFullState + IsCurrentlyActive),
  YnisonPlayer.Session.cs (MuteEventsIfPassive), YnisonPlayer.Activation.cs.
- chernyshalexander/YandexMusicLMS issue #5 «Ynison. heartbeats from non active device»
  (heartbeat_status каждые 30 c).
- SpolzerMod/yamusic-rs: issues #400 (потеря позиции при удалённом Play), #397
  (медленное первое подключение игнорирует команду телефона), PR #339.
- Локально: /home/deploy/dev/yandex-connect-lms/research/ynison/ (копия эталона),
  P0B1_YNISON_PROTOCOL.md, references/ynison-wire.md, helper/ynison.go
  (ynisonStatusRequest — текущий payload ACK без interception).
- Живой лог прода 13:05:39–13:05:50 (кадры #40–#43), сохранён: /tmp/slfull.log (Амстердам).
