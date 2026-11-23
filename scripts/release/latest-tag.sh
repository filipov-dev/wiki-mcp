#!/usr/bin/env bash
# Печатает тег последнего опубликованного релиза на GitHub.
#
#   scripts/release/latest-tag.sh
#
# Нужен ручному workflow tap-sync: формулу в tap можно пересобрать скриптом
# из main, не перезапуская сборку релиза. Архивы — в релизах GitHub
# (github-release.sh), поэтому последний релиз берётся оттуда.
#
# Переменные окружения:
#   GITHUB_RELEASE_TOKEN  необязательный токен GitHub (лимит анонимных запросов
#                     с адреса раннера мал). Передаётся curl через файл
#                     заголовков 600, в argv и логе его нет.
#   GITHUB_REPO       <org>/<repo> (по умолчанию filipov-dev/wiki-mcp)
set +x
set -euo pipefail
umask 077

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

GITHUB_REPO="${GITHUB_REPO:-filipov-dev/wiki-mcp}"
printf '%s' "$GITHUB_REPO" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
  || die "GITHUB_REPO должен быть вида <org>/<repo>"
command -v jq >/dev/null 2>&1 || die "нужен jq"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
: > "$WORK/auth-header"
[ -z "${GITHUB_RELEASE_TOKEN:-}" ] || printf 'Authorization: Bearer %s\n' "$GITHUB_RELEASE_TOKEN" > "$WORK/auth-header"

# --retry-all-errors: без него curl не повторяет обрыв соединения (код 7), а
# запрос только читает, повтор безопасен. /releases/latest — последний
# опубликованный релиз без черновиков и предрелизов.
code="$(curl --proto '=https' -sS --retry 5 --retry-delay 5 --retry-all-errors --connect-timeout 20 --max-time 60 \
  -H 'Accept: application/vnd.github+json' -H "@$WORK/auth-header" -o "$WORK/latest.json" -w '%{http_code}' \
  "https://api.github.com/repos/$GITHUB_REPO/releases/latest")" || die "GET последнего релиза: запрос не выполнен"
[ "$code" = 200 ] || die "GET последнего релиза: HTTP $code"
tag="$(jq -r '.tag_name // empty' "$WORK/latest.json")"
printf '%s' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+' || die "у последнего релиза неожиданный тег '$tag'"
printf '%s\n' "$tag"
