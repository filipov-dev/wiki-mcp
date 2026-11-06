# OpenAPI для Yandex Wiki Public API

Wiki API сам отдаёт официальную спецификацию (OpenAPI 3.1): `https://api.wiki.yandex.net/v1/openapi.json`. В ней длинные имена операций, короткие английские описания и нет заголовков авторизации, а уровень доступа по HTTP-методу не определить: `POST` в Wiki API означает и поиск, и правку. Поэтому инструменты генерируются из объединённой спецификации:

- `wiki.upstream.json` — снимок официальной спецификации. Хранится в репозитории, чтобы сборка не зависела от сети. Руками не правится.
- `overlay.json` — файл-дополнение: наборы инструментов и запись для каждой операции (`"<МЕТОД> <путь>"`).
- `build_openapi.py` — скрипт объединения (Python 3.10+, без сторонних пакетов и сети).
- `wiki.openapi.json` — результат объединения; его читает `build.rs`. Руками не правится.

## Запись операции в дополнении

- `name` — имя MCP-инструмента; становится `operationId`. Исходный `operationId` сохраняется в `x-upstream-operation-id`.
- `toolset` — slug набора инструментов из списка `toolsets`; становится единственным тегом операции.
- `x-access-level` — `read`, `write` или `destructive`.
- Любые другие поля операции OpenAPI (`summary`, `description`, `externalDocs`, `parameters`, `requestBody` и другие) заменяют поля официальной спецификации.

Общие компоненты дополнения (`components`) добавляются к официальным; совпадение имён — ошибка.

## Пересборка

```bash
python3 crates/wiki-api/spec/build_openapi.py
python3 crates/wiki-api/spec/build_openapi.py --check
```

`--check` ничего не пишет и падает, если `wiki.openapi.json` не совпадает с пересборкой.

## Обновление снимка

```bash
curl -fsSL https://api.wiki.yandex.net/v1/openapi.json \
  | python3 -c 'import json,sys; json.dump(json.load(sys.stdin), sys.stdout, ensure_ascii=False, indent=2); print()' \
  > crates/wiki-api/spec/wiki.upstream.json
python3 crates/wiki-api/spec/build_openapi.py
```

Если в снимке появилась операция без записи в дополнении или пропала операция из дополнения, скрипт падает и называет её.
