# wiki-mcp

MCP-сервер и CLI для [Yandex Wiki Public API](https://yandex.ru/support/wiki/ru/api-ref/): страницы, вложения, динамические таблицы и другие объекты Wiki из Claude Code, Codex и других MCP-клиентов.

> Проект в разработке: пока собирается только каркас бинарника.

- Работает через stdio или HTTP (`serve --http`).
- Инструменты генерируются из официальной OpenAPI-спецификации Wiki API.
- Составные инструменты: загрузка локального файла вложением страницы одним вызовом (`upload_attachment`) и ожидание фоновых операций копирования и переноса страниц (`wait_for_operation`).
- OAuth-токен хранится в системном хранилище (Keychain, Secret Service, Credential Manager), по умолчанию доступно только чтение.

## Сборка

```bash
cargo build --release
./target/release/wiki-mcp --version
```

## HTTP-режим

Для агентов, которые не запускают локальный процесс, сервер работает по HTTP (Streamable HTTP без сессий). Общего токена на сервере нет: каждый агент передаёт свой токен Wiki и организацию в заголовках каждого запроса, сервер их не хранит. Локальные файлы в этом режиме выключены.

```bash
wiki-mcp serve --http                      # http://127.0.0.1:8767/mcp, только чтение
docker compose up --build -d               # то же в Docker (образ на Alpine)
```

```text
Authorization: OAuth <токен>         # или Bearer <IAM-токен Yandex Cloud>
X-Org-Id: <ID организации>           # или X-Cloud-Org-Id; можно задать флагом --org-id
```

Без токена сервер отвечает `401`, без организации — `400`, на чужой `Host` или `Origin` — `403`. Запуск, флаги, Docker, Compose и подключение клиентов — в [docs/http.md](docs/http.md).

## Лицензия

`MIT OR Apache-2.0`: [LICENSE-MIT](LICENSE-MIT), [LICENSE-APACHE](LICENSE-APACHE).
