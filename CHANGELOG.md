# CHANGELOG — YandexConnect LMS Plugin

## 0.0.26 — Handoff Hold: interception, active confirmation, heartbeat (2027-01-01)

**Причина:** живой тест 0.0.25 на проде: paused-хэндофф держался ~11 с, затем
приложение отзывало воспроизведение на телефон с обнулением позиции. Ресёрч
(эталоны MarshalX/yandex-music-api, music-assistant, jrfrigat/YandexMusic,
trudenboy/ma-provider-yandex-ynison) показал: таймаут — логический, не
транспортный: `_TAKEOVER_TIMEOUT_MS = 10_000` в эталонной сессии; наш
`updatePlayingStatus` без тактики перехвата трактовался как пассивный статус.
Полный разбор: `research/HANDOFF_REVOKE_RESEARCH_0.0.25.md`.

### H1 — Тактика перехвата активности
- `helper/ynison.go`: `ynisonStatusRequest` и `ynisonFullStateRequest` принимают
  `interception` и шлют `activityInterceptionType` (+ `playerActionTimestampMs`).
- Команды pause/resume активного устройства (ynison.command) шлются с
  `INTERCEPT_EAGER`.

### H2 — Подтверждение активности при хэндоффе
- `helper/helper.go` (`cmdYnisonReport`): флаг `confirm_active=1` → вместо
  пассивного статуса отправляется `updateFullState` с `isCurrentlyActive=true`
  и нашим playingStatus (очередь не передаётся — proto3: отсутствие = без
  изменений). Холодный старт по-прежнему шлёт полный updateFullState с
  пустой очередью.

### H3 — Heartbeat активного владельца
- `Controller.pm` (`_observerTick`): при `OWNED + ynisonActive` статус шлётся
  не реже раза в 15 с (эталоны — каждые 30 с; тишина активного устройства
  провоцирует отзыв). Чужая сессия — молчим (F3/F4 не нарушены).

### H4 — Paused-хэндофф без команды play
- `Controller.pm` (`_launch_prepared`): при paused=1 трек грузится через
  `playlist clear → add → index 0 → pause → time` БЕЗ `play` — звук не
  запускается без команды приложения, чужие LMS-плагины, реагирующие на
  play, не будятся (QobuzConnect не трогается никакими действиями).
- ACK хэндоффа: `INTERCEPT_EAGER` + `confirm_active=1` (см. H1/H2).

### H5 — Анти-гонка pause/resume (T14-флакость)
- `Controller.pm` (`_playbackWatch`, `_apply_ynison_state`): pause-reconcile
  выдерживает паузу >=1.5 c после resume; после resume ставится
  компенсирующий тик (+0.8 c) — если наша pause, летевшая в LMS, приземлилась
  после resume и снова затормозила плеер, игра восстанавливается. Устраняет
  гонку, из-за которой чужой play в тестах T14 изредка не фиксировался как
  FOREIGN_SOURCE (наша запоздалая `playlist pause` перебивала старт чужого
  трека). Критерии PASS не менялись.

### Пост-валидация Astra 6.3 (протокольный ревью, 01.01.2027)
Независимый ревью эталонных реализаций выявил два P0 и несколько P1/P2.
Полный отчёт субагента: research/ASTRA_0.0.26_VALIDATION.md.

### F1 (P0) — Идентичность устройства (первопричина инцидента)
- `helper/oauth.go` (`armYnison`): derived deviceID теперь СОХРАНЯЕТСЯ в
  `h.deviceID`. Раньше регистрация шла с непустым ID, а `is_active`
  сравнивался с пустым `h.deviceID` — активность трактовалась ЗЕРКАЛЬНО:
  пустой active_device_id = «мы активны» (диспатч трека, которого никто не
  передавал), наш собственный ID = «активен кто-то другой» (сворачивание
  хэндоффа). Объясняет живой тест 13:05:39 (#40 adev=пусто → dispatch) и
  13:05:50 (#43 adev=2043a964 → stop).

### F2 (P0) — Paused-хэндофф реально без старта
- `Controller.pm` (`_launch_prepared`): `playlist index` заменён на
  `stop` (если играет чужое) + `playlist jump 0 0 noplay` + `time` + `pause`.
  В LMS 9.0.3 `playlist index` без `_noplay` вызывает controller->play
  (Commands.pm `playlistJumpCommand`) — трек СТАРТОВАЛ вопреки paused.

### F3 (P1) — Без автоматического INTERCEPT_EAGER
- ACK хэндоффа — обычный `updatePlayingStatus` (без interception, без
  частичного updateFullState): V1Adapter принимает переданное состояние и
  публикует статус; EAGER мог отнять активность, уже возвращённую телефону.
- `helper.go` (ynison.command pause/resume): EAGER убран.

### F4 (P1) — Достоверный heartbeat
- `Controller.pm` (`_observerTick`): heartbeat только при `ynisonConnected`;
  позиция — elapsed>0 ? elapsed : последняя позиция из кадра (не фейковый 0).

### F5 (P2) — Канонизация wire-формата
- rid — UUIDv4 (crypto/rand); `device.info.type` = «WEB» (имя enum);
  `playerActionTimestampMs` = 0 при холодном старте (нет предшествующего
  действия), текущее время — при статусах.

### F6 — F2b: отложенный dispatch paused-хэндоффа (ревью переключений Astra 6.3)
- `Controller.pm` (`_apply_ynison_state`): paused-хэндофф НЕ трогает LMS —
  принимается логически (ACK с позицией кадра + re-ACK каждые ~15с), команды
  плееру не уходят до Resume. Qobuz/локальная библиотека продолжают играть
  нетронутыми (play-команда не будит чужой Connect-плагин; jump-noplay не
  оставляет плеер в STOPPED с потерянной позицией). Resume (кадр paused=0,
  с playable или без) диспатчит отложенный трек.
- `_launch_prepared`: ветка paused (только pause-во-время-dispatch) — play +
  pause; seek к позиции кадра — ОТЛОЖЕННЫЙ (+0.6с, guard поколения и
  владения): seek до открытия потока — молчаливый no-op в LMS.
- active=0 до Resume — отложенное намерение отбрасывается без следа.

## 0.0.25 — Playback Ownership & State Synchronization (2027-01-01)

**Цель:** исправить дефекты владения воспроизведением F1–F8 из аудита
`YandexConnect_PLAYBACK_OWNERSHIP_ROOT_CAUSE.md`; тестирование только на
изолированном стенде. На боевую Daphile не устанавливалось.

### F1 — Приоритет configured-плеера
- `$watchClientId` больше не может переопределять configured player:
  `_apply_ynison_state` и `_launch_prepared` всегда резолвят плеер через
  `_bound_client()` (pref `player_id`); команда на иной клиент отклоняется
  (`DEVICE_MISMATCH`, T16). `play_item` сверяет переданный client с configured.

### F2 — READY и повторная привязка
- READY = helper running + ynison connected + валидная конфигурация +
  доступный configured player (`_readiness()`).
- Кадр без bound client не отбрасывается: латчится как pending с
  отметкой времени; при появлении плеера (client-new) — повторная
  валидация (возраст ≤60с, active=1, generation) и только потом применение
  (`PENDING_REBIND`). Устаревший pending не применяется (`PENDING_STALE_DROPPED`,
  запрос resync вместо авто-применения).

### F3 — watchItem и обратная синхронизация (живой путь)
- `_play_ynison_track`/`_launch_prepared` заполняют `$watchItem` (handle
  хелпера) — в живом пути он раньше оставался пустым. Handle сверяется с
  ключом записи в `%opaque`, из которой берётся duration
  (`DURATION_RESOLVED`).
- Progress/pause/resume/EOF-отчёты в Ynison отправляются только при
  duration>0 с клампом progress≤duration; при невозможности отчёта —
  обязательный `PROGRESS_REPORT_SKIPPED reason=...`.
- Natural EOF детектируется по позиции ≥ duration−1.5с и логгируется
  `ENDED`; ручная остановка владельца (`stopped by user`) различается и
  не считается отказом.

### F4 — Явные состояния владения
- Введён конечный автомат владения: `UNBOUND → IDLE → CLAIM_PENDING →
  OWNED`, плюс `FOREIGN_SOURCE / RELEASING / FAILED`. `OWNED`
  устанавливается ТОЛЬКО после сверки фактического текущего URL LMS с
  ожидаемым (`OWNERSHIP_CONFIRMED`); до этого — `CLAIM_PENDING`.
- При `CLAIM_PENDING` асинхронное несовпадение URL не форсирует
  FOREIGN_SOURCE (ожидается newsong), но новое локальное действие
  владельца отменяет claim (`PENDING_CANCELLED`).
- stop/pause/resume по событиям Ynison выполняются только над своим
  item (`_is_ours`); чужой источник не трогается (`pause mirror skipped
  (not our item)`), устаревшие callback'и гасятся
  (`STALE_CALLBACK_DROPPED`), watch разоружается, отчёты чужого playback
  не шлются.
- После FAILED / ENDED / manual stop владение снимается (IDLE/FAILED);
  стейл `ownsLms` больше не существует как самостоятельное доказательство
  (совместимость: `owns_lms()` = CLAIM_PENDING|OWNED).
- Владение текущим треком (watch) и сессией (snapshot/restore) разделено:
  естественный переход между композициями Яндекса не сбрасывает snapshot
  исходной очереди (F7).

### F5 — Latest-wins вместо same-playable дедупликации (P0)
- Разделены `last_received / desired / pending / applied / observed`:
  `desired_key = "playable_id:queue_index"`, `applied_key` обновляется
  только в момент фактического dispatch. Повторный fire разрешён, когда
  ключ отличается, ничего не загружено, либо текущий URL LMS не наш
  (внешняя смена источника) — но НЕ по обычному фоновому кадру при
  подтверждённом OWNED.
- При смене desired ключа generation инкрементируется — результаты
  старых prepare отбрасываются (`STALE_CALLBACK_DROPPED`), проигрыватель
  не откатывается (T04/T05).
- Perl-falsy ловушка устранена во всех чтениях playable_id («0» — валидный
  числовой идентификатор; используется как сентинел deliberate-fail).

### F6/F8 — Единая модель состояний и унифицированный dispatch
- `DESIRED (ynison) / OBSERVED (LMS) / OWNERSHIP / PENDING` логически
  разделены; единый reconcile — `_apply_ynison_state`.
- Общий внутренний метод `_launch_prepared` для обоих путей контента:
  `play_item` (fixture/legacy) и `_play_ynison_track` (live) различаются
  только получением контента. Повторение ошибки 0.0.20 (фикс только в
  legacy path) исключено архитектурно.
- Собственные LMS-команды плагина маркируются suppression-окном
  (`_exec`, `ownDispatchUntil`): LMS рассылает playlist-запросы
  асинхронно после `execute()`, синхронный флаг не работал — наш
  dispatch отменял собственный claim как «локальный stop».

### F7 — QueueGuard: сессионный snapshot
- `capture()` — один раз на сессию владения: повторные вызовы
  возвращают существующий snapshot; Yandex A→B→C не заменяет его.
- Snapshot: url + индекс + позиция + pause/shuffle/repeat текущего
  элемента (элемент `playlist_loop` — hashref, url из `{url}`).
- `restore()` — без автозапуска (paused), не восстанавливает `yc://`
  (освобождённые handles) и не затирает новый локальный выбор владельца
  (`SNAPSHOT_DISCARDED`); при невозможности безопасного восстановления
  очередь не уничтожается.
- Snapshot сбрасывается при окончании сессии (release, FOREIGN_SOURCE).

### Диагностика
- События лога: `WATCH_ITEM_ASSIGNED`, `DURATION_RESOLVED`,
  `OWNERSHIP_CONFIRMED`, `FOREIGN_SOURCE`, `PENDING_CANCELLED`,
  `PENDING_REBIND`, `PENDING_STALE_DROPPED`, `STALE_CALLBACK_DROPPED`,
  `PROGRESS_REPORT_SENT/SKIPPED (reason=...)`, `SNAPSHOT_CAPTURED/
  RESTORED/DISCARDED` + correlation id (generation).
- Тест-хуки только в fixture-режиме (`test_action=state|event|status|
  snapshot|reset`); на live-сборке отвечают `TEST_HOOK_DISABLED`.
- `diag_state()` отдаёт полный снимок машины владения (для стенда).

### Регрессии
- `testing/ownership_test.py` — T01–T20 (см.
  `OWNERSHIP_REGRESSION_TESTS.md`); проходят через живой Controller-путь
  (инжект ynison-кадров в fixture-режиме).
- Ad-hoc харнесс чистой логики: 13/13 (falsy-ловушки, suppression-окно,
  сессионный snapshot, restore-гварды, latest-wins, wrong-player).

## 0.0.24 — диагностика аккаунта (2026-12-31)
- `account/status` в хелпере + событие `account_info` (логин аккаунта в
  лог плагина; токен не логируется). Исправлен лимит чтения тела
  (1024 байта) из-за которого JSON обрезался.

## 0.0.23 — (2026-12-31)
- Диагностические улучшения логов и readiness; продакшн фактически на 0.0.23.

### 0.0.25 — стендовая стабилизация (2027-01-01, до выпуска)
REALTIME-профиль стенда (squeezelite stdout → `pv -L 352800`, ~1.0x),
60-с фикстуры (t60a/t60b/t60c). Корневые причины и фиксы по прогонам:
- `$client->execute()` возвращает ОБЪЕКТ `Slim::Control::Request` —
  результат читается через `getResult()` (QueueGuard::capture, OBSERVER).
- Broadcast `playlist newsong` не содержит URL — URL берётся из
  `Slim::Player::Playlist::url()`.
- `playlist play` рождает инцидентный `playlist stop` (остановка старого
  трека) — короткое ожидание `stop` при `clear/play`, иначе собственный
  claim отменялся (`PENDING_CANCELLED`).
- Watch-тик мог попасть в середину dispatch и принять СТАРЫЙ чужой трек
  за смену источника — grace 2с с момента `CLAIM_PENDING` (T21-C1).
- Mismatch-вердикт OWNED отложен на 1.2с в пользу newsong-классификации
  (`FOREIGN_NEWSONG`), иначе newsong локального файла опаздывал и
  разоружённый watch его игнорировал (T21-C2).
- Helper IPC: int64-поля могут прийти JSON-строками (`"60000"`) — декод
  поля-за-полем с приёмом число-или-строка; `paused` как int (bool
  занулял структуру). Дедуп идентичных ynison-кадров в окне 3с.
- Restore без автозапуска: повторная пауза таймерами (+1.2с/+2.8с) —
  stream-open сбрасывал паузу (T12).
- PENDING-отмена по stop/pause отложена на 0.5с — stop от чужого
  перехвата не отменяет claim до newsong (T21-C1).
- Итог финальной регрессии: **23/23 PASS** на REALTIME-профиле.

## 0.0.22 — (2026-12-31)
- Диагностика логина аккаунта (подготовка account_info).

## 0.0.21 — paused-handoff ACK (2026-12-31)
- Хэндофф с paused=1: загрузка трека на паузе + немедленный
  `ynison.report` (ACK), удерживающий сессию на устройстве.

## 0.0.20 — изоляция плейлиста и stop при active=0 (2026-12-31)
- `playlist clear` перед dispatch (очередь не доигрывает чужие треки);
  при уходе сессии (`active=0`) остановка СВОЕГО воспроизведения.

## 0.0.19 — кламп прогресса (2026-12-31)
- Отчёты в Ynison: пропуск при duration≤0 и кламп progress≤duration
  (сервер рвал сессию на «progress > duration»).

## 0.0.18 — (2026-12-31)
- Устойчивость чтения Ynison (read-цикл без жёсткого дедлайна).

## 0.0.17 — (2026-12-31)
- Go-away/keepalive: сон max(backoff, goAway) при бане device_id.

## 0.0.16 — (2026-12-30)
- Первый релиз с live-Ynison (OAuth device flow, state-канал, encraw FLAC).

## 0.0.1 – 0.0.15 — (2026-12)
- Прототип: IPC-супервизор, yc:// ProtocolHandler, аудио-прокси,
  fixture-стенд (q1/q2/q3), регрессионный каркас.
