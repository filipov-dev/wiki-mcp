# API MCP сервера

HTTP endpoint:

- `GET /health` — проверка готовности сервера.
- `POST /mcp` — MCP Streamable HTTP endpoint.
- `GET /mcp`, `DELETE /mcp` — возвращают `405 Method not allowed`, потому что сервер работает в stateless Streamable HTTP режиме.

## Авторизация к Yandex Wiki

MCP клиент не передает токен Wiki. Сервер берет его из окружения:

- `YANDEX_WIKI_TOKEN`
- `YANDEX_WIKI_AUTH_TYPE=oauth|iam`
- `YANDEX_WIKI_ORG_ID`
- `YANDEX_WIKI_ORG_TYPE=org360|cloud`

Сервер отправляет:

- `Authorization: OAuth <token>` для OAuth.
- `Authorization: Bearer <token>` для IAM.
- `X-Org-Id: <id>` для Yandex 360.
- `X-Cloud-Org-Id: <id>` для Yandex Cloud Organization.

## MCP tools

### `wiki_get_page`

Получает страницу по slug.

Параметры:

- `slug` string, обязательно.
- `fields` array, опционально: `attributes`, `breadcrumbs`, `content`, `redirect`.
- `raise_on_redirect` boolean, по умолчанию `false`.
- `revision_id` number, опционально.

Yandex Wiki API: `GET /pages`.

### `wiki_get_page_by_id`

Получает страницу по числовому ID.

Параметры:

- `id` number, обязательно.
- `fields` array, опционально.
- `raise_on_redirect` boolean, по умолчанию `false`.
- `revision_id` number, опционально.

Yandex Wiki API: `GET /pages/{id}`.

### `wiki_list_descendants`

Получает descendant-страницы от указанного корневого slug. Если нужен список страниц Wiki без дополнительного уточнения, начинайте с `slug=homepage`.

Параметры:

- `slug` string, по умолчанию `homepage`.
- `fields` array, опционально.

Yandex Wiki API: `GET /pages/descendants`.

### `wiki_create_page`

Создает страницу.

Параметры:

- `title` string, обязательно.
- `slug` string, обязательно.
- `content` string, опционально.
- `page_type` enum: `page`, `grid`, `cloud_page`, `wysiwyg`, `template`; по умолчанию `page`.
- `grid_format` enum: `yfm`, `wom`, `plain`; опционально.
- `cloud_page` object, опционально.
- `fields` array, опционально.
- `is_silent` boolean, по умолчанию `false`.

Yandex Wiki API: `POST /pages`.

### `wiki_update_page`

Обновляет страницу.

Параметры:

- `id` number, обязательно.
- `title` string, опционально.
- `content` string, опционально.
- `redirect` object, опционально.
- `fields` array, опционально.
- `allow_merge` boolean, по умолчанию `false`.
- `is_silent` boolean, по умолчанию `false`.

Yandex Wiki API: `POST /pages/{id}`.

### `wiki_append_content`

Добавляет контент в тело страницы, секцию или якорь.

Параметры:

- `id` number, обязательно.
- `content` string, обязательно.
- `target` enum: `body`, `section`, `anchor`; по умолчанию `body`.
- `location` enum: `top`, `bottom`; по умолчанию `bottom`.
- `section_id` number, требуется для `target=section`.
- `anchor_name` string, требуется для `target=anchor`.
- `anchor_fallback` boolean, по умолчанию `false`.
- `anchor_regex` boolean, по умолчанию `false`.
- `fields` array, опционально.
- `is_silent` boolean, по умолчанию `false`.

Yandex Wiki API: `POST /pages/{id}/append-content`.

### `wiki_delete_page`

Удаляет страницу.

Параметры:

- `id` number, обязательно.

Yandex Wiki API: `DELETE /pages/{id}`.

### `wiki_raw_request`

Выполняет произвольный относительный запрос к Public API Yandex Wiki. Нужен для разделов, для которых пока нет отдельного typed tool.

Параметры:

- `method` enum: `GET`, `POST`, `PUT`, `PATCH`, `DELETE`.
- `path` string, путь относительно `/v1`, например `/pages/123/resources`.
- `query` object, опционально.
- `body` any, опционально.

Пример:

```json
{
  "method": "GET",
  "path": "/pages/123/resources",
  "query": {
    "limit": 50
  }
}
```

## Формат ответа tools

Успешный ответ возвращается как JSON в текстовом MCP content block.

Ошибка Yandex Wiki возвращается как `isError=true` и JSON:

```json
{
  "ok": false,
  "status": 400,
  "statusText": "Bad Request",
  "error": {}
}
```
