# AGENTS.md

## Область действия

Этот репозиторий содержит MCP-сервер и CLI `wiki-mcp` на Rust для Yandex Wiki Public API. Сервер работает через stdio или HTTP (`serve --http-config <файл>`, Streamable HTTP без сессий); операции API генерируются при сборке из официальной OpenAPI-спецификации Wiki API и файла-дополнения к ней и доступны как MCP-инструменты.

Старый HTTP MCP-сервер на TypeScript удалён (MCP-97), его код сохранён в ветке `main-server`. В `main` его код не возвращай.

Эти инструкции применяются ко всему репозиторию, если вложенный `AGENTS.md` не переопределяет или не уточняет их.

## Проект для агента

- Название проекта: `wiki-mcp-server` (бинарник и публичный репозиторий — `wiki-mcp`).
- Назначение: MCP-сервер для работы со страницами, вложениями, таблицами и другими объектами Yandex Wiki из Claude Code, Codex и других MCP-клиентов.
- Основная идея безопасности: OAuth-токен Wiki хранится только в системном хранилище (Keychain и аналоги) по профилям, у каждого агента свой токен (в HTTP-режиме хранилища нет: токен приходит в `Authorization` каждого запроса и не сохраняется); операции записи выключены по умолчанию, уровень доступа — настройка профиля (на macOS права сверх чтения действуют только после одобрения владельцем). OAuth-приложение для получения токена создаёт сам пользователь, своего приложения в бинарнике нет.
- Язык и runtime: Rust (edition 2024), `rmcp`, `tokio`, `reqwest` с `rustls`.
- Упаковка: подписанные бинарники в релизах копии публичного репозитория на GitHub, Homebrew tap, `install.sh`.
- Лицензия: `MIT OR Apache-2.0`.
- Локальная ветка по умолчанию: `main`.

## Проектные системы

- Wiki: `homepage/mcp/wiki-mcp-server`.
- SourceCraft organization: `filipov-dev`.
- SourceCraft repository (приватный, рабочий): `https://sourcecraft.dev/filipov-dev/wiki-mcp-server`.
- Публичный репозиторий `filipov-dev/wiki-mcp` наполняется только из CI на релизный тег (MCP-89). Вручную в него не пушь.
- GitHub `github.com/filipov-dev/wiki-mcp` — копия публичного репозитория (те же коммиты `main` и теги) и место бинарников релизов. Её тоже наполняет только CI (`sync-github.sh`, `github-release.sh`); вручную не пушь. Квота организации SourceCraft на вложения публичных релизов — 1 ГиБ на все серверы, поэтому в релизах SourceCraft только `SHA256SUMS` и ссылки на GitHub.
- Git remote должен использовать HTTPS: `https://git@git.sourcecraft.dev/filipov-dev/wiki-mcp-server.git`. Для SourceCraft Git используй HTTPS/HTTP transport, не SSH.
- Tracker queue: `MCP`.
- Tracker board: `https://tracker.yandex.ru/agile/board/25`.
- Tracker tag для задач этого репозитория: `wiki-mcp`.
- Образец: `filipov-dev/tracker-mcp-server` (тот же подход и та же авторизация Яндекса для Tracker API). Код, скрипты CI и релиза переносятся оттуда с адаптацией. Общий код всех серверов (права и одобрение, настройки, регистрации, файл HTTP-сервера, `call`, `ui`) — в крейте `mcp-kit`.

## Работа с задачами

- Все задачи по этому репозиторию ведутся в queue `MCP` и помечаются тегом `wiki-mcp`.
- Основной фильтр задач: `Queue: MCP AND Tags: wiki-mcp`.
- Порядок работ задан связями «Зависит от» между задачами в Tracker.
- Рабочие ветки создавай от актуального `main`.
- Формат ветки: `<ISSUE-KEY>_<short_slug>`, например `MCP-87_tool_generator`.
- Основной коммит: `<ISSUE-KEY>: <summary из Tracker>`.
- Для дополнительных коммитов сохраняй префикс `<ISSUE-KEY>:`.
- Pull request создавай в SourceCraft repository `filipov-dev/wiki-mcp-server`.
- Merge выполняй только по явной просьбе пользователя.
- Описание PR и сообщения коммитов пиши простым текстом: только буквы, цифры, пробелы, точки, запятые, двоеточия и дефисы между словами. SourceCraft кладёт описание PR в сообщение коммита слияния, а Windows-раннер разбирает его через bash и падает ещё до запуска скрипта (`bash: -c: line N: unexpected EOF while looking for matching ...` в первом кубе `windows-check`): задача на `main` красная, и перезапуск того же коммита не помогает, нужен следующий коммит в `main`. Точный набор опасных символов не установлен: ломали обратные косые и обратные кавычки, а слияние с описанием, где были скобки, точка с запятой, списки и флаги вида `--check`, упало без них. Имена файлов и флагов называй словами, без блоков кода и списков.

## Рекурсивные инструкции

Вложенные `AGENTS.md` уточняют правила для своей области. Перед изменением файлов учитывай ближайший вложенный файл и этот корневой контекст.

- `crates/wiki-api/AGENTS.md` — спецификация, генератор операций, исполнитель запросов, хранение токенов.
- `crates/wiki-mcp-core/AGENTS.md` — MCP-инструменты, уровни доступа, инструкции для агентов.
- `crates/wiki-mcp/AGENTS.md` — бинарник: CLI, `connect`, `serve`, транспорт.
- `docs/AGENTS.md` — пользовательская документация.

Не создавай вложенные инструкции в generated/cache/runtime каталогах: `target/`, coverage/cache директориях и локальных runtime-материалах.

`AGENTS.md`, `CLAUDE.md`, `.claude/` и `.sourcecraft/` не попадают в публичный репозиторий. Не ссылайся на них из публичных файлов (README, `docs/`, код). Состав публичного репозитория задаёт белый список в `scripts/release/export-public.sh`: спецификация `crates/wiki-api/spec/` публикуется целиком (она нужна для сборки), `rust-toolchain.toml` обязателен; новый файл, который должен попасть в публичный репозиторий, добавляй в этот список.

Ключи задач Tracker (`MCP-<номер>`), ссылки на Tracker/Wiki и имя приватного репозитория допустимы только в `AGENTS.md`, `.sourcecraft/`, `scripts/ci/`, `scripts/release/`, сообщениях коммитов и описаниях PR. В коде, `README.md`, `docs/` и спецификации их быть не должно. Вместо ключа описывай саму работу словами.

## Инструменты

- Используй `cargo`. Минимальная версия Rust — `rust-version` в корневом `Cargo.toml`.
- Ожидаемые проверки перед завершением изменений:
  - `cargo fmt --all --check`
  - `cargo clippy --all-targets -- -D warnings`
  - `cargo test`
- Снимок официальной спецификации и файл-дополнение лежат в `crates/wiki-api/spec/`; как их обновить — в `crates/wiki-api/spec/README.md`. Отставание снимка от API и справочника показывает `python3 -I crates/wiki-api/spec/spec_drift.py` (сеть, без токена; код 0 — пусто, 3 — расхождения, 1 — источник недоступен); в CI это workflow `spec-drift` (раз в неделю по расписанию и вручную через `POST /repos/filipov-dev/wiki-mcp-server/cicd/runs` с `{"workflows":[{"name":"spec-drift"}]}`), а `linux-verify.sh` гоняет скрипт без сети. Красный `spec-drift` — повод обновить снимок обычным PR.
- CI (`.sourcecraft/ci.yaml`) работает только на self-hosted раннерах, общих с другими проектами: Linux — `runs_on: [ "self-hosted", "fast" ]` (два раннера), macOS — `[ "self-hosted", "macos" ]` (один), Windows — `[ "self-hosted", "windows" ]` (один). У каждой новой задачи должен быть `runs_on`. SourceCraft CI читает `ci.yaml` только из `main`.
- Windows (`x86_64-pc-windows-msvc`, нативная MSVC-сборка со статическим CRT): задача `windows-check` в verify и `release-windows-x86_64` в релизе (zip без подписи кода, его SHA-256 — в `SHA256SUMS`; `write-checksums.sh` требует все четыре платформы; Homebrew и `install.sh` Windows не касаются). Строки script на Windows-раннере выполняет bash из Git for Windows, поэтому каждый шаг — `powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File scripts/...ps1`; переменные CI скрипты читают сами. Сборка — `scripts/ci/windows-build.ps1` (каталог сборки `%LOCALAPPDATA%\wiki-mcp-ci\target` раннера; данные между задачами раннер не гарантирует, rustup и кэш cargo могут пропасть, поэтому сборка разбита на три куба через `-BudgetSeconds`, последний с `-Final`; `-Check` — clippy и тесты под Windows, их и гоняет `windows-check` в verify; релизная сборка, смоук и упаковка — только в релизе), смоук — `scripts/ci/windows-smoke.ps1` (запуск, профиль без токена, удалённые флаги, `serve --http-config`, токен в Credential Manager через `auth login --token-stdin`, MCP через stdio; без хранилища в сеансе раннера, ошибка 1312, шаги с токеном пропускаются с предупреждением), упаковка и загрузка в черновик на GitHub — `scripts/release/windows-package.ps1` и `windows-upload.ps1` (bash-скрипты публикации там не работают: нет jq), их проверка без сети — `scripts/ci/windows-release-test.ps1` (заглушка API на loopback). PowerShell-скрипты — в UTF-8 с BOM (Windows PowerShell 5.1), совместимы с PowerShell 5.1 и 7, сообщения в лог — на английском; локально (без pwsh) их не проверить, правь по образцу tracker-mcp. Скрипты `scripts/` в публичный репозиторий не попадают.
- Не перегружай CI: сначала локальные проверки, затем один push на PR; не пушь «merge main» без конфликта; не держи в очереди больше одного прогона verify. Связанные задачи веди стопкой веток и проверяй одним PR.
- Если меняется только документация и `AGENTS.md`, сборку можно не запускать; в отчете явно укажи, какие проверки выполнены и почему build пропущен.

## Релизы

- Релиз запускается тегом `vX.Y.Z` на коммите `main` (workflow `release`). Тег ставит владелец или оркестратор по явной просьбе; CI тегов не создаёт. Версию поднимает `scripts/release/bump-version.sh X.Y.Z` обычным PR, тег — после merge.
- Схема релиза: `release-source` (проверка версии, экспорт в публичный репозиторий, его копия на GitHub — `sync-github.sh`, черновики релиза в SourceCraft и на GitHub) → сборки Linux x86_64 и aarch64, macOS universal и Windows x86_64; каждая сборка грузит архив в черновик на GitHub (`github-release.sh --no-publish`, на Windows — `windows-upload.ps1`), macOS и Windows сначала проверяют доступ к GitHub (`scripts/ci/github-reach.sh`) → `release-publish` (`SHA256SUMS`, публикация на GitHub, затем релиз SourceCraft со ссылками — `publish-release.sh`) → `release-tap` (формула `wiki-mcp` в `filipov-dev/homebrew-tap` со ссылками на архивы GitHub и ветка `install` с `install.sh` на GitHub и в SourceCraft; оба — только macOS и Linux).
- `PUBLIC_REPO_TOKEN` — персональный токен с ролью maintainer на `filipov-dev/wiki-mcp` и `filipov-dev/homebrew-tap`. `GITHUB_RELEASE_TOKEN` — fine-grained токен GitHub (владелец ресурса `filipov-dev`, только репозитории серверов, Contents: read and write), один на все серверы, в Keychain владельца: `keychain://filipov-dev-github-release/ci`. Значения у агента не запрашиваются в чате: владелец кладёт их в Keychain, агент копирует `sourcecraft-mcp secret copy keychain://… sc://…`.
- Релизы, выпущенные до GitHub, переносятся `scripts/release/migrate-release.sh <tag>` вручную, от старых к новым: архивы скачиваются из SourceCraft и сверяются с `SHA256SUMS`, релиз на GitHub публикуется без отметки «последний», релиз SourceCraft пересоздаётся на том же теге без архивов (API не удаляет отдельное вложение, тег при удалении релиза остаётся). Токены — через `sourcecraft-mcp secret exec --env PUBLIC_REPO_TOKEN=PUBLIC_REPO_TOKEN --env GITHUB_RELEASE_TOKEN=GITHUB_RELEASE_TOKEN`; строки `install.sh` для перенесённого тега обновляет `update-installer.sh` с файлом из `--assets-out` для обеих веток `install`.
- В описании релиза нет списка коммитов и ключей задач.

## Инварианты безопасности

- Не добавляй токены, org id, пароли, private keys, passphrase, пути к ключам, пути к Docker socket или другие чувствительные runtime-детали в Wiki, Tracker, AGENTS, README, коммиты, тестовые fixtures или логи. Не коммить реальные ответы Wiki с персональными данными и содержимым страниц.
- Токен Wiki не читается из переменных окружения и `.env`: только из системного хранилища по профилю (stdio) или из заголовка `Authorization` текущего HTTP-запроса (`serve --http-config`). Команды, которая печатает токен, быть не должно. Токен не передаётся в аргументах MCP-инструментов.
- По умолчанию сервер работает только на чтение. Настройки stdio-сервера (уровень доступа, `allow_path`, наборы, динамические наборы, файлы инструментов, таймаут, предел ответа, логи) — только в профиле (`profiles.toml`), меняет их только `wiki-mcp ui`. Флагов и переменных окружения для настроек нет и добавлять их нельзя (уровень логов без `log_level` задаёт `RUST_LOG`): у `serve` только `--profile` и `--http-config`, у `call` — `--profile` и параметры вызова. `connect` регистрирует ровно `serve --profile <имя>`, новый профиль — только чтение, настройки существующего `connect` и `auth login` не меняют. Удалённые флаги разбирает `mcp_kit::removed` до чтения профиля и токена: `serve` через stdio работает без инструментов Wiki и просит открыть `ui`, в остальных случаях — ошибка и код 2. На macOS права сверх чтения действуют только после одобрения владельцем (Touch ID или пароль, одобренная копия — в Keychain, сервис `wiki-mcp.access`); без одобрения — только чтение с предупреждением в stderr. Профиль удаляется только через `approval::forget_with`: одобрение удаляется первым, а если это не удалось, токен, ключ и настройки остаются. Общая логика — в крейте `mcp-kit` (git-зависимость по тегу), а не копией в этом репозитории. В HTTP-режиме все настройки — в файле `--http-config`, без профиля, хранилища, одобрения и `tools.toml` пользователя: токен присылает агент, и границу задают его права; подсказки агенту там называют файл настроек сервера, а не профиль. Инструменты выше разрешённого уровня не регистрируются. У каждого инструмента есть `annotations` с `readOnlyHint`/`destructiveHint`.
- `api_request` принимает только относительные пути Wiki API (`/v1/...`) и не должен превращаться в произвольный HTTP-прокси; заголовки авторизации и организации переопределить нельзя.
- Ошибки Wiki `4xx` и `5xx` возвращаются MCP-клиенту как управляемый `isError: true` с HTTP-статусом и телом ошибки без секретов, процесс не падает.
- stdout занят протоколом MCP: логи и диагностика — только в stderr.

## Правила кода

- Держи транспорт MCP (`crates/wiki-mcp`) отдельно от ядра инструментов (`crates/wiki-mcp-core`) и клиента API (`crates/wiki-api`).
- Не используй `unsafe`, `unwrap()` и `expect()` вне тестов и `build.rs`.
- Комментарии и doc-комментарии пиши на русском языке, если они объясняют неочевидную логику, безопасность или контракты Wiki. Тексты `--help` CLI — на английском.
- Не добавляй новую абстракцию, если существующие границы крейтов достаточно ясно выражают изменение.

## Гигиена репозитория

- Не коммить `.env`, локальные логи, `target/`, cache/runtime директории и `.plans`.
- Если папка `.plans` появилась в проекте, удали её.
- Обновляй `README.md`, `docs/` и Wiki `homepage/mcp/wiki-mcp-server`, когда меняются MCP-инструменты, команды CLI, проверки, Tracker/SourceCraft контекст или правила безопасности.
- Регулярно пересматривай `.gitignore` и `.dockerignore` при появлении новых generated/cache/runtime-файлов, локальных конфигов или секретов.

## Агентский доступ (пилот MCP-418)

- `serve` через stdio (unix) опознаёт подключившегося агента (mcp-kit `access::agent`), дописывает его в `agents.toml` и без связок отдаёт ворота `access_status` (`access::gate`); связки `{agent, groups}` — `wiki-mcp.agents`. На Windows опознания нет — ворота не ставятся.
- Содержимое группы — `wiki-mcp.group/<имя>`: `src/access.rs` (`GroupRights`: уровень доступа и тулсеты). Права агента = объединение по его группам, затем пересечение с правами профиля (группа не расширяет одобренное); пустая группа ничего не даёт, с предупреждением. HTTP-режим (`--http-config`) проверку агентов не проходит: это сервис владельца.
- Выдача и галочки групп — вкладки TUI (в работе); реестры — `groups.toml` и `agents.toml` рядом с `profiles.toml`.
- Переименование профиля — `R` в списке профилей TUI (`WikiAdapter::rename_profile` → `cli/tui.rs::rename_profile`): настройки, токен и ключ сервисного аккаунта, одобренные права, связки, регистрации в клиентах; при сбое старый профиль остаётся, повтор безопасен.
