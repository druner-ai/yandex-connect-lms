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
| YandexConnect-0.0.11.zip | e45f14c3d1cb879973bede640301bdd0a03554ada5261c8df22a572aafc4d8b8 |
| YandexConnect-0.0.11-diagnostic.zip | e14aaa957f67dab1fd5e1c480a26966e869a36414194da685a962d4c57f38a2e |

## 5. Порядок поставки
1. Стендовые тесты проходят (P0-C, IPC, прокси).
2. Диагностический ZIP отдаётся владельцу для проверки.
3. На рабочую Daphile ничего не устанавливается без отдельного
   согласования (SPEC v2).
