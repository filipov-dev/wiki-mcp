# API MCP сервера

HTTP endpoint:

- `GET /health` — проверка готовности сервера.
- `POST /mcp` — MCP Streamable HTTP endpoint.
- `PUT /file-ingress/{token}` — одноразовая потоковая передача файла в `WIKI_FILES_ROOT`.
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

## Безопасная передача файлов

Tools загрузки и скачивания используют discriminated union:

- `{ "type": "base64", ... }` — бинарные данные в base64, не более 16 МиБ после декодирования;
- `{ "type": "path", "path": "relative/file.bin", ... }` — относительный путь внутри `WIKI_FILES_ROOT`.

Path-режим отключен, если `WIKI_FILES_ROOT` не задан. Абсолютные пути, сегменты `..`, выход через symlink и неявная перезапись существующего файла запрещены. Абсолютный путь корня не возвращается в MCP-ответах и ошибках.

### `wiki_create_file_ingress`

Создает одноразовый HTTP URL, через который агент может передать файл из своей песочницы напрямую в `WIKI_FILES_ROOT`, не помещая binary/base64 в MCP-аргументы.

Параметры:

- `file_name` string, обязательно; только имя без каталогов.
- `file_size` positive safe integer, обязательно; точный размер в байтах, не более 256 МиБ.

Ответ содержит `upload_url`, `upload_method=PUT`, обязательный заголовок `upload_headers`, относительный `path` сохраненного файла и `expires_at`. URL действует 10 минут и принимается один раз.

После получения ответа агент выполняет внутри своей песочницы:

```bash
curl --fail --silent --show-error \
  --request PUT \
  --header 'Content-Type: application/octet-stream' \
  --upload-file '/sandbox/path/report.pdf' \
  '<UPLOAD_URL>'
```

Успешный endpoint возвращает `201`:

```json
{
  "path": "ingress/00000000-0000-4000-8000-000000000000/report.pdf",
  "size": 12345
}
```

Полученный `path` используйте в `wiki_upload_file_part` с `source.type=path`. Для файла до 16 МиБ достаточно одной части с `part_number=1` и `is_last_part=true`. Для большего файла используйте `offset` и `length`, не более 16 МиБ на часть.

Download tools возвращают:

```json
{
  "type": "base64",
  "data": "AAEC",
  "size": 3,
  "content_type": "application/octet-stream"
}
```

или:

```json
{
  "type": "path",
  "path": "downloads/file.bin",
  "size": 3,
  "content_type": "application/octet-stream"
}
```

### `wiki_download_attachment_by_slug`

Скачивает вложение по slug страницы и имени файла.

Параметры:

- `slug` string, обязательно.
- `file_name` string, обязательно.
- `destination` object, обязательно:
  - `{ "type": "base64" }`;
  - `{ "type": "path", "path": "downloads/file.bin", "overwrite": false }`.

Yandex Wiki API: `GET /pages/attachments/download_by_url` с `url=<slug>/.files/<file_name>` и `download=true`.

### `wiki_list_attachments`

Получает прикрепленные к странице файлы.

Параметры:

- `page_id` integer, обязательно.
- `cursor` string, опционально.
- `order_by` enum: `name`, `size`, `created_at`; опционально.
- `order_direction` enum: `asc`, `desc`; по умолчанию `asc`.
- `page_size` integer 1–100; по умолчанию `50`.

Yandex Wiki API: `GET /pages/{page_id}/attachments`.

### `wiki_attach_uploaded_files`

Прикрепляет к странице файлы из завершенных сессий загрузки.

Параметры:

- `page_id` integer, обязательно.
- `upload_sessions` array UUID, минимум один элемент.

Yandex Wiki API: `POST /pages/{page_id}/attachments`.

### `wiki_download_attachment_by_id`

Скачивает вложение по постоянному ID.

Параметры:

- `page_id` integer, обязательно.
- `file_id` integer, обязательно.
- `destination` object, обязательно; формат совпадает с `wiki_download_attachment_by_slug`.

Yandex Wiki API: `GET /pages/{page_id}/attachments/{file_id}/download`.

### `wiki_delete_attachment`

Удаляет вложение страницы.

Параметры:

- `page_id` integer, обязательно.
- `file_id` integer, обязательно.

Yandex Wiki API: `DELETE /pages/{page_id}/attachments/{file_id}`.

### `wiki_create_upload_session`

Создает multipart-сессию загрузки.

Параметры:

- `file_name` string, обязательно.
- `file_size` positive safe integer, полный размер файла в байтах.

Yandex Wiki API: `POST /upload_sessions`.

### `wiki_abort_all_upload_sessions`

Прерывает все активные upload sessions текущего пользователя. Параметров нет.

Yandex Wiki API: `POST /upload_sessions/abort_all`.

### `wiki_get_upload_session`

Возвращает состояние сессии загрузки.

Параметры:

- `session_id` UUID, обязательно.

Yandex Wiki API: `GET /upload_sessions/{session_id}`.

### `wiki_upload_file_part`

Загружает часть файла с `Content-Type: application/octet-stream`. Обычная часть должна занимать от 5 до 16 МиБ. Последняя часть может занимать от 1 байта до 16 МиБ.

Параметры:

- `session_id` UUID, обязательно.
- `part_number` integer 1–10000, обязательно; первая часть имеет номер 1.
- `is_last_part` boolean, по умолчанию `false`; снимает минимальный лимит 5 МиБ, но не завершает сессию.
- `source` object, обязательно:
  - `{ "type": "base64", "data": "..." }`;
  - `{ "type": "path", "path": "uploads/file.bin", "offset": 0, "length": 5242880 }`.

Если `length` не передана, читается остаток локального файла от `offset`, но не более 16 МиБ.

Yandex Wiki API: `PUT /upload_sessions/{session_id}/upload_part?part_number=N`.

### `wiki_finish_upload_session`

Собирает части и завершает сессию.

Параметры:

- `session_id` UUID, обязательно.

Yandex Wiki API: `POST /upload_sessions/{session_id}/finish`.

### `wiki_abort_upload_session`

Прерывает указанную сессию.

Параметры:

- `session_id` UUID, обязательно.

Yandex Wiki API: `POST /upload_sessions/{session_id}/abort`.

### Пример multipart upload

После `wiki_create_upload_session` загрузите обычную часть:

```json
{
  "session_id": "00000000-0000-4000-8000-000000000000",
  "part_number": 1,
  "is_last_part": false,
  "source": {
    "type": "path",
    "path": "uploads/archive.zip",
    "offset": 0,
    "length": 5242880
  }
}
```

Последнюю короткую часть можно передать как base64:

```json
{
  "session_id": "00000000-0000-4000-8000-000000000000",
  "part_number": 2,
  "is_last_part": true,
  "source": {
    "type": "base64",
    "data": "AAEC"
  }
}
```

Затем вызовите `wiki_finish_upload_session` и `wiki_attach_uploaded_files`.

### `wiki_raw_request`

Выполняет произвольный относительный JSON-запрос к Public API Yandex Wiki. Нужен для разделов, для которых пока нет отдельного typed tool. Binary body и произвольные локальные пути через этот tool не поддерживаются.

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
