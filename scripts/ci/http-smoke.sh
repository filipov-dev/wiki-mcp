#!/bin/sh
# Проверка запущенного сервера wiki-mcp в HTTP-режиме (serve --http-config), например
# контейнера из Dockerfile. POSIX sh и curl: работает в Alpine и Debian slim.
#
#   scripts/ci/http-smoke.sh <base-url>     # например http://127.0.0.1:8767
#
# В файле настроек сервера не должно быть org_id и cloud_org_id. Проверяется:
#   - GET /health отвечает 200 и {"status":"ok"};
#   - без Authorization — 401 и WWW-Authenticate со схемами OAuth и Bearer;
#   - чужой Host — 403 ещё до проверки токена; браузерный Origin — 403;
#   - без организации — 400 missing_organization;
#   - initialize и tools/list с фиктивным токеном и организацией отвечают 200,
#     инструкции — для HTTP-режима, файловых инструментов и save_to нет;
#   - адрес загрузки файла (/uploads/...): чужой Host — 403, без токена — 401,
#     неизвестный адрес с фиктивным токеном — 404;
#   - фиктивные токен и ID организации не возвращаются в ответах.
# К Wiki API скрипт не обращается: инструменты не вызываются.
set -eu

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

[ $# -eq 1 ] || { log "usage: $0 <base-url>"; exit 2; }
BASE="${1%/}"
command -v curl >/dev/null 2>&1 || die "нужен curl"

TOKEN="http-smoke-dummy-token"
ORG="http-smoke-org"
PROTOCOL="2025-06-18"
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"http-smoke","version":"0"}}}'
LIST='{"jsonrpc":"2.0","id":2,"method":"tools/list"}'

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Ждём готовности: контейнер может ещё стартовать.
i=0
until curl -fsS -o /dev/null "$BASE/health" 2>/dev/null; do
  i=$((i + 1))
  [ "$i" -lt 30 ] || die "$BASE/health не отвечает"
  sleep 1
done

# post <имя> <тело> [аргументы curl...]: код ответа в stdout, тело и заголовки — в $WORK.
post() {
  name="$1"
  body="$2"
  shift 2
  curl -sS -o "$WORK/$name.body" -D "$WORK/$name.headers" -w '%{http_code}' \
    -X POST "$BASE/mcp" \
    -H 'Accept: application/json, text/event-stream' \
    -H 'Content-Type: application/json' \
    -H "MCP-Protocol-Version: $PROTOCOL" \
    --data "$body" "$@"
}

expect() {
  [ "$2" = "$3" ] || { cat "$WORK/$1.body" >&2 2>/dev/null || true; die "$1: ожидался HTTP $3, получен $2"; }
  log "    $1: HTTP $2"
}

log "==> GET /health"
code="$(curl -sS -o "$WORK/health.body" -w '%{http_code}' "$BASE/health")"
expect health "$code" 200
grep -q '"status":"ok"' "$WORK/health.body" || die "health: неожиданное тело"

log "==> Без токена: 401"
code="$(post no-token "$INIT" -H "X-Org-Id: $ORG")"
expect no-token "$code" 401
grep -qi '^www-authenticate: OAuth ' "$WORK/no-token.headers" || die "нет WWW-Authenticate: OAuth"
grep -qi '^www-authenticate: Bearer ' "$WORK/no-token.headers" || die "нет WWW-Authenticate: Bearer"

log "==> Чужой Host и Origin: 403"
code="$(post foreign-host "$INIT" -H 'Host: evil.example')"
expect foreign-host "$code" 403
code="$(post foreign-origin "$INIT" -H "Authorization: OAuth $TOKEN" -H "X-Org-Id: $ORG" \
  -H 'Origin: http://evil.example')"
expect foreign-origin "$code" 403

log "==> Без организации: 400"
code="$(post no-org "$INIT" -H "Authorization: OAuth $TOKEN")"
expect no-org "$code" 400
grep -q 'missing_organization' "$WORK/no-org.body" || die "no-org: неожиданное тело"

log "==> initialize и tools/list с фиктивным токеном"
code="$(post initialize "$INIT" -H "Authorization: OAuth $TOKEN" -H "X-Org-Id: $ORG")"
expect initialize "$code" 200
grep -q '"serverInfo"' "$WORK/initialize.body" || die "initialize: нет serverInfo"
grep -q 'HTTP mode' "$WORK/initialize.body" || die "initialize: инструкции не для HTTP-режима"
code="$(post tools "$LIST" -H "Authorization: Bearer $TOKEN" -H "X-Cloud-Org-Id: $ORG")"
expect tools "$code" 200
grep -q '"name":"get_page"' "$WORK/tools.body" || die "tools/list: нет get_page"
grep -q '"name":"api_request"' "$WORK/tools.body" || die "tools/list: нет api_request"
if grep -q '"save_to"' "$WORK/tools.body"; then
  die "tools/list: файловые аргументы в HTTP-режиме"
fi
for name in upload_file_part download_attachment download_attachment_by_url download_attachment_preview; do
  if grep -q "\"name\":\"$name\"" "$WORK/tools.body"; then
    die "tools/list: файловый инструмент $name в HTTP-режиме"
  fi
done
log "    tools/list: $(grep -o '"name":"[a-z0-9_]*"' "$WORK/tools.body" | wc -l | tr -d ' ') инструментов"

log "==> Адрес загрузки файла: 403, 401, 404"
# Неизвестный одноразовый адрес: идентификатор и секрет нужной длины из нулей.
UPLOAD="$BASE/uploads/00000000000000000000000000000000/0000000000000000000000000000000000000000000000000000000000000000"
printf 'smoke' >"$WORK/upload.bin"
put_upload() {
  name="$1"
  shift
  curl -sS -o "$WORK/$name.body" -D "$WORK/$name.headers" -w '%{http_code}' \
    -T "$WORK/upload.bin" "$@" "$UPLOAD"
}
code="$(put_upload upload-host -H "Authorization: OAuth $TOKEN" -H "X-Org-Id: $ORG" -H 'Host: evil.example')"
expect upload-host "$code" 403
code="$(put_upload upload-no-token -H "X-Org-Id: $ORG")"
expect upload-no-token "$code" 401
code="$(put_upload upload-unknown -H "Authorization: OAuth $TOKEN" -H "X-Org-Id: $ORG")"
expect upload-unknown "$code" 404
grep -q '"not_found"' "$WORK/upload-unknown.body" || die "upload-unknown: неожиданное тело"

log "==> Токен и организация не возвращаются"
if grep -l -e "$TOKEN" -e "$ORG" "$WORK"/*.body "$WORK"/*.headers 2>/dev/null; then
  die "ответ содержит фиктивный токен или ID организации"
fi

log "==> Готово: HTTP-режим отвечает как ожидается"
