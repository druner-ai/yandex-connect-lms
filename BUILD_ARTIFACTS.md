# BUILD_ARTIFACTS

## 1. Две сборки

| артефакт | содержимое |
|---|---|
| `YandexConnect-<VERSION>.zip` | релизная: plugin-код, helper, HTML, strings — БЕЗ тестового аудио и manifest |
| `YandexConnect-<VERSION>-diagnostic.zip` | диагностическая: + `fixtures/manifest.json` + `fixtures/audio/{t60a.flac,t60b.flac,t60c.mp3,t16.flac,t24.flac,tmp3.mp3}` |

Фикстуры — собственные сигналы; q1–q3 для RT-проверок по 60 с. Тестовые FLAC в релизную сборку НЕ входят.

## 2. Сборка

```bash
make helper VERSION=0.0.26     # статический Go-хелпер linux/amd64 (CGO=0, docker golang:1.22-alpine)
make package VERSION=0.0.26    # оба ZIP в packaging/
make verify  VERSION=0.0.26    # структурная проверка обоих ZIP
make repo REPO_URL=https://... # repo.xml (только при реальном URL)
```

## 3. Режимы helper

- `--fixture-manifest <path>` — ЯВНО включает fixture-режим.
  Авто-fallback в live исключён; при ошибке — `fixture_error` и
  классифицированные коды:
  - `FIXTURE_MANIFEST_NOT_FOUND`
  - `FIXTURE_MANIFEST_INVALID`
  - `FIXTURE_AUDIO_NOT_FOUND`
  - `FIXTURE_FORMAT_INVALID`
  Провайдер при ошибке fixture не запрашивается.
- относительные пути — от каталога манифеста (не cwd).
- `--fixture-throttle` — realtime-отдача (диагностические
  playback-тесты), включается префом `fixture_realtime` для null-выхода.
  В live и при `PROFILE=rt` этот преф должен быть выключен. В профиле RT
  скорость задаёт PCM-приёмник (стерео S32, 44,1 кГц, 352800 байт/с),
  а не второй ограничитель по среднему битрейту сжатого файла.

## 4. Хеши (заполняются после сборки)

| файл | sha256 |
|---|---|
| YandexConnect-0.0.11.zip | e45f14c3d1cb879973bede640301bdd0a03554ada5261c8df22a572aafc4d8b8 |
| YandexConnect-0.0.11-diagnostic.zip | e14aaa957f67dab1fd5e1c480a26966e869a36414194da685a962d4c57f38a2e |
| YandexConnect-0.0.12.zip | 6e6e19ba171748b6ddeea30f5ef6ca025fb70384314d567493e07d3e5391335c |
| YandexConnect-0.0.12-diagnostic.zip | 4e2b5db2a4f528db90668142b0497e68cc7ac3c455f12cdeb20bade32e1f2101 |

SHA-1 релизного ZIP для repo.xml: `c1423e851f1836a046c9135032962eb26f33cb35`

## 5. Дистрибуция (GitHub)

- Репозиторий: https://github.com/druner-ai/yandex-connect-lms (master)
- Релизный ZIP: https://github.com/druner-ai/yandex-connect-lms/releases/download/v0.0.12/YandexConnect-0.0.12.zip
- LMS-репозиторий плагина (repo.xml):
  `https://raw.githubusercontent.com/druner-ai/yandex-connect-lms/master/repo/repo.xml`
- Процедура установки на Daphile — DEPLOY_PRODUCTION_PLAN.md

## 6. Порядок поставки
1. Стендовые тесты проходят (P0-C, IPC, прокси).
2. Диагностический ZIP отдаётся владельцу для проверки.
3. На рабочую Daphile ничего не устанавливается без отдельного
   согласования (SPEC v2).
| YandexConnect-0.0.13.zip | ce8b09e442925d47d978f7a25c8c45cac1d9ea1059857d4e51c29bb87a25609e |
| YandexConnect-0.0.13-diagnostic.zip | 675f0e0f866753b31bca090508240125c84d4180a35b655205cdb98fa90deca2 |
SHA-1 релизного ZIP 0.0.13: 24b6cbad765f4829f0271125cd455d18aa277cfa

## 0.0.14 (31.12.2026) — live playback end-to-end
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.14.zip | 0b66f910b3a0ae048af0ec6d97a5880129636e56dfe7948519a025a5bacff45e |
| YandexConnect-0.0.14-diagnostic.zip | d869f816db617b81f7837863229155da8d0a4dfe5f5a80408e4bc03e1bb62621 |
SHA-1 релизного ZIP 0.0.14 (для repo.xml): ce6b0ea87470fe5720afd85498b43b59d8a68943

## 0.0.15 (31.12.2026) — bounded HTTP timeouts
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.15.zip | c42fbd42b551a288e402361f865d351c986857aadc83283b05a2f4bc11d420d4 |
SHA-1 релизного ZIP 0.0.15 (для repo.xml): ba4ef100721947c891bea3a1869ce61b8c692ffc

## 0.0.16 (31.12.2026) — OAuth sign-in works (sync rpc_wait)
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.16.zip | 706c1d43478324c170065ba56becc422ad7271b32ffca9005e6f05cd26a212fc |
SHA-1 релизного ZIP 0.0.16 (для repo.xml): b3c41a174c6858c9989056a61f96e8c29219fbe9

## 0.0.17 (31.12.2026) — stable Ynison session
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.17.zip | adff4902ec9e8b1c602436918b2548984e7818704b8b21c722cda6070309b883 |
SHA-1 релизного ZIP 0.0.17 (для repo.xml): 98e698c071abcfbd9d4322c98c0819e439a73649

## 0.0.18 (31.12.2026) — unconditional keepalive
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.18.zip | 23d7fa8a0e630583d2fa5468bd63ae1485b8e4bd747884a31ebf0261565c3d15 |
SHA-1 релизного ZIP 0.0.18 (для repo.xml): a483272579f6422195fcee240f16526db842d4ee

## 0.0.19 (31.12.2026) — report gating (duration=0)
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.19.zip | 142e34d042d3fe7968815d6b299f3a7704a3bacfa8d5ee9e15eeb204d8678633 |
SHA-1 релизного ZIP 0.0.19 (для repo.xml): 4a49669e8481389099cd4ff532206e962a535600

## 0.0.20 (31.12.2026) — playback handoff fixes
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.20.zip | 8d2eeccc3b13d9644336d9827ad4a08cb4d94e7085157486f36167061556e0f2 |
SHA-1 релизного ZIP 0.0.20 (для repo.xml): b1badb1df30637e82966f905d171cada81570770
Фиксы: плейлист-изоляция (clear перед dispatch), уважение paused при передаче, стоп+release при уходе приложения.

## 0.0.21 (31.12.2026) — paused-handoff ACK + live-path fixes
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.21.zip | 8e46e9ce509c17daade33acf98411cb99ac981c11c3eec278077e9b4fa9d1b60 |
SHA-1 релизного ZIP 0.0.21 (для repo.xml): be8aeb4d9d8234cdf34f1541e7a1154752f297b9
Фиксы: ACK при передаче с паузой (load+pause+seek+report), изоляция плейлиста и pause/resume-зеркало в ЖИВОМ пути _play_ynison_track (в 0.0.20 были только в legacy play_item), diag: progress_ms+adev.

## 0.0.22 (31.12.2026) — account diagnostics
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.22.zip | 8a5297026d156d2510ca2279bd2352a16ac36de73f96a0e9010fd1d3ae96b1f2 |
SHA-1 релизного ZIP 0.0.22 (для repo.xml): 6ea7e8285e6eb3511a1c2e43d7a0025ccd13d38d
Фикс: хелпер резолвит токен в логин аккаунта (api.music.yandex.net/account/status) и шлёт event account_info; плагин логирует "yandex account: <login>".

## 0.0.23 (31.12.2026) — account diagnostics hardened
| Артефакт | SHA-256 |
|---|---|
| YandexConnect-0.0.23.zip | (см. make package) |
SHA-1 релизного ZIP 0.0.23 (для repo.xml): 564d9db2e63521b43fd7fb8eeb16b1499466550d
Фикс: account lookup с ретраем (2с) и логированием всех ошибок в stderr→LMS log.

## 0.0.24 (31.12.2026) — account lookup decode fix
SHA-1 релизного ZIP 0.0.24 (для repo.xml): 11986a7c023007a1baf65e8929022b163851e388
Фикс: полное чтение тела account/status (1024-байтовый лимит ломал decode).

## 0.0.25 (01.01.2027) — Playback Ownership & State Synchronization
| Артефакт | SHA-256 | SHA-1 |
|---|---|---|
| YandexConnect-0.0.25.zip (release) | 98fd7dbd8bd1a0926f72599c1d400d45f1d3e6e7d6e988fd686e44647e9bd7ab | ca358c8acca70d0bb0f1c0c8db8f8abeaddc4e54 |
| YandexConnect-0.0.25-diagnostic.zip (стенд, fixture) | 8aa9f52151f0e94bb0cc1474b25cb65fb3db3a3cdd9b1e0d04eb104f0049fa4f | 718b6fccceaac5726bdd9014c3b411d07e9d585d |
F1-F8: ownership state machine, latest-wins, pending latch, QueueGuard-сессия,
унифицированный _launch_prepared, тест-хуки fixture. НЕ публиковался, на
прод не устанавливался. См. OWNERSHIP_FIX_REPORT.md / OWNERSHIP_REGRESSION_TESTS.md.

## 0.0.26 (01.01.2027) — RC, передача и владение плеером

| Артефакт | SHA-256 | SHA-1 |
|---|---|---|
| YandexConnect-0.0.26.zip (release) | 8765a0001c487e39496bd8557ba7fc5a70408ebc0b5888b4150b26090165d916 | 9c65b6adc5ce348b58c72129bdc5eb9ae01a4ec5 |
| YandexConnect-0.0.26-diagnostic.zip (стенд, fixture) | d96e138b6ccc5e35c2a73c17c75c0dd50ad348686b8a02dd861c0a94c14c12a8 | 68a005ba4021baebdfcdb13f1c8b4985a224b772 |

Отложенная передача, подтверждение Range и позиции, защита локального
выбора, восстановление очереди без запуска, контроль IPC и транспорта.
Для `packaging/repo-rc3.xml` используется SHA-1 **release**, не diagnostic.
После `make package` или `make verify` сверить суммы заново: ZIP содержит
временные метки. Сборки не публиковались в GitHub Releases.
