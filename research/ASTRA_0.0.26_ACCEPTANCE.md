# 0.0.26: приёмка управления воспроизведением — 01.01.2027 UTC

**GO только на контролируемую живую проверку после согласования.**
Не подтверждены приём ACK настоящим сервером, удержание устройства приложением,
точность перехода для произвольного VBR, поведение других Connect-плагинов и звук на ЦАП.
Прод и внешние музыкальные сервисы в этих тестах не использовались.

## Сборка и условия

- База: `77032c2`. Контрольные суммы ZIP — `BUILD_ARTIFACTS.md`.
  Установленный diagnostic: LMS 9.0.3, helper 0.0.26, fixture, PLAYER_RT.
  SHA-256 установленного helper и четырёх изменённых Perl-модулей совпали с деревом.
- Тесты выполнялись последовательно: полный `testing/ownership_test.py`,
  затем восемь отдельных запусков T14 и `--stress` (10 раундов).
  Единственный ограничитель скорости — выход PCM 352800 байт/с. За финальную серию
  (18:04–18:38) не было повторов, FIRST_ERRORS или пропущенных сценариев.
  После каждого запуска оставался один процесс helper.
- Промежуточные ошибки не засчитаны как PASS. На исходном билде T20 не дождался
  S4 и S5. На промежуточном стенде T14 №4 дал рост 23,6 с (0,86×) при двух
  ограничителях; в профиле RT снят лишний лимит сжатого потока, не порог T14.
  В следующей серии T24 не дошёл до захвата: смена индекса до готовности первого
  локального потока, в логе чтение 0 байт. Драйвер теперь дожидается прогресса
  и загрузки трёх записей до перехода. Обе серии заменены полным прогоном с нуля.

## Результаты

- PASS: self-test, IPC smoke, IPC 8/8, HTTP (полный файл и SHA-256, HEAD,
  диапазоны 206, ошибки 416/404, повторное открытие и освобождение).
- PASS: T34Frames, T34SeekRange, T34StatusWrite, go vet. Синтетический HTTP
  с поддержкой и игнорированием Range, локальный WebSocket без соединения с провайдером.
- PASS: T01–T33, 33/33. Ниже названия из финального вывода драйвера.

- PASS T01 foreign takeover detected, no false 'started'
- PASS T02 explicit handoff to B wins
- PASS T03 same track re-dispatched after foreign source
- PASS T04 latest-wins: only C plays
- PASS T05 late callback harmless (STALE logged)
- PASS T06 foreign D not stopped, ownership released
- PASS T07 late active=0 does not stop D
- PASS T08 late paused=1 does not pause D
- PASS T09 pending re-applied after rebind
- PASS T10 no auto-play from stale pending
- PASS T11 snapshot captured once, survives A->B->C
- PASS T12 queue restored without autostart (paused)
- PASS T13 user's D not overwritten by restore
- PASS T14 progress: growth/pause/resume/EOF-clamp/item/foreign-stop
- PASS T15 natural EOF detected, not manual stop
- PASS T16 bogus configured player rejected
- PASS T17 ynison loss -> NOT_READY, queue intact
- PASS T18 identical track_id, different queue idx -> re-dispatch
- PASS T19 recovery after FAILED
- PASS T20 pause/resume matrix (6 sequences)
- PASS T21 suppression precision (4 cases)
- PASS T22 report chain content verified (mock transport)
- PASS T23 same B after takeover; stale frames harmless
- PASS T24 ordered queue, index, position, shuffle/repeat, explicit resume
- PASS T25 two 65s holds, sparse resume, zero seek, no-client revoke
- PASS T26 cancelled prepare x4 and 3.6s single-flight
- PASS T27 exact item only in CLAIM_PENDING cancellation
- PASS T28 only a fresh activation reclaims player
- PASS T29 restore: zero decoder starts, no delayed pause
- PASS T30 pause/seek/resume, playing seek, echo and user pause
- PASS T31 opposite pause, stop during replacement, new generation
- PASS T32 missing URL bounded, A silent after B ACK, two heartbeat windows
- PASS T33 manual stop clears snapshot; release restores latest queue

## Контрольные наблюдения

- S4: 18:07:01 ACK паузы 35000/60000; после Resume в 18:07:04 один prepare.
  ProtocolHandler: FLAC offset 0 → 412483; helper: 412483–707118 из 707119 байт.
  Squeezelite: повторный старт 44100 Гц в 18:07:04.742500, получено 294636 байт.
  В 18:07:06 первый неприостановленный отчёт 36505 мс (post-seek position),
  IPC и fixture-mock p520. LMS: 36,82 → 38,36 с. Range измерен на участке
  LMS → helper, не выведен из заголовка ответа squeezelite.
- T24: 3 записи, индекс 1, позиция 2,09 с; проверены shuffle/repeat, явный Play.
  T29: ни одного скрытого старта декодера при восстановлении в обоих сценариях.
- T25: два удержания по 65 с, по четыре согласованных отчёта. T26: четыре
  отмены подготовки, отдельная задержка 3,6 с и один prepare на повтор одного намерения.
- T14 отдельно: PASS 8/8, рост 27,2–27,4 с за измерительный интервал, скорость 1,00×,
  на паузе изменение 0,0 с; после Resume 3,9–4,1 с; после смены источника 0 отчётов.
- Stress: PASS 80/80. Каждый раунд: T04, T05, T09, T10, T14, T20, T21, T23.
  Столбец роста — из драйвера: позиция от третьего замера, время от начала серии.

| Раунд | Результат | Рост T14 / окно | Скорость | S4 после seek |
|---:|---|---|---|---|
| 1 | PASS 8/8 | 27.3s/29s | 1.00x | 36.45 → 37.89s |
| 2 | PASS 8/8 | 27.3s/29s | 1.00x | 37.12 → 38.64s |
| 3 | PASS 8/8 | 27.2s/29s | 1.00x | 36.99 → 38.60s |
| 4 | PASS 8/8 | 27.2s/29s | 1.00x | 36.19 → 37.72s |
| 5 | PASS 8/8 | 27.3s/29s | 1.00x | 36.55 → 38.05s |
| 6 | PASS 8/8 | 27.2s/29s | 1.00x | 36.28 → 37.86s |
| 7 | PASS 8/8 | 27.2s/29s | 1.00x | 37.22 → 38.74s |
| 8 | PASS 8/8 | 27.2s/29s | 1.00x | 36.33 → 37.81s |
| 9 | PASS 8/8 | 27.3s/29s | 1.00x | 36.16 → 37.73s |
| 10 | PASS 8/8 | 27.3s/29s | 1.00x | 36.58 → 38.07s |

## Условия живой проверки

1. Согласовать окно и возврат на 0.0.25. Проверить release SHA-1, отсутствие
   фикстур, единственную сессию, привязку плеера и выключенный диагностический лимит.
2. При играющем локальном A передать B на паузе с 35 с, выдержать 65 с. До Resume
   A не должен прерываться; приложение не должно терять выбранное устройство.
3. Проверить один запуск B с восстановленной позиции, переход на C, Pause, Resume,
   перемотку в обе стороны. Сверить фактический звук, время и версию в ответном состоянии.
4. Выбрать другой источник D. Поздние статусы и возврат управления на телефон не должны
   менять D. Явно передать E заново. Проверить возврат очереди без запуска.
5. При самозахвате, потере позиции или лишнем старте остановить проверку, сохранить
   обезличенные временные метки и вернуться к предыдущей сборке.
