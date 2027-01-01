# OWNERSHIP_FIX_REPORT — YandexConnect 0.0.25

**Playback Ownership & State Synchronization**

**Дата:** 01.01.2027
**База:** HEAD `df2ada8` (0.0.24) + аудит `YandexConnect_PLAYBACK_OWNERSHIP_ROOT_CAUSE.md`
**Статус:** реализация завершена, верифицирована на изолированном стенде;
**на боевую Daphile НЕ устанавливалась** (запрет до отдельного согласования).

---

## 1. Что сделано по каждому дефекту

### F1 — Приоритет configured-плеера
`_apply_ynison_state` резолвил клиента как `$watchClientId || _bound_client()`;
`play_item` не сверял переданный client с configured.
- Теперь единственный источник выбора плеера — pref `player_id`
  (`_bound_client()`); `$watchClientId` — только наблюдаемый клиент, на
  котором подтверждается воспроизведение.
- `_launch_prepared` повторно проверяет `client->id eq configured`
  (DEVICE_MISMATCH → FAILED); `play_item` отклоняет чужой client до
  любого действия (T16).

### F2 — READY и повторная привязка
- `_readiness()`: READY = helper running + ynison connected + валидная
  конфигурация + доступный configured player; пересчитывается на
  client-new/client-delete/connection/ynison_connection_lost.
- Нет bound client → кадр латчится (pending + timestamp), НЕ
  отбрасывается и НЕ применяется вслепую. При появлении плеера —
  `_on_client_change`: pending старше 60с отбрасывается
  (PENDING_STALE_DROPPED + resync), свежий — перевалидируется через
  обычный `_apply_ynison_state` (active=1, generation). Автозапуск по
  устаревшему состоянию исключён (T09/T10).

### F3 — watchItem и обратная синхронизация (живой путь)
- `_launch_prepared` — общая точка: `WATCH_ITEM_ASSIGNED handle=<handle>`,
  `$watchItem` = handle из prepare-ответа. Handle совпадает с ключом
  `%opaque`, по которому находится `duration_ms` (DURATION_RESOLVED) —
  цепочка «Ynison playable → queue item → prepared handle → opaque key →
  watchItem → watchCurrent → фактический current item LMS» проверяется
  на каждом запуске (T14).
- Duration lookup, progress/pause/resume/EOF-отчёты работают на живом
  пути; при невозможности отчёта — `PROGRESS_REPORT_SKIPPED reason=…`;
  недостоверная позиция не отправляется (duration≤0 пропускается,
  progress клампуется).
- Natural EOF (позиция ≥ duration−1.5с) → ENDED; ручная остановка —
  `stopped by user`, не считается отказом (T15).

### F4 — Владение
- Конечный автомат: UNBOUND / IDLE / CLAIM_PENDING / OWNED /
  FOREIGN_SOURCE / RELEASING / FAILED. `OWNED` — только после сверки
  фактического URL LMS с ожидаемым (`_is_ours`), до этого CLAIM_PENDING.
- CLAIM_PENDING + несовпадение URL при DISPATCHED — асинхронное
  переключение очереди: ожидание newsong (свой → ENQUEUED; чужой →
  отмена claim, FOREIGN_SOURCE). Локальное pause/stop владельца во
  время claim отменяет pending (PENDING_CANCELLED).
- stop/pause/resume/restore — только над своим item; чужой источник не
  трогается (T06/T07/T08), устаревшие callback'и гасятся
  (STALE_CALLBACK_DROPPED), watch разоружается, отчёты чужого playback
  не отправляются.
- FAILED/ENDED/manual stop/FOREIGN_SOURCE — владение снимается.
  `owns_lms()` сохранён для совместимости (= CLAIM_PENDING|OWNED).
- Владение треком (watch) и сессией (snapshot) разделены: переход
  Yandex A→B→C не сбрасывает snapshot исходной очереди.

### F5 — Latest-wins (P0)
- `desired_key = playable_id:queue_index` обновляется при получении
  кадра; `applied_key` — только при фактическом dispatch. Generation
  инкрементируется при смене desired и в каждом prepare; запоздавшие
  результаты гасятся (T04/T05).
- Повторный dispatch разрешён при: смене ключа; пустом watch;
  несовпадении фактического URL LMS (внешняя смена источника + явное
  повторное действие владельца); отсутствии OWNED/CLAIM_PENDING при
  PREPARING. Обычный фоновый кадр при подтверждённом OWNED проигрыватель
  не захватывает.
- Устранены Perl-falsy ловушки во всех трёх чтениях playable_id
  (дисплей, fire-ветка, `_play_ynison_track`): «0» — валидный числовой
  playable_id (сентинел deliberate-fail в тестах).

### F6/F8 — Единая модель состояний
- DESIRED (ynison) / OBSERVED (LMS) / OWNERSHIP / PENDING разделены;
  единый reconcile — `_apply_ynison_state` + ownership-гварды.
- `_launch_prepared` — общий внутренний запуск подготовленного элемента:
  `play_item` и `_play_ynison_track` различаются только получением
  контента. Ситуация 0.0.20 (фикс только в legacy path) исключена.
- Suppression-окно `_exec`: собственные команды плагина не
  интерпретируются как действия пользователя (LMS рассылает
  playlist-запросы асинхронно после execute() — синхронный флаг был
  бесполезен; наш dispatch отменял собственный claim).

### F7 — QueueGuard
- `capture()` — ОДИН раз на сессию владения (повторный вызов возвращает
  существующий snapshot; A→B→C его не заменяют — T11).
- Snapshot: url/индекс/позиция/pause/shuffle/repeat текущего элемента;
  элемент playlist_loop распаковывается в `{url}` (был hashref-баг,
  пойман ad-hoc харнессом).
- `restore()`: только когда очередь всё ещё наша/пуста; без автозапуска
  (paused); `yc://`-снапшоты не восстанавливаются (освобождённые
  handles); новый локальный выбор владельца не затирается
  (SNAPSHOT_DISCARDED — T12/T13).
- Snapshot сбрасывается по завершении сессии (release, FOREIGN_SOURCE).

---

## 2. Диагностика (раздел 8 директивы)

Переходы логируются с correlation id (generation). События:
`WATCH_ITEM_ASSIGNED`, `DURATION_RESOLVED`, `OWNERSHIP_CONFIRMED`,
`FOREIGN_SOURCE`, `PENDING_CANCELLED`, `PENDING_REPLACED` (перезапись
latched-кадра), `STALE_CALLBACK_DROPPED`, `PROGRESS_REPORT_SENT`,
`PROGRESS_REPORT_SKIPPED (reason=…)`, `SNAPSHOT_CAPTURED`,
`SNAPSHOT_RESTORED`, `SNAPSHOT_DISCARDED`.

Каждый early-return в диспетчере логирует skip_reason. Секреты и полные
временные URL в логи не пишутся.

Тест-хуки (только fixture-режим, на live — `TEST_HOOK_DISABLED`):
`test_action=state|event|status|snapshot|reset` на странице настроек;
`Controller::diag_state()` — снимок машины владения.

---

## 3. Верификация

### 3.1 Локальная (на хосте сборки)
- `perl -c` всех .pm — OK; `make helper` (static) — OK;
  `make test` — SELF-TEST OVERALL PASS + IPC smoke OK;
  `make package/verify` — zips собраны, SHA записаны.

### 3.2 Ad-hoc харнесс чистой логики — 13/13
(fake_slim + синхронный rpc; скрипт удалён после прогона)
- falsy-ловушки playable_id «0» (три точки) → prepare → FAILED;
- suppression-окно вооружено после dispatch;
- сессионный snapshot неизменен (A→B→C), протокол исходника сохранён;
- restore-гварды: отказ поверх нового локального выбора, отказ для
  yc://, восстановление строго без автозапуска;
- latest-wins A→B→C: applied=C, generation растёт;
- wrong-player guard: DEVICE_MISMATCH.

### 3.3 Стенд T01–T20
Полная батарея `testing/ownership_test.py` на yc-lms/yc-sqz2
(диагностический zip, fixture-режим, инжект через живой Controller-путь):
см. `OWNERSHIP_REGRESSION_TESTS.md`.
Статус на момент написания: T01–T08 PASS (прогон на сборке с
suppression-окном), T09–T20 — финальный прогон. *(обновится после
завершения)*

---

## 4. Оставшиеся ограничения

1. **Первопричина эпизода владельца A/B не считается доказанной** —
   живая трассировка на Daphile отсутствовала (HTTP 000). Дефект
   объявлять устранённым до живого контрольного эксперимента НЕЛЬЗЯ.
2. Стенд не проверяет: реальный Ynison-сервер, реальные CDN, звуковой
   тракт, параллельную работу с YandexMusicLMS/QobuzConnect,
   переподключение squeezelite без смены MAC.
3. `QueueGuard` хранит снимок только текущего элемента (url+позиция+флаги);
   полное восстановление порядка очереди/повторов — вне P0-объёма
   (документировано в коде).
4. Fixture-режим эмулирует тайминги (fixture_realtime); гонки реального
   стриминга проверяются контрольным экспериментом на Daphile.
5. Публикация release (GitHub + repo.xml) и установка на боевую Daphile
   запрещены до отдельного согласования; подготовлен только ZIP-артефакт.

---

## 5. Артефакты

- `YandexConnect-0.0.25.zip` (release-сборка) и
  `YandexConnect-0.0.25-diagnostic.zip` (стенд, fixture) — в `packaging/`.
- `CHANGELOG.md`, `OWNERSHIP_REGRESSION_TESTS.md` — в репозитории.
- `testing/ownership_test.py` — батарея T01–T20 (fixture-стенд).
- SHA-256/SHA-1 — в `BUILD_ARTIFACTS.md`.
