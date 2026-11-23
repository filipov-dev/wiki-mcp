#!/usr/bin/env bash
# Релиз в публичном репозитории SourceCraft через SourceCraft REST API.
#
#   scripts/release/publish-release.sh <tag> --prepare [--dry-run]
#   scripts/release/publish-release.sh <tag> <assets-dir> [--dry-run]
#
# Архивов в релизе SourceCraft нет: у организации общая квота на вложения
# публичных релизов, её хватало на пару релизов. Архивы лежат в релизе на
# GitHub (github-release.sh), а здесь — тот же тег, заголовок, описание со
# ссылками на релиз GitHub и прямыми ссылками на архивы, и файл SHA256SUMS.
# Тег <tag> к этому моменту уже должен быть в публичном репозитории
# (его ставит sync-public.sh). Режимы:
#
#   --prepare      начало релиза в CI. Опубликованный релиз — выход 0 без изменений.
#                  Черновик от прошлого неудачного запуска удаляется и создаётся
#                  заново.
#   <assets-dir>   загружает в черновик файлы каталога (в CI — только SHA256SUMS),
#                  которых ещё нет среди ассетов, затем публикует релиз.
#                  Опубликованный релиз — выход 0. Если релиза нет, создаёт черновик.
#                  Если в каталоге есть SHA256SUMS, описание строится по нему
#                  (release-notes.sh --links): к этому моменту релиз на GitHub
#                  уже опубликован, и ссылки в описании рабочие.
#   --dry-run      изменяющие запросы не выполняются, а печатаются. GET-запросы
#                  выполняются, если задан PUBLIC_REPO_TOKEN; без токена считается,
#                  что релиза ещё нет.
#
# Переменные окружения:
#   PUBLIC_REPO_TOKEN  персональный токен SourceCraft с ролью maintainer в публичном
#                      репозитории (developer не может создавать релизы). Читается
#                      только из окружения и передаётся curl через файл заголовков
#                      с правами 600: в аргументах процессов, URL и логе его нет.
#   PUBLIC_REPO        <org>/<repo> публичного репозитория (по умолчанию
#                      filipov-dev/wiki-mcp).
#   GITHUB_REPO        <org>/<repo> копии на GitHub, куда ведут ссылки (по умолчанию
#                      filipov-dev/wiki-mcp).
#   GITHUB_API_BASE    задан (локальная заглушка в проверках) — не проверять, что
#                      релиз на GitHub опубликован.
#   RELEASE_API_BASE   адрес API (по умолчанию https://api.sourcecraft.tech).
#                      Для проверки можно указать локальную заглушку
#                      http://127.0.0.1:<порт>; другие адреса запрещены, чтобы токен
#                      не ушёл на чужой хост.
set +x
set -euo pipefail
umask 077

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }
usage() {
  log "usage: $0 <tag> --prepare [--dry-run]"
  log "       $0 <tag> <assets-dir> [--dry-run]"
  exit 2
}

[ $# -ge 2 ] || usage
TAG="$1"
shift
MODE=""
ASSETS_DIR=""
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --prepare) MODE=prepare; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -*) usage ;;
    *)
      [ -z "$ASSETS_DIR" ] || usage
      ASSETS_DIR="$1"
      shift
      ;;
  esac
done
if [ "$MODE" = prepare ]; then
  [ -z "$ASSETS_DIR" ] || usage
else
  [ -n "$ASSETS_DIR" ] || usage
  [ -d "$ASSETS_DIR" ] || die "каталог не найден: $ASSETS_DIR"
  MODE=upload
fi

if ! printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
  die "тег '$TAG' не похож на релизный (ожидается vX.Y.Z или vX.Y.Z-pre)"
fi

PUBLIC_REPO="${PUBLIC_REPO:-filipov-dev/wiki-mcp}"
printf '%s' "$PUBLIC_REPO" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
  || die "PUBLIC_REPO должен быть вида <org>/<repo>"
API_BASE="${RELEASE_API_BASE:-https://api.sourcecraft.tech}"
API_BASE="${API_BASE%/}"
case "$API_BASE" in
  https://api.sourcecraft.tech) CURL_PROTO="=https" ;;
  http://127.0.0.1:[0-9]* | http://localhost:[0-9]*) CURL_PROTO="=http" ;;
  *) die "RELEASE_API_BASE: допустимы https://api.sourcecraft.tech и локальная заглушка http://127.0.0.1:<порт>" ;;
esac
GITHUB_REPO="${GITHUB_REPO:-filipov-dev/wiki-mcp}"
printf '%s' "$GITHUB_REPO" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
  || die "GITHUB_REPO должен быть вида <org>/<repo>"
GITHUB_RELEASE_URL="https://github.com/$GITHUB_REPO/releases/tag/$TAG"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RELEASE_PATH="/repos/$PUBLIC_REPO/releases"
TAG_PATH="$RELEASE_PATH/tag/$TAG"

# --- Инструменты ---------------------------------------------------------------
if ! command -v jq >/dev/null 2>&1; then
  if [ "$(id -u)" = 0 ] && command -v apt-get >/dev/null 2>&1; then
    log "==> Устанавливаю jq"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends jq >/dev/null
  else
    die "нужен jq"
  fi
fi
command -v curl >/dev/null 2>&1 || die "нужен curl"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- Аутентификация --------------------------------------------------------------
# Заголовок пишется встроенным printf (не отдельным процессом) в файл 600 внутри
# каталога 700; curl читает его через -H @file. Токен не попадает ни в argv, ни в лог.
AUTH_ARGS=()
ONLINE=1
if [ -n "${PUBLIC_REPO_TOKEN:-}" ]; then
  printf 'Authorization: Bearer %s\n' "$PUBLIC_REPO_TOKEN" > "$WORK/auth-header"
  AUTH_ARGS=(-H "@$WORK/auth-header")
elif [ "$DRY_RUN" -eq 1 ]; then
  ONLINE=0
  log "==> --dry-run без PUBLIC_REPO_TOKEN: API не опрашивается, считаю, что релиза нет"
else
  die "не задан PUBLIC_REPO_TOKEN"
fi

# api <method> <path> <out-file> [доп. аргументы curl] -> печатает HTTP-код.
api() {
  local method="$1" path="$2" out="$3"
  shift 3
  local retry=()
  # Повторяем только чтение: повтор POST мог бы загрузить ассет дважды.
  # --retry-all-errors нужен, чтобы повторялся и обрыв соединения (код 7).
  [ "$method" = GET ] && retry=(--retry 5 --retry-delay 5 --retry-all-errors)
  curl --proto "$CURL_PROTO" -sS -X "$method" \
    --connect-timeout 20 --max-time 900 ${retry[@]+"${retry[@]}"} \
    -H 'Accept: application/json' ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} \
    -o "$out" -w '%{http_code}' "$@" "$API_BASE$path"
}

api_error() {
  local code="$1" body="$2" msg
  msg="$(jq -r '[.error_code, .message] | map(select(. != null and . != "")) | join(": ")' "$body" 2>/dev/null || true)"
  [ -n "$msg" ] || msg="$(head -c 500 "$body" 2>/dev/null || true)"
  printf 'HTTP %s %s' "$code" "$msg"
}

# Изменяющий запрос: в --dry-run только печатается. Тело JSON — в $2 (может быть пустым).
mutate() {
  local method="$1" path="$2" body="$3" expect="$4"
  shift 4
  if [ "$DRY_RUN" -eq 1 ]; then
    log "    DRY-RUN: $method $path${body:+ $body}${*:+ (multipart: $*)}"
    return 0
  fi
  local code args=()
  [ -z "$body" ] || args=(-H 'Content-Type: application/json' --data-binary "$body")
  code="$(api "$method" "$path" "$WORK/resp.json" ${args[@]+"${args[@]}"} "$@")" \
    || die "$method $path: запрос не выполнен"
  case " $expect " in
    *" $code "*) ;;
    *) die "$method $path: $(api_error "$code" "$WORK/resp.json")" ;;
  esac
}

# --- Состояние релиза ------------------------------------------------------------
# REL_STATUS: none | draft | published | discarded; ASSETS — имена ассетов по строке.
REL_STATUS=none
ASSETS=""
load_release() {
  if [ "$ONLINE" -eq 0 ]; then
    return 0
  fi
  local code
  code="$(api GET "$TAG_PATH" "$WORK/release.json")" || die "GET $TAG_PATH: запрос не выполнен"
  case "$code" in
    200)
      REL_STATUS="$(jq -r '.status // ""' "$WORK/release.json")"
      ASSETS="$(jq -r '.assets[]? | .name // empty' "$WORK/release.json")"
      case "$REL_STATUS" in
        draft | published | discarded) ;;
        *) die "неизвестный статус релиза $TAG: '$REL_STATUS'" ;;
      esac
      ;;
    404) REL_STATUS=none; ASSETS="" ;;
    *) die "GET $TAG_PATH: $(api_error "$code" "$WORK/release.json")" ;;
  esac
}

has_asset() { printf '%s\n' "$ASSETS" | grep -Fxq -- "$1"; }

create_draft() {
  local body
  body="$(jq -cn --arg tag "$TAG" --arg title "wiki-mcp $TAG" \
    --arg notes "Release $TAG. Binaries: $GITHUB_RELEASE_URL" \
    '{tag: $tag, title: $title, release_notes: $notes, publish: false}')"
  log "==> Создаю черновик релиза $TAG"
  mutate POST "$RELEASE_PATH" "$body" "200 201"
  REL_STATUS=draft
  ASSETS=""
}

log "==> Релиз $TAG в $PUBLIC_REPO ($API_BASE)"
load_release
log "    статус: $REL_STATUS"

case "$REL_STATUS" in
  published)
    log "==> Релиз $TAG уже опубликован, ничего не делаю"
    exit 0
    ;;
  discarded)
    die "релиз $TAG отменён (discarded); удалите его вручную, если нужен повторный выпуск"
    ;;
esac

# --- --prepare -------------------------------------------------------------------
if [ "$MODE" = prepare ]; then
  if [ "$REL_STATUS" = draft ]; then
    log "==> Удаляю черновик прошлого запуска (ассетов: $(printf '%s' "$ASSETS" | grep -c . || true))"
    mutate DELETE "$TAG_PATH" "" "200 204"
  fi
  create_draft
  exit 0
fi

# --- Загрузка ассетов ------------------------------------------------------------
# SHA256SUMS загружается последним, как в github-release.sh.
files=()
while IFS= read -r f; do
  files+=("$f")
done < <(find "$ASSETS_DIR" -mindepth 1 -maxdepth 1 -type f ! -name '.*' -exec basename {} \; \
  | LC_ALL=C sort | awk '$0 == "SHA256SUMS" { last = 1; next } { print } END { if (last) print "SHA256SUMS" }')
[ ${#files[@]} -gt 0 ] || die "в $ASSETS_DIR нет файлов"

sums=""
[ ! -f "$ASSETS_DIR/SHA256SUMS" ] || sums="$ASSETS_DIR/SHA256SUMS"

if [ "$REL_STATUS" = none ]; then
  create_draft
fi

for name in "${files[@]}"; do
  # Имя уходит в multipart-поле curl -F: запятые, точки с запятой и кавычки там опасны.
  printf '%s' "$name" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._+-]*$' \
    || die "недопустимое имя ассета: $name"
  if has_asset "$name"; then
    log "    $name уже загружен"
    continue
  fi
  case "$name" in
    *.tar.gz) mime=application/gzip ;;
    *.zip) mime=application/zip ;;
    *) mime=text/plain ;;
  esac
  size="$(wc -c < "$ASSETS_DIR/$name" | tr -d ' ')"
  log "==> Загружаю $name ($size байт)"
  mutate POST "$TAG_PATH/attachments" "" "200 201" \
    -F "name=$name" -F "file=@$ASSETS_DIR/$name;type=$mime"
  if [ "$DRY_RUN" -eq 0 ]; then
    got="$(jq -r '.name // ""' "$WORK/resp.json")"
    [ "$got" = "$name" ] || die "после загрузки $name API вернул ассет '$got'"
    link="$(jq -r '.link // ""' "$WORK/resp.json")"
    [ -z "$link" ] || log "    ссылка: $link"
  fi
  ASSETS="$(printf '%s\n%s' "$ASSETS" "$name")"
done

# --- Публикация --------------------------------------------------------------------
load_release_after_upload() {
  if [ "$DRY_RUN" -eq 0 ]; then
    load_release
    [ "$REL_STATUS" = draft ] || die "после загрузки релиз в статусе '$REL_STATUS', ожидался draft"
  fi
}
load_release_after_upload

if [ -n "$sums" ]; then
  notes="$(bash "$ROOT/scripts/release/release-notes.sh" "$TAG" "$sums" --links "$GITHUB_RELEASE_URL")"
else
  notes="Prebuilt \`wiki-mcp\` $TAG binaries: $GITHUB_RELEASE_URL"
fi

# Ссылки в описании ведут на релиз GitHub: он должен быть уже опубликован.
# Запрос без токена: релиз публичный, а токен SourceCraft на GitHub не нужен.
if [ "$DRY_RUN" -eq 0 ] && [ -z "${GITHUB_API_BASE:-}" ]; then
  code="$(curl --proto '=https' -sS --retry 5 --retry-delay 5 --retry-all-errors --connect-timeout 20 --max-time 60 \
    -H 'Accept: application/vnd.github+json' -o "$WORK/gh-release.json" -w '%{http_code}' \
    "https://api.github.com/repos/$GITHUB_REPO/releases/tags/$TAG")" || die "GET релиза $TAG на GitHub: запрос не выполнен"
  [ "$code" = 200 ] && [ "$(jq -r '.draft' "$WORK/gh-release.json")" = false ] \
    || die "релиз $TAG на GitHub не опубликован (HTTP $code): сначала github-release.sh"
fi

log "==> Описание релиза"
body="$(jq -cn --arg title "wiki-mcp $TAG" --arg notes "$notes" '{title: $title, release_notes: $notes}')"
mutate PATCH "$TAG_PATH" "$body" "200"

log "==> Публикую релиз $TAG"
mutate POST "$TAG_PATH/publish" "" "200 201"
if [ "$DRY_RUN" -eq 0 ]; then
  status="$(jq -r '.status // ""' "$WORK/resp.json")"
  [ "$status" = published ] || die "после publish статус '$status'"
  log "==> Опубликовано. Ассеты:"
  jq -r '.assets[]? | "    \(.name)  \(.link // "")"' "$WORK/resp.json" >&2
fi
