# DEPLOYMENT_PLAN_0.0.25 — контролируемое обновление рабочей Daphile

**Версия:** 0.0.23 → 0.0.25 (Playback Ownership & State Synchronization)
**Статус:** ПЛАН. Ни один шаг НЕ выполняется без отдельного подтверждения
владельца. Запрещены до подтверждения: установка на Daphile, публикация
release, изменение production repo.xml.

Целевая система: Daphile 25.05 RT, LMS 9.0.3, PLAYER_01 (ESI Juli@).
Все шаги обратимы; авторизация и настройки не меняются (OAuth state —
в `cache/yandexconnect/`, вне каталога плагина; prefs плагина — в файле
LMS prefs; оба не затрагиваются обновлением ZIP).

---

## Фаза 0 — контрольный тест ТЕКУЩЕЙ версии (0.0.23, до установки)

Владелец выполняет на живой Daphile сценарий (сам, из приложения и Web UI;
агент только наблюдает):

1. A (локальная библиотека / старый плагин YandexMusicLMS) играет на PLAYER_01.
2. В приложении Яндекса выбрана «Daphile Hi-Fi», запущен B.
3. C (другой трек из приложения).
4. Pause → Resume из приложения.
5. D из Web UI Daphile (локальная библиотека).
6. E из приложения.

Регистрация: только пассивная (раздел «Пассивная диагностика» ниже).
Результат — эталон поведения старой версии (с чем сравнивать новую).

## Фаза 1 — RC-репозиторий и установка 0.0.25 (без публикации release)

**Временный RC-репозиторий** (штатный механизм LMS XML Repository,
production repo.xml НЕ трогается, GitHub release НЕ публикуется):

- На VPS A (185.93.105.16) размещается: `YandexConnect-0.0.25.zip` +
  `repo-rc.xml` (name/version/sha1/URL на тот же zip) под HTTPS,
  например `https://<vps-a>/ycrepo-rc/repo-rc.xml`.
- В Daphile: Settings → Advanced → Plugins → «Additional Repositories»
  добавляется URL RC-репозитория (production repo остаётся в списке).
- Plugins → Yandex Music Connect → обновить/включить: LMS скачивает ZIP,
  сверяет sha1 из repo-rc.xml, распаковывает при рестарте плагина
  (без перезагрузки Daphile и без изменения прошивки).
- Контроль установки: server.log `helper hello ok version=0.0.25
  mode=live` (в release-сборке фикстур нет → тест-хуки отвечают
  TEST_HOOK_DISABLED); LMS Information показывает версию плагина.

**Перед установкой** (исполнитель): бэкап каталога плагина
`InstalledPlugins/Plugins/YandexConnect` (tar) и фиксация текущей версии
(helper hello) — для Фазы отката.

## Фаза 2 — контрольный тест НОВОЙ версии (0.0.25)

Тот же сценарий A→B→C→Pause→Resume→D→E, что в Фазе 0. Дополнительно
сверяются маркеры 0.0.25 в server.log:

- `ynison state #N active=…` — получение кадра (YNISON RECEIVED);
- `desired=…` — DESIRED ITEM; `OBSERVER … observed=… proto=… title=…` —
  OBSERVED ITEM / CURRENT LMS PROTOCOL / ACTUAL LMS TITLE (каждые ~10с);
- `[own] …` — OWNERSHIP; `started item=…` / dispatch — LMS DISPATCH;
- `mode=… elapsed=…` — PLAYBACK MODE / ELAPSED;
- `PROGRESS_REPORT_SENT|SKIPPED reason=…` — PROGRESS REPORT / SKIP REASON;
- `FOREIGN_SOURCE` при D, повторный dispatch при E (T20-поведение).

Критерии приёмки: сценарий T20 воспроизводится так же, как на стенде
(в пределах живых таймингов), старый YandexMusicLMS и QobuzConnect
продолжают работать, серверный лог без ошибок плагина.

## Фаза 3 — решение о публикации

По результатам Фазы 2 владелец принимает одно из:
1. **Публиковать**: обновить production repo.xml (SHA-1 финального ZIP) и
   создать GitHub release v0.0.25 (отдельным согласованием).
2. **Оставить RC**: Daphile остаётся на RC-репозитории.
3. **Откатить** (ROLLBACK_PLAN_0.0.25.md).

---

## Пассивная диагностика живого теста (обязательные правила для агента)

Агент в живом тесте ТОЛЬКО наблюдает и фиксирует. Запрещено от имени
агента: отправлять команды воспроизведения; менять громкость; менять
ALSA; менять Squeezelite; отключать QobuzConnect; отключать
YandexMusicLMS; менять выбранный физический проигрыватель; очищать
очередь вручную. Воспроизведением управляет владелец (приложение +
Web UI).

Фиксируемые поля (источник — server.log, событие `OBSERVER` каждые ~10с
+ события диспетчера):

| Поле | Маркер в логе |
|---|---|
| YNISON RECEIVED | `ynison state #N active=… playable=…` |
| TARGET PLAYER | `target_player=` (OBSERVER) |
| DESIRED ITEM | `desired=` (OBSERVER) / `ynison: desired …` |
| OBSERVED ITEM | `observed=` (OBSERVER) |
| OWNERSHIP | `ownership=` (OBSERVER) / `[own] …` |
| LMS DISPATCH | `prepared handle=…` / `started item=…` |
| CURRENT LMS PROTOCOL | `proto=` (OBSERVER) |
| ACTUAL LMS TITLE | `title='…'` (OBSERVER) |
| PLAYBACK MODE | `mode=` (OBSERVER) |
| ELAPSED | `elapsed=` (OBSERVER) |
| PROGRESS REPORT | `PROGRESS_REPORT_SENT …` |
| SKIP REASON | `PROGRESS_REPORT_SKIPPED reason=…` |

OBSERVER — строго read-only (только `status`-запросы к LMS, никаких
команд). Секреты и временные URL в журнал не пишутся.
