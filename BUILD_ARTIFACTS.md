# BUILD_ARTIFACTS

## 1. Две сборки

| артефакт | содержимое |
|---|---|
| `YandexConnect-<VERSION>.zip` | релизная: plugin-код, helper, HTML, strings — БЕЗ тестового аудио и manifest |
| `YandexConnect-<VERSION>-diagnostic.zip` | диагностическая: + `fixtures/manifest.json` + `fixtures/audio/{t16.flac,t24.flac,tmp3.mp3}` |

Фикстуры — собственные сигналы (440+554 Гц, −18 dBFS, плавные
fade-переходы, 20 с). Тестовые FLAC в релизную сборку НЕ входят.

## 2. Сборка

```bash
make helper VERSION=0.0.11     # статический Go-хелпер linux/amd64 (CGO=0, docker golang:1.22-alpine)
make package VERSION=0.0.11    # оба ZIP в packaging/
make verify  VERSION=0.0.11    # структурная проверка обоих ZIP
make repo REPO_URL=https://... # repo.xml (только при реальном URL)
```

## 3. Режимы helper (0.0.11)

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
  playback-тесты), включается префом `fixture_realtime` (только
  diagnostic-сборка).

## 4. Хеши (заполняются после сборки)

| файл | sha256 |
|---|---|
| YandexConnect-0.0.11.zip | 2f79eaf7b43d5a112127ebe8f6733ec2497eb67aa2dfef2d72af9f5e08ab6ede (5 356 148 Б) |
| YandexConnect-0.0.11-diagnostic.zip | 9f02e60189c6e7527e1050457d99a6321626ecea3976a7a9fbc34a81d8bf7a6f (8 078 342 Б) |

## 5. Порядок поставки
1. Стендовые тесты проходят (P0-C, IPC, прокси).
2. Диагностический ZIP отдаётся владельцу для проверки.
3. На рабочую Daphile ничего не устанавливается без отдельного
   согласования (SPEC v2).
