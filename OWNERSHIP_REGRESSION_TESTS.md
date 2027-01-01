# OWNERSHIP_REGRESSION_TESTS — YandexConnect 0.0.25

**Как выполнялись:** изолированный стенд `yc-lms` (LMS 9, диагностический
zip 0.0.25, helper mode=fixture) + `yc-sqz2` (squeezelite, null-выход,
fixture_realtime=1, 20с на трек). Все события Ynison — синтетические,
инжектируются через fixture-тест-хук страницы настроек
(`test_action=state`) и проходят **живой Controller-путь**
(`_apply_ynison_state`), а не только `play_item`. Чужие источники —
локальные FLAC/MP3, запускаемые JSON-RPC (`playlist play file://…`).

Запуск: `python3 testing/ownership_test.py [T##]`

---

## Результаты (финальный прогон 2027-01-01)

| # | Тест | Результат | Примечание |
|---|---|---|---|
| T01 | Чужой источник играет; watch не подтверждает B по прогрессу A | **PASS** | FOREIGN_SOURCE, без ложного `started` |
| T02 | Явная передача управления B поверх стороннего A | **PASS** | подтверждённый переход на B |
| T03 | Повторный выбор той же композиции после чужого источника | **PASS** | повторный dispatch B |
| T04 | prepare(A)→B→C быстро | **PASS** | играет только C |
| T05 | Запоздавший callback prepare(A) | **PASS** | playback не меняется, STALE logged |
| T06 | Наш B играет; Web UI запускает D | **PASS** | ownership освобождён, D не остановлен |
| T07 | После D приходит старый active=0 | **PASS** | D продолжает играть |
| T08 | После D приходит старая пауза Ynison | **PASS** | D не тронут (`pause mirror skipped`) |
| T09 | active=1 до появления плеера; rebind применяет | **PASS** | OWNED после rebind |
| T10 | active=1 → active=0 → плеер появился | **PASS** | UNBOUND plays=0 (нет автозапуска) |
| T11 | Snapshot исходной очереди при A→B→C | **PASS** | sess1=9 sess2=9, items=1 idx=0 pos=0→0 |
| T12 | Restore после сессии | **PASS** | mode=pause (без автозапуска) |
| T13 | Restore не затирает новый выбор D | **PASS** | restored=0 |
| T14 | Progress reporting (живой путь) | **PASS** | growth 27.1с/29с rate=1.00x, пауза 0 роста |
| T15 | Natural EOF ≠ manual stop | **PASS** | ENDED=1 manual=0 (60-с фикстура) |
| T16 | Команда на PLAYER_02 при configured PLAYER_01 | **PASS** | DEVICE_MISMATCH → UNBOUND |
| T17 | Потеря Ynison | **PASS** | NOT_READY, очередь не тронута |
| T18 | Одинаковые track_id, разные queue_index | **PASS** | re-dispatch 300:1 |
| T19 | Восстановление после FAILED | **PASS** | OWNED после recovery |
| T20 | Матрица pause/resume (6 последовательностей) | **PASS** | S1–S6 все зелёные |
| T21 | Точность подавления (4 случая) | **PASS** | C1–C4 все зелёные |
| T22 | Цепочка отчёта Controller→IPC→transport | **PASS** | progress_ms=237 duration_ms=60000 |
| T23 | Тот же B после перехвата; stale-кадры | **PASS** | dispatches+0 |

---

## Схема каждого теста (механика)

- **Иностранный источник** — `playlist clear; playlist play file://…` через
  JSON-RPC (минуя плагин), затем проверка состояния машины владения
  (`test_action=status` → `diag_state()`) и лога (`server.log`).
- **Наши треки** — синтетические кадры `ynison_state`
  (`is_active`, `playable_id`, `queue_index`, `duration_ms`,
  `progress_ms`, `paused`), маппящиеся на фикстуры q1/q2/q3 по
  `track_id % 3`; `track_id=0` — deliberate FAIL (FIXTURE_TRACK_NOT_FOUND).
- **Плеер** — squeezelite с null-выходом: трек «проигрывается» в
  реалтайме только при `fixture_realtime=1` (иначе съедается за ~1с и
  вотчер не успевает подтвердить PLAYING).
- **Сценарий «нет плеера»** (T09/T10) — `docker stop yc-sqz2` +
  `docker restart yc-lms`: после перезапуска LMS клиент отсутствует,
  пока squeezelite не переподключится (остановленный плеер из LMS не
  исчезает сам по себе — объект клиента живёт).

## Критерии-маркеры в логе (все подтверждены на стенде)

`FOREIGN_SOURCE`, `PENDING_CANCELLED`, `PENDING_REBIND`,
`PENDING_STALE_DROPPED`, `STALE_CALLBACK_DROPPED`,
`WATCH_ITEM_ASSIGNED`, `DURATION_RESOLVED`, `OWNERSHIP_CONFIRMED`,
`PROGRESS_REPORT_SENT`, `PROGRESS_REPORT_SKIPPED reason=…`,
`SNAPSHOT_CAPTURED`, `SNAPSHOT_RESTORED`, `SNAPSHOT_DISCARDED`,
`TEST_HOOK_DISABLED` (на live).

## Дополнительно: ad-hoc харнесс чистой логики (13/13)

Харнесс на fake_slim-стабах с синхронным rpc (скрипт-однодневка, удалён
после прогона) покрыл гонки, которые стенд не может воспроизвести
детерминированно:
- playable_id `"0"` проходит все Perl-falsy точки (три места) и падает в
  FAILED через prepare — финальный фикс;
- suppression-окно `_exec` вооружено после нашего dispatch;
- сессионный snapshot неизменен при A→B→C; restore-гварды: отказ поверх
  нового локального выбора, отказ для yc://, восстановление строго без
  автозапуска;
- latest-wins: applied=C при A→B→C, generation растёт;
- wrong-player guard: DEVICE_MISMATCH.

## Ограничения стенда (что НЕ проверялось)

- Реальный Ynison-сервер, реальные CDN-URL и FLAC/MP3-контент
  (стенд — фикстуры; live-проверка прошлых версий — на Daphile владельца).
- Поведение при повторном коннекте одного и того же squeezelite без
  смены MAC (стенд пересоздаёт клиента заново).
- Звуковой тракт (null-выход) и тайминги пауз в реальном времени
  (fixture_realtime эмулирует 20с/трек).
- Влияние второго плагина (YandexMusicLMS legacy) и QobuzConnect —
  на стенде отсутствуют; поведение при параллельной работе проверяется
  только на боевой Daphile в рамках контрольного эксперимента.
