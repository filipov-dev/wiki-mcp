#!/usr/bin/env bash
# Релиз с бинарниками на GitHub (копия публичного репозитория) через REST API.
#
#   scripts/release/github-release.sh <tag> --prepare [--dry-run]
#   scripts/release/github-release.sh <tag> <assets-dir> [--no-publish] [--dry-run]
#
# Бинарники релизов лежат на GitHub: у организации в SourceCraft общая квота на
# вложения публичных релизов, её хватало на пару релизов. Релиз в SourceCraft
# (publish-release.sh) остаётся, но без архивов: в его описании ссылки сюда.
# Тег к этому моменту уже должен быть на GitHub (его пушит sync-github.sh):
# релиз создаётся на существующем теге и не ставит своего.
#
# Режимы — как у publish-release.sh:
#   --prepare      начало релиза в CI. Опубликованный релиз — выход 0 без изменений.
#                  Черновики этого тега от прошлых запусков удаляются, создаётся
#                  один новый: суммы в SHA256SUMS приходят из сборок текущего
#                  запуска и должны описывать именно загруженные ими файлы.
#                  Выход — когда список релизов GitHub показывает только его.
#   <assets-dir>   загружает в черновик файлы каталога, которых ещё нет среди
#                  ассетов, затем публикует релиз. Опубликованный релиз — выход 0.
#                  Если черновика нет, создаёт его. Если в каталоге есть SHA256SUMS,
#                  перед публикацией проверяет, что все перечисленные в нём файлы
#                  загружены, и вставляет суммы в описание (release-notes.sh).
#   --no-publish   только загрузка (задачи сборки в CI). Черновик должен уже
#                  существовать; ассет с тем же именем — ошибка: значит, задачу
#                  перезапустили отдельно, и её сумма разойдётся с файлом в релизе.
#   --dry-run      изменяющие запросы не выполняются, а печатаются. GET-запросы
#                  выполняются, если задан GITHUB_RELEASE_TOKEN; без токена
#                  считается, что релиза ещё нет.
#
# Переменные окружения:
#   GITHUB_RELEASE_TOKEN  fine-grained токен GitHub с правом Contents: read and write
#                         на репозиторий. Читается только из окружения и передаётся
#                         curl через файл заголовков 600: в argv, URL и логе его нет.
#   GITHUB_REPO           <org>/<repo> на GitHub (по умолчанию filipov-dev/wiki-mcp).
#   GITHUB_MAKE_LATEST    true (по умолчанию) или false: перенос старых релизов
#                         не должен делать их последними.
#   GITHUB_API_BASE       https://api.github.com (по умолчанию) или локальная заглушка
#   GITHUB_UPLOADS_BASE   https://uploads.github.com (по умолчанию) или локальная заглушка
#                         http://127.0.0.1:<порт>; другие адреса запрещены, чтобы
#                         токен не ушёл на чужой хост.
set +x
set -euo pipefail
umask 077

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }
usage() {
  log "usage: $0 <tag> --prepare [--dry-run]"
  log "       $0 <tag> <assets-dir> [--no-publish] [--dry-run]"
  exit 2
}

[ $# -ge 2 ] || usage
TAG="$1"
shift
MODE=""
ASSETS_DIR=""
NO_PUBLISH=0
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --prepare) MODE=prepare; shift ;;
    --no-publish) NO_PUBLISH=1; shift ;;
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
  [ -z "$ASSETS_DIR" ] && [ "$NO_PUBLISH" -eq 0 ] || usage
else
  [ -n "$ASSETS_DIR" ] || usage
  [ -d "$ASSETS_DIR" ] || die "каталог не найден: $ASSETS_DIR"
  MODE=upload
fi

if ! printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
  die "тег '$TAG' не похож на релизный (ожидается vX.Y.Z или vX.Y.Z-pre)"
fi
PRERELEASE=false
case "$TAG" in *-*) PRERELEASE=true ;; esac

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
GITHUB_REPO="${GITHUB_REPO:-filipov-dev/wiki-mcp}"
printf '%s' "$GITHUB_REPO" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
  || die "GITHUB_REPO должен быть вида <org>/<repo>"
MAKE_LATEST="${GITHUB_MAKE_LATEST:-true}"
case "$MAKE_LATEST" in true | false) ;; *) die "GITHUB_MAKE_LATEST: true или false" ;; esac
[ "$PRERELEASE" = false ] || MAKE_LATEST=false

check_base() {
  case "$2" in
    "$3") printf '=https' ;;
    http://127.0.0.1:[0-9]* | http://localhost:[0-9]*) printf '=http' ;;
    *) die "$1: допустимы $3 и локальная заглушка http://127.0.0.1:<порт>" ;;
  esac
}
API_BASE="${GITHUB_API_BASE:-https://api.github.com}"
API_BASE="${API_BASE%/}"
API_PROTO="$(check_base GITHUB_API_BASE "$API_BASE" https://api.github.com)"
UPLOADS_BASE="${GITHUB_UPLOADS_BASE:-https://uploads.github.com}"
UPLOADS_BASE="${UPLOADS_BASE%/}"
UPLOADS_PROTO="$(check_base GITHUB_UPLOADS_BASE "$UPLOADS_BASE" https://uploads.github.com)"
REPO_PATH="/repos/$GITHUB_REPO"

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
ONLINE=1
if [ -n "${GITHUB_RELEASE_TOKEN:-}" ]; then
  printf 'Authorization: Bearer %s\n' "$GITHUB_RELEASE_TOKEN" > "$WORK/auth-header"
elif [ "$DRY_RUN" -eq 1 ]; then
  ONLINE=0
  : > "$WORK/auth-header"
  log "==> --dry-run без GITHUB_RELEASE_TOKEN: API не опрашивается, считаю, что релиза нет"
else
  die "не задан GITHUB_RELEASE_TOKEN"
fi

# gh_curl <proto> <method> <url> <out-file> [доп. аргументы curl] -> печатает HTTP-код.
gh_curl() {
  local proto="$1" method="$2" url="$3" out="$4"
  shift 4
  local retry=()
  # Повторяем только чтение: повтор POST мог бы создать второй релиз или ассет.
  [ "$method" = GET ] && retry=(--retry 5 --retry-delay 5 --retry-all-errors)
  curl --proto "$proto" -sS -X "$method" \
    --connect-timeout 20 --max-time 900 ${retry[@]+"${retry[@]}"} \
    -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
    -H "@$WORK/auth-header" -o "$out" -w '%{http_code}' "$@" "$url"
}

api_error() {
  local code="$1" body="$2" msg
  msg="$(jq -r '[.message, (.errors // [] | map(.code // .message // empty) | join(", "))] | map(select(. != null and . != "")) | join(": ")' "$body" 2>/dev/null || true)"
  [ -n "$msg" ] || msg="$(head -c 500 "$body" 2>/dev/null || true)"
  printf 'HTTP %s %s' "$code" "$msg"
}

# Изменяющий запрос к API: в --dry-run только печатается.
mutate() {
  local method="$1" path="$2" body="$3" expect="$4"
  if [ "$DRY_RUN" -eq 1 ]; then
    log "    DRY-RUN: $method $path${body:+ $body}"
    return 0
  fi
  local code args=()
  [ -z "$body" ] || args=(-H 'Content-Type: application/json' --data-binary "$body")
  code="$(gh_curl "$API_PROTO" "$method" "$API_BASE$path" "$WORK/resp.json" ${args[@]+"${args[@]}"})" \
    || die "$method $path: запрос не выполнен"
  case " $expect " in
    *" $code "*) ;;
    *) die "$method $path: $(api_error "$code" "$WORK/resp.json")" ;;
  esac
}

# --- Состояние релиза ------------------------------------------------------------
# Черновик не виден по /releases/tags/<tag>, поэтому релизы тега ищутся в списке
# (черновики в нём видны только с правом записи). PUBLISHED_ID — опубликованный
# релиз тега, DRAFT_IDS — его черновики, ASSETS — имена ассетов черновика WANT_ID
# (если он задан и есть в списке) или первого черновика.
PUBLISHED_ID=""
DRAFT_IDS=""
ASSETS=""
WANT_ID=""
load_releases() {
  PUBLISHED_ID=""
  DRAFT_IDS=""
  ASSETS=""
  [ "$ONLINE" -eq 1 ] || return 0
  local code page=1
  : > "$WORK/tag-releases.json"
  while :; do
    code="$(gh_curl "$API_PROTO" GET "$API_BASE$REPO_PATH/releases?per_page=100&page=$page" "$WORK/page.json")" \
      || die "GET $REPO_PATH/releases: запрос не выполнен"
    [ "$code" = 200 ] || die "GET $REPO_PATH/releases: $(api_error "$code" "$WORK/page.json")"
    jq -c --arg t "$TAG" '.[] | select(.tag_name == $t) | {id, draft, assets: [.assets[]?.name]}' \
      "$WORK/page.json" >> "$WORK/tag-releases.json"
    [ "$(jq 'length' "$WORK/page.json")" -eq 100 ] || break
    page=$((page + 1))
  done
  PUBLISHED_ID="$(jq -r 'select(.draft == false) | .id' "$WORK/tag-releases.json" | head -n1)"
  DRAFT_IDS="$(jq -r 'select(.draft == true) | .id' "$WORK/tag-releases.json")"
  if [ -n "$DRAFT_IDS" ]; then
    local pick
    pick="$(draft_id)"
    if [ -n "$WANT_ID" ] && printf '%s\n' "$DRAFT_IDS" | grep -Fxq -- "$WANT_ID"; then
      pick="$WANT_ID"
    fi
    ASSETS="$(jq -r --argjson id "$pick" 'select(.id == $id) | .assets[]' "$WORK/tag-releases.json")"
  fi
}

has_asset() { printf '%s\n' "$ASSETS" | grep -Fxq -- "$1"; }
draft_id() { printf '%s\n' "$DRAFT_IDS" | head -n1; }

# Список релизов GitHub обновляется с задержкой: только что созданный черновик,
# удалённый черновик и загруженный ассет появляются (исчезают) в нём не сразу.
# Без ожидания следующий шаг не видит черновик и создаёт второй. wait_draft ждёт,
# пока у тега останется ровно один черновик — WANT_ID — и в нём будут все
# ассеты из аргументов.
wait_draft() {
  [ "$DRY_RUN" -eq 0 ] && [ "$ONLINE" -eq 1 ] || return 0
  local try name ok
  for try in 1 2 3 4 5 6 7 8 9 10; do
    load_releases
    [ -z "$PUBLISHED_ID" ] || die "релиз $TAG опубликован во время работы скрипта"
    ok=0
    if [ "$(printf '%s' "$DRAFT_IDS" | tr '\n' ' ')" = "$WANT_ID" ]; then
      ok=1
      for name in "$@"; do
        has_asset "$name" || { ok=0; break; }
      done
    fi
    [ "$ok" -eq 0 ] || return 0
    log "    жду, пока список релизов GitHub покажет черновик $WANT_ID (попытка $try)"
    sleep 3
  done
  die "в списке релизов GitHub у тега $TAG должен быть один черновик $WANT_ID${1:+ со всеми ассетами}, а там: ${DRAFT_IDS:-ни одного}"
}

create_draft() {
  local body
  body="$(jq -cn --arg tag "$TAG" --arg name "wiki-mcp $TAG" --argjson pre "$PRERELEASE" \
    --arg notes "Release $TAG. Binaries are being uploaded." \
    '{tag_name: $tag, name: $name, body: $notes, draft: true, prerelease: $pre}')"
  log "==> Создаю черновик релиза $TAG"
  mutate POST "$REPO_PATH/releases" "$body" "201"
  if [ "$DRY_RUN" -eq 1 ]; then
    DRAFT_IDS=0
  else
    DRAFT_IDS="$(jq -r '.id // empty' "$WORK/resp.json")"
    printf '%s' "$DRAFT_IDS" | grep -Eq '^[0-9]+$' || die "API не вернул id черновика"
    [ "$(jq -r '.tag_name' "$WORK/resp.json")" = "$TAG" ] || die "черновик создан не на теге $TAG"
  fi
  ASSETS=""
}

log "==> Релиз $TAG в github.com/$GITHUB_REPO ($API_BASE)"
load_releases
if [ -n "$PUBLISHED_ID" ]; then
  log "==> Релиз $TAG уже опубликован, ничего не делаю"
  exit 0
fi
log "    черновиков: $(printf '%s' "$DRAFT_IDS" | grep -c . || true)"

# --- --prepare -------------------------------------------------------------------
if [ "$MODE" = prepare ]; then
  if [ "$ONLINE" -eq 1 ]; then
    # Релиз ставится на тег из sync-github.sh: без тега GitHub создал бы свой
    # на ветке по умолчанию, и релиз разошёлся бы с SourceCraft.
    code="$(gh_curl "$API_PROTO" GET "$API_BASE$REPO_PATH/git/ref/tags/$TAG" "$WORK/ref.json")" \
      || die "GET тега $TAG: запрос не выполнен"
    [ "$code" = 200 ] || die "тега $TAG нет на GitHub ($(api_error "$code" "$WORK/ref.json")): его пушит sync-github.sh"
  fi
  for id in $DRAFT_IDS; do
    log "==> Удаляю черновик прошлого запуска (id $id)"
    mutate DELETE "$REPO_PATH/releases/$id" "" "204"
  done
  create_draft
  WANT_ID="$DRAFT_IDS"
  wait_draft
  exit 0
fi

# --- Загрузка ассетов ------------------------------------------------------------
# SHA256SUMS загружается последним: к этому моменту все архивы уже в релизе.
files=()
while IFS= read -r f; do
  files+=("$f")
done < <(find "$ASSETS_DIR" -mindepth 1 -maxdepth 1 -type f ! -name '.*' -exec basename {} \; \
  | LC_ALL=C sort | awk '$0 == "SHA256SUMS" { last = 1; next } { print } END { if (last) print "SHA256SUMS" }')
[ ${#files[@]} -gt 0 ] || die "в $ASSETS_DIR нет файлов"

# Проверка SHA256SUMS до любых загрузок: каждый архив из списка либо уже
# в черновике, либо лежит в каталоге. Иначе черновик не трогаем.
SUMS_FILE=""
if [ "$NO_PUBLISH" -eq 0 ] && [ -f "$ASSETS_DIR/SHA256SUMS" ]; then
  SUMS_FILE="$ASSETS_DIR/SHA256SUMS"
  # Архивы других задач могли появиться в списке релизов ещё не все (см.
  # wait_draft): прежде чем считать их пропавшими, список перечитывается.
  for try in 1 2 3 4 5 6 7 8 9 10; do
    missing=()
    while read -r sum file; do
      printf '%s' "$sum" | grep -Eq '^[0-9a-f]{64}$' || die "SHA256SUMS: неверная строка для $file"
      has_asset "$file" || [ -f "$ASSETS_DIR/$file" ] || missing+=("$file")
    done < "$SUMS_FILE"
    [ ${#missing[@]} -gt 0 ] && [ -n "$DRAFT_IDS" ] && [ "$DRY_RUN" -eq 0 ] && [ "$try" -lt 10 ] || break
    log "    жду, пока список релизов GitHub покажет ${missing[*]} (попытка $try)"
    sleep 3
    load_releases
    [ -z "$PUBLISHED_ID" ] || die "релиз $TAG опубликован во время работы скрипта"
  done
  [ ${#missing[@]} -eq 0 ] || die "в релизе нет ассетов из SHA256SUMS: ${missing[*]}"
fi

if [ -z "$DRAFT_IDS" ]; then
  [ "$NO_PUBLISH" -eq 0 ] || die "черновика $TAG нет: его создаёт шаг --prepare"
  create_draft
  WANT_ID="$DRAFT_IDS"
  wait_draft
elif [ "$(printf '%s\n' "$DRAFT_IDS" | grep -c .)" -gt 1 ]; then
  # Иначе задачи сборки могут разложить архивы по разным черновикам.
  die "у тега $TAG несколько черновиков ($(printf '%s' "$DRAFT_IDS" | tr '\n' ' ')): перезапустите workflow, --prepare оставит один"
fi
ID="$(draft_id)"
WANT_ID="$ID"

for name in "${files[@]}"; do
  # Имя уходит в query string загрузки: только безопасные символы.
  printf '%s' "$name" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._+-]*$' \
    || die "недопустимое имя ассета: $name"
  if has_asset "$name"; then
    if [ "$NO_PUBLISH" -eq 1 ]; then
      die "ассет $name уже есть в черновике: перезапустите весь workflow, --prepare пересоздаст черновик"
    fi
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
  path="$REPO_PATH/releases/$ID/assets?name=$name"
  if [ "$DRY_RUN" -eq 1 ]; then
    log "    DRY-RUN: POST $UPLOADS_BASE$path ($mime)"
  else
    code="$(gh_curl "$UPLOADS_PROTO" POST "$UPLOADS_BASE$path" "$WORK/resp.json" \
      -H "Content-Type: $mime" --data-binary "@$ASSETS_DIR/$name")" \
      || die "POST $path: запрос не выполнен"
    [ "$code" = 201 ] || die "POST $path: $(api_error "$code" "$WORK/resp.json")"
    got="$(jq -r '.name // ""' "$WORK/resp.json")"
    [ "$got" = "$name" ] || die "после загрузки $name API вернул ассет '$got'"
    [ "$(jq -r '.size // 0' "$WORK/resp.json")" = "$size" ] || die "размер $name на GitHub не совпадает с файлом"
  fi
  ASSETS="$(printf '%s\n%s' "$ASSETS" "$name")"
done

if [ "$NO_PUBLISH" -eq 1 ]; then
  log "==> Загрузка завершена, публикация — в отдельной задаче"
  exit 0
fi

# --- Публикация --------------------------------------------------------------------
# Черновик не должен смениться за время загрузки, а только что загруженные
# ассеты должны быть видны в списке до проверки по SHA256SUMS.
wait_draft "${files[@]}"
if [ -n "$SUMS_FILE" ]; then
  missing=()
  while read -r _ file; do
    has_asset "$file" || missing+=("$file")
  done < "$SUMS_FILE"
  [ ${#missing[@]} -eq 0 ] || die "после загрузки в релизе нет ассетов из SHA256SUMS: ${missing[*]}"
  notes="$(bash "$ROOT/scripts/release/release-notes.sh" "$TAG" "$SUMS_FILE")"
else
  notes="Prebuilt \`wiki-mcp\` $TAG binaries."
fi

log "==> Публикую релиз $TAG (latest: $MAKE_LATEST)"
body="$(jq -cn --arg name "wiki-mcp $TAG" --arg notes "$notes" --arg latest "$MAKE_LATEST" \
  '{name: $name, body: $notes, draft: false, make_latest: $latest}')"
mutate PATCH "$REPO_PATH/releases/$ID" "$body" "200"
if [ "$DRY_RUN" -eq 0 ]; then
  [ "$(jq -r '.draft' "$WORK/resp.json")" = false ] || die "после публикации релиз всё ещё черновик"
  [ "$(jq -r '.tag_name' "$WORK/resp.json")" = "$TAG" ] || die "опубликованный релиз не на теге $TAG"
  log "==> Опубликовано: $(jq -r '.html_url // ""' "$WORK/resp.json")"
  jq -r '.assets[]? | "    \(.name)  \(.browser_download_url // "")"' "$WORK/resp.json" >&2
fi
