#!/usr/bin/env bash
# Печатает тег последнего опубликованного релиза публичного репозитория.
#
#   scripts/release/latest-tag.sh
#
# Нужен ручному workflow tap-sync: формулу в tap можно пересобрать скриптом
# из main, не перезапуская сборку релиза.
#
# Переменные окружения:
#   TAP_REPO_TOKEN    персональный токен SourceCraft (API без токена отвечает 401
#                     даже для публичных репозиториев). Передаётся curl через
#                     файл заголовков 600, в argv и логе его нет.
#   PUBLIC_REPO       <org>/<repo> (по умолчанию filipov-dev/wiki-mcp)
set +x
set -euo pipefail
umask 077

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

PUBLIC_REPO="${PUBLIC_REPO:-filipov-dev/wiki-mcp}"
printf '%s' "$PUBLIC_REPO" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
  || die "PUBLIC_REPO должен быть вида <org>/<repo>"
[ -n "${TAP_REPO_TOKEN:-}" ] || die "нужен TAP_REPO_TOKEN"
command -v jq >/dev/null 2>&1 || die "нужен jq"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
printf 'Authorization: Bearer %s\n' "$TAP_REPO_TOKEN" > "$WORK/auth-header"

code="$(curl --proto '=https' -sS --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 60 \
  -H 'Accept: application/json' -H "@$WORK/auth-header" -o "$WORK/latest.json" -w '%{http_code}' \
  "https://api.sourcecraft.tech/repos/$PUBLIC_REPO/releases/latest")" || die "GET последнего релиза: запрос не выполнен"
[ "$code" = 200 ] || die "GET последнего релиза: HTTP $code"
tag="$(jq -r '.tag // empty' "$WORK/latest.json")"
printf '%s' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+' || die "у последнего релиза неожиданный тег '$tag'"
printf '%s\n' "$tag"
