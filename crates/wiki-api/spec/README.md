# OpenAPI для Yandex Wiki Public API

`wiki.upstream.json` — снимок официальной спецификации Wiki API (OpenAPI 3.1), которую отдаёт сам API: `https://api.wiki.yandex.net/v1/openapi.json`. Снимок хранится в репозитории, чтобы сборка не зависела от сети.

## Обновление снимка

```bash
curl -fsSL https://api.wiki.yandex.net/v1/openapi.json \
  | python3 -c 'import json,sys; json.dump(json.load(sys.stdin), sys.stdout, ensure_ascii=False, indent=2); print()' \
  > crates/wiki-api/spec/wiki.upstream.json
```

Снимок не правится руками: всё, чего в нём нет, описывается в файле-дополнении.
