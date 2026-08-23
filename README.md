# Yandex Wiki MCP Server

TypeScript MCP сервер для работы с [Yandex Wiki Public API](https://yandex.ru/support/wiki/ru/api-ref/). Транспорт: MCP Streamable HTTP, endpoint по умолчанию `http://localhost:3000/mcp`.

## Что внутри

- MCP tools для страниц Wiki: получить, получить список подстраниц, создать, обновить, добавить контент, удалить.
- Typed tools для списка, загрузки, скачивания и удаления вложений.
- Одноразовый HTTP ingress для прямой передачи файлов из песочницы MCP-агента без base64.
- Multipart upload sessions с бинарными частями 5–16 МиБ.
- `wiki_raw_request` для остальных методов Public API: комментарии, ресурсы, таблицы, пользователи и операции.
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
WIKI_FILES_ROOT=./wiki-files
HOST=0.0.0.0
PORT=3000
EXTERNAL_PORT=3000
MCP_PATH=/mcp
```

Создайте каталог файлов, если нужен path-режим загрузки или скачивания:

```bash
mkdir -p wiki-files
```

Для Yandex 360 используйте `YANDEX_WIKI_ORG_TYPE=org360`, сервер отправит `X-Org-Id`.
Для Yandex Cloud Organization используйте `YANDEX_WIKI_ORG_TYPE=cloud`, сервер отправит `X-Cloud-Org-Id`.

## Работа с файлами

Binary-данные передаются одним из двух способов:

- `base64` — до 16 МиБ после декодирования;
- относительный путь внутри `WIKI_FILES_ROOT`.

Абсолютные пути, `..`, выход через symlink и неявная перезапись запрещены. Если `WIKI_FILES_ROOT` не задан, path-режим отключен, но base64 продолжает работать.

Если агент не видит файловую систему сервера, используйте прямой ingress:

1. Вызовите `wiki_create_file_ingress` с именем и точным размером файла.
2. Выполните из песочницы агента `curl --upload-file` на полученный одноразовый `upload_url` с `Content-Type: application/octet-stream`.
3. Передавайте возвращенный `path` в `wiki_upload_file_part` как `{ "type": "path", "path": "..." }`.

Файл передается напрямую из процесса `curl`; модель не читает и не формирует base64. URL действует 10 минут и принимается один раз. Максимальный размер ingress-файла — 256 МиБ.

Для multipart upload вызовите tools в таком порядке:

1. `wiki_create_upload_session` с именем и полным размером файла.
2. `wiki_upload_file_part` для каждой части с последовательным `part_number` от 1. Обычная часть занимает 5–16 МиБ; последняя может быть меньше 5 МиБ и передается с `is_last_part=true`.
3. `wiki_finish_upload_session`.
4. `wiki_attach_uploaded_files` с ID страницы и завершенной сессией.

Скачивание выполняют `wiki_download_attachment_by_slug` и `wiki_download_attachment_by_id`. Результат возвращается как base64 либо атомарно сохраняется внутри `WIKI_FILES_ROOT`.

Полный контракт всех tools и примеры аргументов приведены в [docs/API.md](./docs/API.md).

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

Compose монтирует локальный каталог `./wiki-files` в `/data/wiki-files` контейнера. Агент может заполнить его через `wiki_create_file_ingress`, не имея прямого доступа к каталогу; скачанные файлы появятся там же.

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
