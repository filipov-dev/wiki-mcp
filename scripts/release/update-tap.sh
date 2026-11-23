#!/usr/bin/env bash
# Обновление формулы wiki-mcp в Homebrew tap.
#
#   scripts/release/update-tap.sh <tag> [--dry-run] [--no-download-check]
#                                 [--sums <file> (--links-json <file> | --url-base <url>)]
#                                 [--assets-out <file>]
#
# Шаги:
#   1. Суммы и адреса архивов. Без --sums: релиз <tag> на GitHub должен быть
#      опубликован (GET /repos/<GITHUB_REPO>/releases/tags/<tag>), архивы — его
#      вложения с постоянными адресами
#      https://github.com/<GITHUB_REPO>/releases/download/<tag>/<имя>;
#      SHA256SUMS скачивается оттуда же без токена.
#   2. Проверка загрузки (без --no-download-check): каждый архив скачивается
#      по ссылке из формулы без авторизации, как это сделает brew, и его
#      SHA-256 сверяется с SHA256SUMS. Так видно, что ссылки анонимные и рабочие.
#   3. Формула через homebrew-formula.sh, клон tap, запись
#      Formula/wiki-mcp.rb и README.md (README — только если его нет).
#      Tap общий для нескольких инструментов: другие файлы не трогаются.
#   4. Коммит "wiki-mcp <version>" от имени release bot и push ветки
#      без force. Если формула не изменилась — выход 0 без коммита.
#
# Пропускается с кодом 0: предрелизный тег (vX.Y.Z-pre) и тег старше версии,
# которая уже в tap (перезапуск старого релиза не откатывает формулу).
#
# --dry-run делает всё, кроме push, и печатает diff.
#
# --assets-out <file>: после проверки загрузки записать в <file> строки
# "<имя ассета> <sha256 или -> <адрес>" для трёх архивов и SHA256SUMS — вход
# update-installer.sh (список релизов в install.sh). Пишется и тогда, когда
# формула в tap уже актуальна или новее; для предрелиза файл не создаётся.
#
# Переменные окружения:
#   TAP_REPO_URL      адрес tap (по умолчанию https://git.sourcecraft.dev/filipov-dev/homebrew-tap.git;
#                     для проверки можно указать путь к локальному bare-репозиторию)
#   TAP_REPO_BRANCH   ветка tap (по умолчанию main; первый push её создаёт)
#   TAP_REPO_TOKEN    персональный токен SourceCraft: push в tap (роль developer).
#                     git получает его только через GIT_ASKPASS; в URL, argv и логе
#                     его нет.
#   GITHUB_RELEASE_TOKEN  необязательный токен GitHub: чтение релиза через API идёт
#                     с ним, чтобы не упираться в лимит анонимных запросов с адреса
#                     раннера. curl получает его через файл заголовков 600.
#   GITHUB_REPO       <org>/<repo> с релизами на GitHub (по умолчанию filipov-dev/wiki-mcp)
#   GITHUB_API_BASE   адрес API (по умолчанию https://api.github.com; для
#                     проверки — локальная заглушка http://127.0.0.1:<порт>)
#   RELEASE_AUTHOR_NAME / RELEASE_AUTHOR_EMAIL  автор коммита
#                     (по умолчанию "wiki-mcp release bot" / noreply@wiki-mcp.invalid)
set +x
set -euo pipefail
umask 077

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }
usage() {
  log "usage: $0 <tag> [--dry-run] [--no-download-check] [--sums <file> (--links-json <file> | --url-base <url>)] [--assets-out <file>]"
  exit 2
}

[ $# -ge 1 ] || usage
TAG="$1"
shift
DRY_RUN=0
DOWNLOAD_CHECK=1
SUMS_FILE=""
LINKS_JSON=""
URL_BASE=""
ASSETS_OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --no-download-check) DOWNLOAD_CHECK=0; shift ;;
    --sums) [ $# -ge 2 ] || usage; SUMS_FILE="$2"; shift 2 ;;
    --links-json) [ $# -ge 2 ] || usage; LINKS_JSON="$2"; shift 2 ;;
    --url-base) [ $# -ge 2 ] || usage; URL_BASE="$2"; shift 2 ;;
    --assets-out) [ $# -ge 2 ] || usage; ASSETS_OUT="$2"; shift 2 ;;
    *) usage ;;
  esac
done
if [ -n "$SUMS_FILE" ]; then
  # Свои суммы — только вместе со своими адресами, и ровно одним способом.
  if [ -z "$LINKS_JSON$URL_BASE" ] || { [ -n "$LINKS_JSON" ] && [ -n "$URL_BASE" ]; }; then
    usage
  fi
else
  [ -z "$LINKS_JSON$URL_BASE" ] || usage
fi

if ! printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
  die "тег '$TAG' не похож на релизный (ожидается vX.Y.Z или vX.Y.Z-pre)"
fi
VERSION="${TAG#v}"
case "$VERSION" in
  *-*)
    log "==> $TAG — предрелиз, формулу в tap не обновляю"
    exit 0
    ;;
esac

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TAP_REPO_URL="${TAP_REPO_URL:-https://git.sourcecraft.dev/filipov-dev/homebrew-tap.git}"
TAP_REPO_BRANCH="${TAP_REPO_BRANCH:-main}"
GITHUB_REPO="${GITHUB_REPO:-filipov-dev/wiki-mcp}"
RELEASE_AUTHOR_NAME="${RELEASE_AUTHOR_NAME:-wiki-mcp release bot}"
RELEASE_AUTHOR_EMAIL="${RELEASE_AUTHOR_EMAIL:-noreply@wiki-mcp.invalid}"
FORMULA_PATH="Formula/wiki-mcp.rb"
ASSET_NAMES=(
  "wiki-mcp-$TAG-macos-universal.tar.gz"
  "wiki-mcp-$TAG-linux-x86_64.tar.gz"
  "wiki-mcp-$TAG-linux-aarch64.tar.gz"
)

# --- Инструменты -------------------------------------------------------------
need_jq=0
[ -n "$SUMS_FILE" ] || need_jq=1
[ -z "$LINKS_JSON" ] || need_jq=1

if [ "$need_jq" -eq 1 ] && ! command -v jq >/dev/null 2>&1; then
  if [ "$(id -u)" = 0 ] && command -v apt-get >/dev/null 2>&1; then
    log "==> Устанавливаю jq"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends jq >/dev/null
  else
    die "нужен jq"
  fi
fi
command -v git >/dev/null 2>&1 || die "нужен git"
if command -v sha256sum >/dev/null 2>&1; then
  sha256_file() { sha256sum "$1" | awk '{ print $1 }'; }
elif command -v shasum >/dev/null 2>&1; then
  sha256_file() { shasum -a 256 "$1" | awk '{ print $1 }'; }
else
  die "нужен sha256sum или shasum"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- Аутентификация ----------------------------------------------------------
# Заголовок для API пишется встроенным printf в файл 600 внутри каталога 700.
AUTH_ARGS=()
if [ -n "${GITHUB_RELEASE_TOKEN:-}" ]; then
  printf 'Authorization: Bearer %s\n' "$GITHUB_RELEASE_TOKEN" > "$WORK/auth-header"
  AUTH_ARGS=(-H "@$WORK/auth-header")
fi

# Все запросы этого скрипта только читают, поэтому повторяются при любой ошибке:
# без --retry-all-errors curl не повторяет обрыв соединения (код 7), из-за
# которого шаг tap однажды упал после уже опубликованного релиза.
RETRY_ARGS=(--retry 5 --retry-delay 5 --retry-all-errors)

# Анонимная загрузка, как в brew: только https, редиректы тоже только на https
# (адрес вложения GitHub отвечает 302 на хранилище объектов).
fetch_anon() {
  curl --proto '=https' --proto-redir '=https' -fsSL "${RETRY_ARGS[@]}" \
    --connect-timeout 20 --max-time 900 -o "$2" "$1"
}

# --- Суммы и адреса из релиза ------------------------------------------------
if [ -z "$SUMS_FILE" ]; then
  command -v curl >/dev/null 2>&1 || die "нужен curl"
  API_BASE="${GITHUB_API_BASE:-https://api.github.com}"
  API_BASE="${API_BASE%/}"
  case "$API_BASE" in
    https://api.github.com) CURL_PROTO="=https" ;;
    http://127.0.0.1:[0-9]* | http://localhost:[0-9]*) CURL_PROTO="=http" ;;
    *) die "GITHUB_API_BASE: допустимы https://api.github.com и локальная заглушка http://127.0.0.1:<порт>" ;;
  esac
  printf '%s' "$GITHUB_REPO" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
    || die "GITHUB_REPO должен быть вида <org>/<repo>"

  log "==> Релиз $TAG в github.com/$GITHUB_REPO"
  # Черновик по этому адресу не виден (404): формула — только для опубликованного.
  code="$(curl --proto "$CURL_PROTO" -sS "${RETRY_ARGS[@]}" \
    --connect-timeout 20 --max-time 120 -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} \
    -o "$WORK/release.json" -w '%{http_code}' \
    "$API_BASE/repos/$GITHUB_REPO/releases/tags/$TAG")" || die "GET релиза $TAG: запрос не выполнен"
  [ "$code" = 200 ] || die "GET релиза $TAG: HTTP $code $(head -c 300 "$WORK/release.json" 2>/dev/null || true)"
  [ "$(jq -r '.draft' "$WORK/release.json")" = false ] || die "релиз $TAG на GitHub не опубликован"
  for name in "${ASSET_NAMES[@]}" SHA256SUMS; do
    jq -e --arg n "$name" 'any(.assets[]?; .name == $n and .state == "uploaded")' "$WORK/release.json" >/dev/null \
      || die "в релизе $TAG на GitHub нет ассета $name"
  done

  URL_BASE="https://github.com/$GITHUB_REPO/releases/download/$TAG"
  log "==> Скачиваю SHA256SUMS без токена"
  fetch_anon "$URL_BASE/SHA256SUMS" "$WORK/SHA256SUMS" \
    || die "SHA256SUMS не скачивается анонимно по $URL_BASE/SHA256SUMS: brew тоже не сможет скачать архивы"
  SUMS_FILE="$WORK/SHA256SUMS"
fi

# --- Формула -----------------------------------------------------------------
formula_args=("$TAG" "$SUMS_FILE")
if [ -n "$LINKS_JSON" ]; then
  formula_args+=(--links-json "$LINKS_JSON")
else
  formula_args+=(--url-base "$URL_BASE")
fi
bash "$ROOT/scripts/release/homebrew-formula.sh" "${formula_args[@]}" > "$WORK/formula.rb"

# Публичный tap не должен ссылаться на внутренний контекст (как export-public.sh).
LEAK_RE='AGENTS\.md|CLAUDE\.md|(^|[^[:alnum:]])\.sourcecraft(/|[^[:alnum:].-]|$)|[Tt]racker\.yandex|agile/board|[Ww]iki\.yandex|homepage/mcp|(^|[^[:alnum:]_-])MCP-[0-9]+|wiki-mcp-server'
for f in "$WORK/formula.rb" "$ROOT/scripts/release/homebrew/README.md.in"; do
  if grep -Eq "$LEAK_RE" "$f"; then
    die "$(basename "$f"): ссылка на внутренний контекст, в публичный tap нельзя"
  fi
done

# --- Проверка загрузки ---------------------------------------------------------
if [ "$DOWNLOAD_CHECK" -eq 1 ]; then
  command -v curl >/dev/null 2>&1 || die "нужен curl"
  log "==> Проверяю, что архивы скачиваются без токена и совпадают с SHA256SUMS"
  for name in "${ASSET_NAMES[@]}"; do
    # Ссылки API могут не содержать имени файла, поэтому адрес ищется по имени
    # ассета тем же способом, что в homebrew-formula.sh, и сверяется с формулой:
    # проверяется ровно то, что скачает brew.
    if [ -n "$LINKS_JSON" ]; then
      url="$(jq -r --arg n "$name" '[.assets[] | select(.name == $n) | .link // empty] | first // empty' "$LINKS_JSON")"
    else
      url="${URL_BASE%/}/$name"
    fi
    grep -Fq "url \"$url\"" "$WORK/formula.rb" || die "адрес $name не найден в формуле"
    expected="$(awk -v n="$name" '{ f = $2; sub(/^\*/, "", f) } f == n { print $1 }' "$SUMS_FILE")"
    fetch_anon "$url" "$WORK/asset.tar.gz" || die "$name не скачивается анонимно: $url"
    actual="$(sha256_file "$WORK/asset.tar.gz")"
    [ "$actual" = "$expected" ] || die "$name: SHA-256 $actual, а в SHA256SUMS $expected"
    log "    $name: ok"
    rm -f "$WORK/asset.tar.gz"
  done
else
  log "==> --no-download-check: загрузка архивов не проверяется"
fi

# --- Адреса и суммы для install.sh ---------------------------------------------
if [ -n "$ASSETS_OUT" ]; then
  # Те же адреса, что в формуле (и проверенные выше), и суммы из SHA256SUMS.
  asset_url() {
    if [ -n "$LINKS_JSON" ]; then
      jq -r --arg n "$1" '[.assets[] | select(.name == $n) | .link // empty] | first // empty' "$LINKS_JSON"
    else
      printf '%s' "${URL_BASE%/}/$1"
    fi
  }
  : > "$WORK/assets"
  for name in "${ASSET_NAMES[@]}" SHA256SUMS; do
    url="$(asset_url "$name")"
    [ -n "$url" ] || die "нет адреса ассета $name"
    if [ "$name" = SHA256SUMS ]; then
      sum=-
    else
      sum="$(awk -v n="$name" '{ f = $2; sub(/^\*/, "", f) } f == n { print $1 }' "$SUMS_FILE")"
      [ -n "$sum" ] || die "в SHA256SUMS нет $name"
    fi
    printf '%s %s %s\n' "$name" "$sum" "$url" >> "$WORK/assets"
  done
  mkdir -p "$(dirname "$ASSETS_OUT")"
  cp "$WORK/assets" "$ASSETS_OUT"
  log "==> Адреса ассетов для install.sh: $ASSETS_OUT"
fi

# --- Аутентификация git --------------------------------------------------------
export GIT_TERMINAL_PROMPT=0
# URL печатается в лог, поэтому учётные данные в нём запрещены.
if printf '%s' "$TAP_REPO_URL" | grep -Eq '^[a-z]+://[^/@]*:[^/@]*@'; then
  die "TAP_REPO_URL не должен содержать пароль или токен; используйте TAP_REPO_TOKEN"
fi
case "$TAP_REPO_URL" in
  https://*)
    if [ -n "${TAP_REPO_TOKEN:-}" ]; then
      # Тот же приём, что в sync-public.sh: SourceCraft принимает персональный
      # токен как пароль при любом имени пользователя; помощник читает токен
      # из окружения процесса, в файле и в аргументах его нет.
      cat >"$WORK/askpass.sh" <<'ASKPASS'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "release-bot" ;;
  *) printf '%s\n' "$TAP_REPO_TOKEN" ;;
esac
ASKPASS
      chmod 0700 "$WORK/askpass.sh"
      export GIT_ASKPASS="$WORK/askpass.sh"
      export TAP_REPO_TOKEN
    elif [ "$DRY_RUN" -eq 0 ]; then
      die "для push в $TAP_REPO_URL нужен TAP_REPO_TOKEN"
    fi
    ;;
esac
# Без глобальных хелперов учётных данных (токен никуда не сохранится), хуков и подписи.
git_tap() {
  git -c credential.helper= -c core.hooksPath=/dev/null -c commit.gpgsign=false "$@"
}

# --- Клон tap ------------------------------------------------------------------
log "==> Клонирую tap $TAP_REPO_URL"
git_tap clone --quiet "$TAP_REPO_URL" "$WORK/tap" 2>&1 \
  | grep -v 'cloned an empty repository' >&2 || true
[ -d "$WORK/tap/.git" ] || die "не удалось клонировать $TAP_REPO_URL"
tap_git() { git_tap -C "$WORK/tap" "$@"; }

if tap_git rev-parse --verify -q "refs/remotes/origin/$TAP_REPO_BRANCH" >/dev/null; then
  tap_git checkout --quiet -B "$TAP_REPO_BRANCH" "origin/$TAP_REPO_BRANCH"
else
  log "    ветки $TAP_REPO_BRANCH нет — первая публикация"
  tap_git symbolic-ref HEAD "refs/heads/$TAP_REPO_BRANCH"
fi

# --- Перезапуск старого релиза не откатывает формулу ---------------------------
if [ -f "$WORK/tap/$FORMULA_PATH" ]; then
  # Версия — из явного `version` или, если его нет, из имени архива в url.
  current="$(sed -n 's/^  version "\([^"]*\)"$/\1/p' "$WORK/tap/$FORMULA_PATH" | head -n1)"
  if [ -z "$current" ]; then
    current="$(sed -n 's/.*\/wiki-mcp-v\([0-9][0-9A-Za-z.-]*\)-macos-universal\.tar\.gz.*/\1/p' \
      "$WORK/tap/$FORMULA_PATH" | head -n1)"
  fi
  [ -n "$current" ] || log "    версия формулы в tap не распознана, проверка отката пропущена"
  if [ -n "$current" ] && [ "$current" != "$VERSION" ] \
    && [ "$(printf '%s\n%s\n' "$current" "$VERSION" | sort -V | tail -n1)" = "$current" ]; then
    log "==> В tap уже версия $current, она новее $VERSION — ничего не делаю"
    exit 0
  fi
fi

# --- Запись файлов: только формула и README при первом запуске ------------------
mkdir -p "$WORK/tap/Formula"
cp "$WORK/formula.rb" "$WORK/tap/$FORMULA_PATH"
chmod 0644 "$WORK/tap/$FORMULA_PATH"
changed_paths=("$FORMULA_PATH")
if [ ! -e "$WORK/tap/README.md" ]; then
  cp "$ROOT/scripts/release/homebrew/README.md.in" "$WORK/tap/README.md"
  chmod 0644 "$WORK/tap/README.md"
  changed_paths+=(README.md)
  log "    README.md нет — создаю"
fi
tap_git add -- "${changed_paths[@]}"

if tap_git rev-parse --verify -q HEAD >/dev/null && tap_git diff --cached --quiet; then
  log "==> Формула wiki-mcp $VERSION в tap уже актуальна, ничего не делаю"
  exit 0
fi

export GIT_AUTHOR_NAME="$RELEASE_AUTHOR_NAME"
export GIT_AUTHOR_EMAIL="$RELEASE_AUTHOR_EMAIL"
export GIT_COMMITTER_NAME="$RELEASE_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$RELEASE_AUTHOR_EMAIL"
tap_git commit --quiet --no-verify -m "wiki-mcp $VERSION"

log "==> Коммит в tap:"
tap_git log -1 --stat --format='%H%n%an <%ae>%n%n    %s%n' >&2

if [ "$DRY_RUN" -eq 1 ]; then
  log "==> --dry-run: push пропущен. Изменения:"
  if tap_git rev-parse --verify -q HEAD~1 >/dev/null; then
    tap_git --no-pager diff HEAD~1 HEAD >&2
  else
    tap_git --no-pager show --format= HEAD >&2
  fi
  exit 0
fi

log "==> Push $TAP_REPO_BRANCH"
# Без force: если ветку за это время обновили, push отклонится, и запуск нужно повторить.
tap_git push --quiet origin "refs/heads/$TAP_REPO_BRANCH:refs/heads/$TAP_REPO_BRANCH"
log "==> Опубликовано: wiki-mcp $VERSION -> $TAP_REPO_URL"
