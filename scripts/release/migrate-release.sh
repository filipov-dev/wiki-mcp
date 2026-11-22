#!/usr/bin/env bash
# Перенос архивов старого релиза из SourceCraft на GitHub.
#
#   scripts/release/migrate-release.sh <tag> [--assets-out <file>] [--dry-run]
#
# Квота организации на вложения публичных релизов SourceCraft кончилась, новые
# релизы кладут архивы на GitHub (github-release.sh). Этот скрипт переносит туда
# архивы релизов, выпущенных раньше, и освобождает квоту. Запускается вручную,
# по одному тегу, от старых релизов к новым; тег на GitHub к этому моменту уже
# есть (sync-github.sh переносит все теги при первом релизе).
#
#   1. Релиз <tag> в SourceCraft должен быть опубликован. Его ассеты (кроме
#      «Source code») скачиваются по постоянным адресам сайта и сверяются с его
#      SHA256SUMS: каждый файл из списка на месте и совпадает, лишних архивов нет.
#   2. Релиз на GitHub: черновик, загрузка, публикация (github-release.sh,
#      GITHUB_MAKE_LATEST=false — старый релиз не становится последним). Затем
#      каждый файл скачивается с GitHub без токена и сверяется с SHA256SUMS.
#   3. Релиз в SourceCraft пересоздаётся на том же теге: API не умеет удалять
#      отдельное вложение. Релиз удаляется, проверяется, что тег остался, затем
#      publish-release.sh создаёт его заново с описанием-ссылками и SHA256SUMS.
#   4. --assets-out <file>: строки "<имя> <sha256 или -> <адрес на GitHub>" для
#      трёх архивов macOS и Linux и SHA256SUMS — вход update-installer.sh, чтобы
#      строки этого тега в install.sh вели на GitHub.
#
# Повторный запуск безопасен: если релиз на GitHub уже опубликован, шаг 2 только
# сверяет файлы; если в SourceCraft уже нет архивов (только SHA256SUMS), шаг 3
# пропускается, а SHA256SUMS для сверки берётся с GitHub.
#
# --dry-run: только шаг 1 и печать того, что было бы сделано.
#
# Переменные окружения:
#   PUBLIC_REPO_TOKEN     токен SourceCraft с ролью maintainer в публичном репозитории
#   GITHUB_RELEASE_TOKEN  fine-grained токен GitHub (Contents: read and write)
#   PUBLIC_REPO           <org>/<repo> в SourceCraft (по умолчанию filipov-dev/wiki-mcp)
#   GITHUB_REPO           <org>/<repo> на GitHub (по умолчанию filipov-dev/wiki-mcp)
# Оба токена читаются только из окружения: curl получает их через файл
# заголовков 600, дочерние скрипты — через окружение.
set +x
set -euo pipefail
umask 077

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }
usage() { log "usage: $0 <tag> [--assets-out <file>] [--dry-run]"; exit 2; }

[ $# -ge 1 ] || usage
TAG="$1"
shift
ASSETS_OUT=""
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --assets-out) [ $# -ge 2 ] || usage; ASSETS_OUT="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) usage ;;
  esac
done
printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' || die "тег '$TAG' не похож на релизный (vX.Y.Z)"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PUBLIC_REPO="${PUBLIC_REPO:-filipov-dev/wiki-mcp}"
GITHUB_REPO="${GITHUB_REPO:-filipov-dev/wiki-mcp}"
for r in "$PUBLIC_REPO" "$GITHUB_REPO"; do
  printf '%s' "$r" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' || die "репозиторий должен быть вида <org>/<repo>: $r"
done
[ -n "${PUBLIC_REPO_TOKEN:-}" ] || die "нужен PUBLIC_REPO_TOKEN"
[ -n "${GITHUB_RELEASE_TOKEN:-}" ] || [ "$DRY_RUN" -eq 1 ] || die "нужен GITHUB_RELEASE_TOKEN"
for tool in jq curl git; do command -v "$tool" >/dev/null 2>&1 || die "нужен $tool"; done
if command -v sha256sum >/dev/null 2>&1; then
  sha256_file() { sha256sum "$1" | awk '{ print $1 }'; }
else
  sha256_file() { shasum -a 256 "$1" | awk '{ print $1 }'; }
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
printf 'Authorization: Bearer %s\n' "$PUBLIC_REPO_TOKEN" > "$WORK/sc-auth"
RETRY_ARGS=(--retry 5 --retry-delay 5 --retry-all-errors)
SC_API="https://api.sourcecraft.tech/repos/$PUBLIC_REPO/releases"
GH_DOWNLOAD="https://github.com/$GITHUB_REPO/releases/download/$TAG"

sc_get() {
  curl --proto '=https' -sS "${RETRY_ARGS[@]}" --connect-timeout 20 --max-time 120 \
    -H 'Accept: application/json' -H "@$WORK/sc-auth" -o "$2" -w '%{http_code}' "$SC_API$1"
}
fetch_anon() {
  curl --proto '=https' --proto-redir '=https' -fsSL "${RETRY_ARGS[@]}" \
    --connect-timeout 20 --max-time 900 -o "$2" "$1"
}
# check_sums <каталог> <SHA256SUMS>: каждый файл из списка есть и совпадает.
check_sums() {
  local dir="$1" sums="$2" sum file actual
  while read -r sum file; do
    file="${file#\*}"
    [ -f "$dir/$file" ] || die "$file из SHA256SUMS не найден"
    actual="$(sha256_file "$dir/$file")"
    [ "$actual" = "$sum" ] || die "$file: SHA-256 $actual, а в SHA256SUMS $sum"
    log "    $file: ok"
  done < "$sums"
}

# --- Постоянные адреса ассетов сайта SourceCraft ----------------------------------
# У API нет скачивания вложений релиза. Страница релизов сайта скачивает их по
# адресу https://sourcecraft.dev/api/attachments/<числовой id> (без входа для
# публичного репозитория, 302 на хранилище объектов). Числовой id есть только во
# внутреннем API сайта (gateway/root/api): анонимный POST с CSRF-токеном из
# cookie. Он не документирован, поэтому ответы проверяются строго, UUID вложений
# сверяются с публичным API, а файлы — с SHA256SUMS.
WEB_BASE="https://sourcecraft.dev"
web_curl() {
  curl --proto '=https' --proto-redir '=https' -fsS "${RETRY_ARGS[@]}" \
    --connect-timeout 20 --max-time 120 "$@"
}
# resolve_web_links <release.json из публичного API> <out.json>
resolve_web_links() {
  local api_json="$1" out="$2" jar="$WORK/web-cookies" csrf repo_id
  local org="${PUBLIC_REPO%%/*}" repo="${PUBLIC_REPO#*/}"
  web_curl -c "$jar" -o /dev/null "$WEB_BASE/$PUBLIC_REPO/releases" \
    || die "страница релизов $PUBLIC_REPO недоступна"
  csrf="$(awk '$6 == "CSRF-TOKEN" { print $7 }' "$jar" | tail -n1 | sed 's/%3[Aa]/:/g')"
  printf '%s' "$csrf" | grep -Eq '^[0-9A-Za-z]+:[0-9]+$' \
    || die "сайт не выдал CSRF-TOKEN в ожидаемом виде: внутренний API сайта изменился"
  gateway() {
    web_curl -b "$jar" -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' \
      -H 'Accept: application/json' -X POST --data "$2" -o "$3" "$WEB_BASE/gateway/root/api/$1"
  }
  gateway getRepo "$(jq -cn --arg o "$org" --arg r "$repo" '{fullSlug: {orgSlug: $o, repoSlug: $r}}')" \
    "$WORK/web-repo.json" || die "getRepo сайта не ответил: внутренний API сайта изменился"
  repo_id="$(jq -r '.id // empty' "$WORK/web-repo.json")"
  printf '%s' "$repo_id" | grep -Eq '^[0-9]+$' || die "getRepo сайта вернул неожиданный id '$repo_id'"
  gateway listReleases \
    "$(jq -cn --arg id "$repo_id" '{repoId: $id, pageSize: "100", sortBy: [{column: "released_at", direction: "DESC"}]}')" \
    "$WORK/web-releases.json" || die "listReleases сайта не ответил: внутренний API сайта изменился"
  jq -e --arg t "$TAG" --arg base "$WEB_BASE/api/attachments/" --slurpfile api "$api_json" '
    ($api[0].assets // [] | map(select(.attachment.id != null) | {key: .name, value: .attachment.id}) | from_entries) as $uuids
    | [.releases[]? | select(.tag == $t)]
    | if length != 1 then error("релиз не найден") else .[0] end
    | [.assets[]?
       | select(.attachment.id? and (.attachment.id | test("^[0-9]+$")))
       | if $uuids[.name] != .attachment.uuid then error("UUID вложения \(.name) не совпадает с API") else . end
       | {name: .name, link: ($base + .attachment.id)}]
    | if length == ($uuids | length) then . else error("набор ассетов не совпадает с API") end
  ' "$WORK/web-releases.json" > "$out" 2> "$WORK/jq-err" \
    || die "ответ сайта по релизу $TAG не сходится с публичным API: $(head -c 300 "$WORK/jq-err")"
}

# --- 1. Релиз в SourceCraft ---------------------------------------------------------
log "==> $TAG: релиз в SourceCraft ($PUBLIC_REPO)"
code="$(sc_get "/tag/$TAG" "$WORK/sc.json")" || die "GET релиза $TAG: запрос не выполнен"
[ "$code" = 200 ] || die "GET релиза $TAG в SourceCraft: HTTP $code"
[ "$(jq -r .status "$WORK/sc.json")" = published ] || die "релиз $TAG в SourceCraft не опубликован"
jq -r '.assets[]? | select(.attachment.id != null) | .name' "$WORK/sc.json" > "$WORK/sc-assets"
log "    ассеты: $(tr '\n' ' ' < "$WORK/sc-assets")"
while read -r name; do
  printf '%s' "$name" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._+-]*$' || die "недопустимое имя ассета: $name"
done < "$WORK/sc-assets"
SC_HAS_ARCHIVES=0
grep -vqx SHA256SUMS "$WORK/sc-assets" && SC_HAS_ARCHIVES=1

mkdir -p "$WORK/files"
if [ "$SC_HAS_ARCHIVES" -eq 1 ]; then
  grep -qx SHA256SUMS "$WORK/sc-assets" || die "в релизе $TAG нет SHA256SUMS: сверять не с чем"
  resolve_web_links "$WORK/sc.json" "$WORK/links.json"
  log "==> Скачиваю ассеты из SourceCraft"
  while read -r name link; do
    fetch_anon "$link" "$WORK/files/$name" || die "$name не скачивается: $link"
  done < <(jq -r '.[] | "\(.name) \(.link)"' "$WORK/links.json")
  # Лишний архив без суммы не переносится молча.
  while read -r name; do
    [ "$name" = SHA256SUMS ] && continue
    awk -v n="$name" '{ f = $2; sub(/^\*/, "", f) } f == n { found = 1 } END { exit !found }' "$WORK/files/SHA256SUMS" \
      || die "архива $name нет в SHA256SUMS"
  done < "$WORK/sc-assets"
  check_sums "$WORK/files" "$WORK/files/SHA256SUMS"
else
  log "    архивов в SourceCraft уже нет, SHA256SUMS беру с GitHub"
  [ "$DRY_RUN" -eq 0 ] || { log "==> --dry-run: релиз уже перенесён"; exit 0; }
  fetch_anon "$GH_DOWNLOAD/SHA256SUMS" "$WORK/files/SHA256SUMS" \
    || die "SHA256SUMS релиза $TAG нет ни в SourceCraft с архивами, ни на GitHub"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  log "==> --dry-run: перенёс бы на GitHub: $(find "$WORK/files" -type f -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ')"
  log "==> --dry-run: затем пересоздал бы релиз $TAG в SourceCraft без архивов"
  exit 0
fi

# --- 2. Релиз на GitHub ---------------------------------------------------------------
if [ "$SC_HAS_ARCHIVES" -eq 1 ]; then
  export GITHUB_MAKE_LATEST=false GITHUB_REPO
  bash "$ROOT/scripts/release/github-release.sh" "$TAG" --prepare
  bash "$ROOT/scripts/release/github-release.sh" "$TAG" "$WORK/files"
fi
log "==> Сверяю файлы, скачанные с GitHub без токена"
mkdir -p "$WORK/gh"
while read -r _ file; do
  file="${file#\*}"
  fetch_anon "$GH_DOWNLOAD/$file" "$WORK/gh/$file" || die "$file не скачивается с GitHub: $GH_DOWNLOAD/$file"
done < "$WORK/files/SHA256SUMS"
check_sums "$WORK/gh" "$WORK/files/SHA256SUMS"

# --- 3. Релиз в SourceCraft без архивов ---------------------------------------------
if [ "$SC_HAS_ARCHIVES" -eq 1 ]; then
  log "==> Пересоздаю релиз $TAG в SourceCraft без архивов"
  code="$(curl --proto '=https' -sS -X DELETE --connect-timeout 20 --max-time 120 \
    -H 'Accept: application/json' -H "@$WORK/sc-auth" -o "$WORK/del.json" -w '%{http_code}' "$SC_API/tag/$TAG")" \
    || die "DELETE релиза $TAG: запрос не выполнен"
  case "$code" in 200 | 204) ;; *) die "DELETE релиза $TAG: HTTP $code $(head -c 300 "$WORK/del.json")" ;; esac
  # Без тега релиз не пересоздать: тогда стоп, архивы уже на GitHub.
  git -c credential.helper= ls-remote --tags "https://git.sourcecraft.dev/$PUBLIC_REPO.git" "refs/tags/$TAG" > "$WORK/tag" \
    || die "не удалось прочитать теги $PUBLIC_REPO"
  [ -s "$WORK/tag" ] || die "после удаления релиза тега $TAG в $PUBLIC_REPO нет: пересоздать релиз нельзя"
  mkdir -p "$WORK/sc-new"
  cp "$WORK/files/SHA256SUMS" "$WORK/sc-new/"
  bash "$ROOT/scripts/release/publish-release.sh" "$TAG" --prepare
  bash "$ROOT/scripts/release/publish-release.sh" "$TAG" "$WORK/sc-new"
fi

# --- 4. Строки для install.sh -------------------------------------------------------
if [ -n "$ASSETS_OUT" ]; then
  : > "$WORK/assets"
  for platform in macos-universal linux-x86_64 linux-aarch64; do
    name="wiki-mcp-$TAG-$platform.tar.gz"
    sum="$(awk -v n="$name" '{ f = $2; sub(/^\*/, "", f) } f == n { print $1 }' "$WORK/files/SHA256SUMS")"
    [ -n "$sum" ] || die "в SHA256SUMS нет $name"
    printf '%s %s %s\n' "$name" "$sum" "$GH_DOWNLOAD/$name" >> "$WORK/assets"
  done
  printf 'SHA256SUMS - %s\n' "$GH_DOWNLOAD/SHA256SUMS" >> "$WORK/assets"
  mkdir -p "$(dirname "$ASSETS_OUT")"
  cp "$WORK/assets" "$ASSETS_OUT"
fi
log "==> $TAG перенесён: https://github.com/$GITHUB_REPO/releases/tag/$TAG"
