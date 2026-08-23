# MCP-12: вложения и сессии загрузки Wiki

## Цель

Расширить MCP-сервер типизированными операциями для вложений и multipart-сессий Yandex Wiki так, чтобы бинарные данные передавались без преобразования в текст, а локальные файлы были доступны только внутри явно разрешенного каталога.

Задача добавляет 11 MCP tools: пять операций с вложениями и шесть операций с сессиями загрузки. Существующие JSON tools и формат их успешных и ошибочных ответов должны сохраниться.

## Официальный контракт Yandex Wiki

Реализация следует [справочнику прикрепленных файлов](https://yandex.ru/support/wiki/ru/api-ref/attachments/) и [справочнику сессий загрузки](https://yandex.ru/support/wiki/ru/api-ref/upload_sessions/).

### Вложения

| MCP tool | Yandex Wiki API |
| --- | --- |
| `wiki_download_attachment_by_slug` | `GET /pages/attachments/download_by_url?url=<slug>/.files/<file_name>&download=true` |
| `wiki_list_attachments` | `GET /pages/{page_id}/attachments` |
| `wiki_attach_uploaded_files` | `POST /pages/{page_id}/attachments` с `upload_sessions` |
| `wiki_download_attachment_by_id` | `GET /pages/{page_id}/attachments/{file_id}/download` |
| `wiki_delete_attachment` | `DELETE /pages/{page_id}/attachments/{file_id}` |

### Сессии загрузки

| MCP tool | Yandex Wiki API |
| --- | --- |
| `wiki_create_upload_session` | `POST /upload_sessions` с `file_name` и `file_size` |
| `wiki_abort_all_upload_sessions` | `POST /upload_sessions/abort_all` |
| `wiki_get_upload_session` | `GET /upload_sessions/{session_id}` |
| `wiki_upload_file_part` | `PUT /upload_sessions/{session_id}/upload_part?part_number=N` |
| `wiki_finish_upload_session` | `POST /upload_sessions/{session_id}/finish` |
| `wiki_abort_upload_session` | `POST /upload_sessions/{session_id}/abort` |

`session_id` валидируется как UUID, `part_number` — как целое число от 1 до 10 000. Обычная часть должна занимать от 5 до 16 МиБ. Последняя часть может быть меньше 5 МиБ, но не может быть пустой или превышать 16 МиБ.

## Архитектура

### HTTP-клиент

`YandexWikiClient` получает явные типы тела запроса и ожидаемого ответа:

- JSON body сериализуется через `JSON.stringify` и получает `Content-Type: application/json`;
- binary body передается как `Uint8Array` с `Content-Type: application/octet-stream`;
- binary response читается только через `Response.arrayBuffer()`;
- существующие вызовы без явного response type сохраняют автоматическое JSON/text-поведение;
- ошибочный ответ разбирается отдельно по фактическому `Content-Type`, потому что binary endpoint может вернуть JSON-ошибку.

Заголовок `Accept` соответствует ожидаемому типу ответа. Авторизационные и организационные заголовки формируются прежним способом.

### Файловая песочница

Новый модуль `src/fileSandbox.ts` изолирует всю работу с base64 и файловой системой. Корень задается опциональной переменной `WIKI_FILES_ROOT`.

Path-режим доступен только при заданном `WIKI_FILES_ROOT`. Tool принимает только относительный путь. Модуль запрещает:

- абсолютные пути;
- сегменты `..`;
- файлы и родительские каталоги, которые после `realpath` оказываются вне корня;
- выход из корня через symbolic link;
- неявную перезапись существующего файла.

Для чтения проверяется реальный путь существующего файла. Для записи родительский каталог должен существовать внутри корня. Скачивание сначала пишет во временный соседний файл, затем атомарно публикует результат. При `overwrite=false` существующий файл остается неизменным; при `overwrite=true` заменяется сам путь назначения, а не цель symbolic link.

Base64 декодируется строго и ограничивается 16 МиБ декодированных данных. Binary output в base64 также ограничен 16 МиБ; для больших вложений MCP tool предлагает path-режим.

### Разбиение модулей

- `src/yandexWikiClient.ts` — общий JSON/binary transport;
- `src/fileSandbox.ts` — безопасные источники и назначения бинарных данных;
- `src/tools/attachments.ts` — пять attachment tools;
- `src/tools/uploadSessions.ts` — шесть upload-session tools;
- `src/tools/shared.ts` — общий формат MCP-результатов и ошибок;
- `src/tools.ts` — композиция существующих и новых регистраций;
- `src/config.ts` и `src/index.ts` — конфигурация песочницы и лимит MCP JSON body.

## MCP-контракт бинарных данных

### Источник части файла

`wiki_upload_file_part` принимает:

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

или:

```json
{
  "session_id": "00000000-0000-4000-8000-000000000000",
  "part_number": 1,
  "is_last_part": true,
  "source": {
    "type": "base64",
    "data": "SGVsbG8="
  }
}
```

`offset` по умолчанию равен нулю. Если `length` не указана, читается остаток файла, но итоговая часть все равно не может превышать 16 МиБ. `is_last_part=true` только снимает минимальный лимит 5 МиБ; он не меняет порядок частей и не завершает сессию автоматически.

### Назначение скачивания

Оба download tools принимают discriminated union:

```json
{ "destination": { "type": "base64" } }
```

или:

```json
{
  "destination": {
    "type": "path",
    "path": "downloads/manual.pdf",
    "overwrite": false
  }
}
```

Base64-ответ содержит `data`, `size` и `content_type`. Path-ответ содержит относительный `path`, `size` и `content_type`. Имя файла из удаленного ответа не используется как путь без явного значения от MCP-клиента.

### Лимит MCP transport

`express.json` получает лимит 24 МиБ. Этого достаточно для 16 МиБ бинарных данных после base64-кодирования и JSON envelope. Декодированный размер дополнительно проверяется независимо от HTTP-лимита.

## Валидация tools

- Идентификаторы страниц и вложений — положительные целые числа.
- `session_id` — UUID.
- `upload_sessions` — непустой массив UUID.
- `page_size` — 1–100; сортировка вложений ограничена значениями официального API.
- `file_size` — положительное безопасное целое число.
- Имя файла и slug — непустые строки.
- Binary source и destination задаются ровно одним вариантом discriminated union.
- Destructive annotations выставляются для удаления вложения и abort-операций.

## Ошибки и безопасность

Ошибки Yandex Wiki сохраняют HTTP status, status text и безопасно прочитанное тело. В MCP-ответ не включаются request headers, токен, organization ID или абсолютный путь корня песочницы.

Ошибки локальной валидации и файловой системы возвращаются через `isError=true` в том же JSON-формате, что и прочие tool errors. Пользователь видит относительный путь и понятную причину отказа, но не внутренние чувствительные пути.

`wiki_raw_request` остается JSON-only: новый бинарный контракт доступен через typed tools и не превращает raw tool в канал произвольного чтения файлов.

## Тестирование

Разработка идет по TDD с mock `fetch`, без запросов к реальному Yandex Wiki.

Проверяются:

1. JSON request/response и прежние заголовки без регрессии.
2. Binary request, `Content-Type: application/octet-stream`, `Accept` и точное совпадение байтов.
3. Binary response через `arrayBuffer`, включая нулевые байты и не-UTF-8 последовательности.
4. JSON-ошибка от binary endpoint.
5. Base64-лимиты и строгая декодировка.
6. Безопасное чтение/запись внутри `WIKI_FILES_ROOT`, запрет абсолютных путей, `..`, symlink escape и неявной перезаписи.
7. Границы 5 и 16 МиБ, последняя короткая часть и `part_number` 1–10 000.
8. HTTP method, path, query и body всех 11 tools через MCP-вызовы.
9. Сохранение бинарных байтов при обоих вариантах скачивания.
10. Формат безопасных MCP-ошибок.

Финальная проверка: `pnpm typecheck`, `pnpm test`, `pnpm lint`, `pnpm build` и `docker compose config`.

## Документация и упаковка

- `.env.example` описывает `WIKI_FILES_ROOT`.
- `.gitignore` исключает локальный каталог файлов.
- Docker Compose монтирует `./wiki-files` в `/data/wiki-files` и передает контейнеру этот корень.
- README объясняет base64/path-режимы и Docker mount.
- `docs/API.md` документирует все 11 tools и примеры полного upload/download flow.
- `docs/openapi.yaml` синхронно перечисляет MCP tools через документированное extension-поле и обновляет примеры JSON-RPC.

## Не входит в задачу

- Автоматический high-level tool, который сам создает сессию, делит файл, завершает загрузку и прикрепляет его.
- Хранение upload state на стороне MCP-сервера.
- Передача произвольных абсолютных путей.
- Потоковый MCP content type вне JSON/base64 и локальной песочницы.
- Изменение публичных имен существующих tools.
