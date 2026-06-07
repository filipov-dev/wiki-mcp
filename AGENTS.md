# AGENTS.md

## Область действия

Этот репозиторий содержит TypeScript MCP Streamable HTTP сервер для работы с Yandex Wiki Public API. Сервер поднимает HTTP endpoint `/mcp`, принимает MCP-запросы и выполняет операции Yandex Wiki от имени runtime-токена из окружения.

Эти инструкции применяются ко всему репозиторию, если вложенный `AGENTS.md` не переопределяет или не уточняет их.

## Проект для агента

- Название проекта: `wiki-mcp-server`.
- Назначение: MCP сервер для работы со страницами, подстраницами и другими объектами Yandex Wiki через Public API.
- Основная идея безопасности: MCP клиент не передает токен Wiki. Сервер читает токен, тип авторизации и идентификатор организации только из переменных окружения.
- Основной язык и runtime: TypeScript, Node.js, MCP TypeScript SDK.
- Транспорт MCP: Streamable HTTP.
- Endpoint по умолчанию: `http://localhost:3000/mcp`.
- Упаковка: Docker image MCP сервера и локальный Docker Compose запуск.
- Локальная ветка по умолчанию: `main`.

## Проектные системы

- Wiki: `homepage/mcp/wiki-mcp-server`.
- SourceCraft organization: `filipov-dev`.
- SourceCraft repository: `https://sourcecraft.dev/filipov-dev/wiki-mcp-server`.
- Git remote должен использовать HTTPS: `https://git@git.sourcecraft.dev/filipov-dev/wiki-mcp-server.git`.
- Для SourceCraft Git в этом проекте используй HTTPS/HTTP transport, не SSH.
- Tracker queue: `MCP`.
- Tracker board: `https://tracker.yandex.ru/agile/board/25`.
- Tracker tag для задач этого репозитория: `wiki-mcp`.

## Работа с задачами

- Все задачи по этому репозиторию ведутся в queue `MCP` и помечаются тегом `wiki-mcp`.
- Основной фильтр задач: `Queue: MCP AND Tags: wiki-mcp`.
- Рабочие ветки создавай от актуального `main`.
- Формат ветки: `<ISSUE-KEY>_<short_slug>`, например `MCP-1_project_instructions`.
- Основной коммит: `<ISSUE-KEY>: <summary из Tracker>`.
- Для дополнительных коммитов сохраняй префикс `<ISSUE-KEY>:`.
- Pull request создавай в SourceCraft repository `filipov-dev/wiki-mcp-server`.
- Merge выполняй только по явной просьбе пользователя.

## Рекурсивные инструкции

Вложенные `AGENTS.md` уточняют правила для своей области. Перед изменением файлов учитывай ближайший вложенный файл и этот корневой контекст.

- `docs/AGENTS.md` — пользовательская документация, MCP API и OpenAPI-описание.
- `src/AGENTS.md` — TypeScript runtime, MCP tools, конфигурация и клиент Yandex Wiki.
- `test/AGENTS.md` — тесты без обращений к реальному Yandex Wiki API.

Не создавай `AGENTS.md` в generated/cache/runtime каталогах: `node_modules/`, `.pnpm-store/`, `dist/`, `coverage/`, `.cache/` и похожих локальных артефактах.

## Инструменты

- При запуске локальных команд используй Node из `nvm` разработчика:
  `source ~/.nvm/nvm.sh`
- Используй `pnpm`, а не npm или yarn.
- Ожидаемые проверки:
  - `pnpm typecheck`
  - `pnpm test`
  - `pnpm lint`, если менялись TypeScript-файлы или правила lint
  - `pnpm build`, если менялись runtime-код, tsconfig или упаковка
  - `docker compose config`, если менялась инфраструктура Docker Compose

Если меняются только документация, Wiki-страницы или `AGENTS.md`, сборку можно не запускать, но это нужно явно указать в финальном отчете.

## Инварианты безопасности

- Не коммить реальные секреты, токены, идентификаторы организаций, private keys, passphrase, пути к ключам, пути к Docker socket и другие чувствительные runtime-детали.
- Runtime-секреты держи только в локальном `.env`, который не должен попадать в Git.
- В Wiki, Tracker, AGENTS, README, тестах и логах используй плейсхолдеры вместо реальных секретов и идентификаторов организаций.
- Ошибки Yandex Wiki возвращай без утечки токенов и чувствительных заголовков.
- Не добавляй и не сохраняй `.plans`; если локальная директория `.plans` появилась, удали ее до сдачи работы.

## Правила кода

- Держи модули небольшими и согласованными с текущими границами директорий.
- Валидацию входных параметров MCP tools описывай через `zod`.
- Предпочитай строгий TypeScript без `any`, кроме границ с внешним JSON API.
- MCP tool должен возвращать понятный пользователю результат; ошибку Yandex Wiki оформляй как `isError=true` с HTTP статусом и телом ошибки без секретов.
- Не меняй публичные имена MCP tools без синхронного обновления `docs/API.md` и `docs/openapi.yaml`.

## Гигиена репозитория

- Не добавляй сгенерированный вывод в исходники, если он не версионируется намеренно, как `pnpm-lock.yaml`.
- Обновляй `README.md`, `docs/API.md` и `docs/openapi.yaml`, когда меняются пользовательские команды, MCP tools или OpenAPI-контракт.
- Регулярно обновляй корневой и вложенные `AGENTS.md`, когда меняются архитектура, границы директорий, инструменты, проверки или правила безопасности.
- Регулярно пересматривай `.gitignore` и `.dockerignore` при появлении новых generated/cache/runtime-файлов, локальных конфигов или секретов.
