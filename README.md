# Yandex Wiki MCP Server

TypeScript MCP сервер для работы с [Yandex Wiki Public API](https://yandex.ru/support/wiki/ru/api-ref/). Транспорт: MCP Streamable HTTP, endpoint по умолчанию `http://localhost:3000/mcp`.

## Что внутри

- MCP tools для страниц Wiki: получить, получить список подстраниц, создать, обновить, добавить контент, удалить.
- `wiki_raw_request` для остальных методов Public API: комментарии, файлы, ресурсы, таблицы, пользователи и операции.
- Docker Compose запуск.
- Node через `nvm`, зависимости через `pnpm`.
- Артефакты API: [docs/API.md](./docs/API.md) и [docs/openapi.yaml](./docs/openapi.yaml).

## Версии

Проверено 5 июня 2026:

- Node.js Latest LTS: `v24.16.0`.
- Локально найден `nvm` и установленный Node `v24.16.0`.
- Актуальный `pnpm`: `11.5.2`; локально до Corepack был установлен `10.33.0`.
- `@modelcontextprotocol/sdk`: `1.29.0`.
- `typescript`: `6.0.3`.

## Быстрый старт после `git clone`

```bash
git clone https://git@git.sourcecraft.dev/filipov-dev/wiki-mcp-server.git wiki-mcp-server
cd wiki-mcp-server
```

Установите и включите Node через `nvm`:

```bash
nvm install 24
nvm use
corepack enable
corepack prepare pnpm@11.5.2 --activate
pnpm install
```

Создайте `.env`:

```bash
cp .env.example .env
```

Заполните:

```dotenv
YANDEX_WIKI_TOKEN=<oauth-or-iam-token>
YANDEX_WIKI_AUTH_TYPE=oauth
YANDEX_WIKI_ORG_ID=<organization-id>
YANDEX_WIKI_ORG_TYPE=org360
YANDEX_WIKI_BASE_URL=https://api.wiki.yandex.net/v1
HOST=0.0.0.0
PORT=3000
EXTERNAL_PORT=3000
MCP_PATH=/mcp
```

Для Yandex 360 используйте `YANDEX_WIKI_ORG_TYPE=org360`, сервер отправит `X-Org-Id`.
Для Yandex Cloud Organization используйте `YANDEX_WIKI_ORG_TYPE=cloud`, сервер отправит `X-Cloud-Org-Id`.

## Локальный запуск

```bash
set -a
source .env
set +a
pnpm dev
```

Проверка:

```bash
curl http://localhost:3000/health
```

## Запуск в Docker Compose

```bash
docker compose up --build
```

Чтобы поменять внешний порт контейнера, задайте `EXTERNAL_PORT`:

```bash
EXTERNAL_PORT=3001 docker compose up --build
```

Проверка:

```bash
curl http://localhost:3000/health
```

Если используете другой `EXTERNAL_PORT`, проверяйте его:

```bash
curl http://localhost:3001/health
```

Остановка:

```bash
docker compose down
```

## Добавление в Codex

В Codex добавьте MCP сервер с Streamable HTTP URL:

```json
{
  "mcpServers": {
    "yandex-wiki": {
      "type": "streamable-http",
      "url": "http://localhost:3000/mcp"
    }
  }
}
```

Если Codex запущен не на хосте, а в контейнере, используйте адрес, доступный из его сети, например `http://host.docker.internal:3000/mcp`.
Если поменяли `EXTERNAL_PORT`, укажите его и в URL Codex, например `http://localhost:3001/mcp`.

## Проверки разработки

```bash
pnpm typecheck
pnpm lint
pnpm test
pnpm build
docker compose config
```
