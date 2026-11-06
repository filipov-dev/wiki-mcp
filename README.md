# wiki-mcp

MCP-сервер и CLI для [Yandex Wiki Public API](https://yandex.ru/support/wiki/ru/api-ref/): страницы, вложения, динамические таблицы и другие объекты Wiki из Claude Code, Codex и других MCP-клиентов.

> Проект в разработке: пока собирается только каркас бинарника.

- Работает через stdio или HTTP (`serve --http`).
- Инструменты генерируются из официальной OpenAPI-спецификации Wiki API.
- OAuth-токен хранится в системном хранилище (Keychain, Secret Service, Credential Manager), по умолчанию доступно только чтение.

## Сборка

```bash
cargo build --release
./target/release/wiki-mcp --version
```

## Лицензия

`MIT OR Apache-2.0`: [LICENSE-MIT](LICENSE-MIT), [LICENSE-APACHE](LICENSE-APACHE).
