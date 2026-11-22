#!/usr/bin/env bash
# Публикация установочного скрипта install.sh со списком релизов.
#
#   scripts/release/update-installer.sh <tag> <assets-file> [--dry-run] [--allow-file-urls]
#
# <assets-file> пишет update-tap.sh --assets-out: строки
# "<имя ассета> <sha256 или -> <адрес>" для трёх архивов релиза и SHA256SUMS;
# адреса уже проверены (скачаны без токена и сверены с SHA256SUMS).
#
# Ветка ведётся в двух местах: на GitHub (основной адрес установки, туда же
# ведут ссылки на архивы) и в публичном репозитории SourceCraft (старый адрес
# установки продолжает работать). CI запускает скрипт для каждого с
# INSTALL_REPO_URL и INSTALL_REPO_TOKEN. Строки списка релизов одинаковые:
# адреса архивов — на GitHub.
#
# Зачем отдельная ветка. Сырые файлы публичного репозитория SourceCraft отдаёт
# анонимно только по полному SHA коммита (raw.sourcecraft.tech/raw/<org>/<repo>/<sha>/<путь>),
# постоянного адреса «файл в ветке» нет. Постоянный анонимный адрес есть
# у tar.gz ветки: https://codeload.sourcecraft.tech/<org>/<repo>/tarball/refs/heads/<ветка>
# (у GitHub — https://codeload.github.com/<org>/<repo>/tar.gz/refs/heads/<ветка>).
# Поэтому в публичном репозитории ведётся ветка install, где лежит ровно один
# файл — install.sh со встроенным списком релизов. Тогда
#   curl -fsSL <tarball ветки> | tar -xzO | sh
# печатает в sh только этот скрипт. Ветку main публичного репозитория
# sync-public.sh заменяет целиком на каждом релизе, ветку install он не трогает.
#
# Шаги:
#   1. Предрелизный тег — выход 0 (как update-tap.sh: latest — только релизы).
#   2. Клон ветки install (или новая ветка без истории main).
#   3. Список релизов: строки из текущего install.sh ветки, строки этого тега
#      заменяются новыми; порядок — от новой версии к старой (первая — latest).
#   4. install.sh из дерева тега, блок между маркерами @@RELEASES_BEGIN@@ и
#      @@RELEASES_END@@ заменяется списком. Проверки: sh -n, нет ссылок на
#      внутренний контекст, в ветке нет других файлов.
#   5. Коммит "wiki-mcp <version>" и push без force. Без изменений — выход 0.
#
# --dry-run делает всё, кроме push, и печатает итоговый install.sh в stderr.
# --allow-file-urls — только для проверки: допускает адреса file:// в списке.
#
# Переменные окружения:
#   INSTALL_REPO_URL     репозиторий (по умолчанию https://git.sourcecraft.dev/filipov-dev/wiki-mcp.git;
#                        для проверки — путь к локальному bare-репозиторию)
#   INSTALL_REPO_BRANCH  ветка (по умолчанию install)
#   INSTALL_REPO_TOKEN   токен для push: SourceCraft (персональный токен) или GitHub
#                        (fine-grained, Contents: read and write); если не задан —
#                        PUBLIC_REPO_TOKEN. git получает его только через
#                        GIT_ASKPASS (как в sync-public.sh)
#   RELEASE_AUTHOR_NAME / RELEASE_AUTHOR_EMAIL  автор коммита
set +x
set -euo pipefail
umask 077

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }
usage() {
  log "usage: $0 <tag> <assets-file> [--dry-run] [--allow-file-urls]"
  exit 2
}

[ $# -ge 2 ] || usage
TAG="$1"
ASSETS_FILE="$2"
shift 2
DRY_RUN=0
ALLOW_FILE_URLS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --allow-file-urls) ALLOW_FILE_URLS=1; shift ;;
    *) usage ;;
  esac
done

if ! printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
  die "тег '$TAG' не похож на релизный (ожидается vX.Y.Z или vX.Y.Z-pre)"
fi
VERSION="${TAG#v}"
case "$VERSION" in
  *-*)
    log "==> $TAG — предрелиз, установочный скрипт не обновляю"
    exit 0
    ;;
esac

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
INSTALL_REPO_URL="${INSTALL_REPO_URL:-https://git.sourcecraft.dev/filipov-dev/wiki-mcp.git}"
INSTALL_REPO_BRANCH="${INSTALL_REPO_BRANCH:-install}"
RELEASE_AUTHOR_NAME="${RELEASE_AUTHOR_NAME:-wiki-mcp release bot}"
RELEASE_AUTHOR_EMAIL="${RELEASE_AUTHOR_EMAIL:-noreply@wiki-mcp.invalid}"
TEMPLATE="$ROOT/install.sh"
BEGIN_MARK='# @@RELEASES_BEGIN@@'
END_MARK='# @@RELEASES_END@@'
# Строка списка: тег, имя ассета, SHA-256 или «-», адрес (без пробелов и кавычек).
RECORD_RE='^v[0-9]+\.[0-9]+\.[0-9]+ [A-Za-z0-9._-]+ ([0-9a-f]{64}|-) [^[:space:]'"'"'"\\`$]+$'

[ -f "$TEMPLATE" ] || die "нет $TEMPLATE"
[ -f "$ASSETS_FILE" ] || die "нет файла ассетов $ASSETS_FILE (update-tap.sh --assets-out)"
if [ "$(grep -cxF "$BEGIN_MARK" "$TEMPLATE")" != 1 ] || [ "$(grep -cxF "$END_MARK" "$TEMPLATE")" != 1 ]; then
  die "в $TEMPLATE нет ровно одной пары маркеров списка релизов"
fi
command -v git >/dev/null 2>&1 || die "нужен git"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- Ассеты тега -----------------------------------------------------------------
required=(
  "wiki-mcp-$TAG-macos-universal.tar.gz"
  "wiki-mcp-$TAG-linux-x86_64.tar.gz"
  "wiki-mcp-$TAG-linux-aarch64.tar.gz"
  SHA256SUMS
)
: > "$WORK/new"
for name in "${required[@]}"; do
  line="$(awk -v n="$name" '$1 == n' "$ASSETS_FILE")"
  [ -n "$line" ] || die "в $ASSETS_FILE нет ассета $name"
  [ "$(printf '%s\n' "$line" | wc -l)" -eq 1 ] || die "ассет $name указан в $ASSETS_FILE несколько раз"
  record="$TAG $line"
  printf '%s' "$record" | grep -Eq "$RECORD_RE" || die "некорректная строка ассета: $line"
  url="${record##* }"
  case "$url" in
    https://*) ;;
    file://*) [ "$ALLOW_FILE_URLS" -eq 1 ] || die "адрес $name не https: $url" ;;
    *) die "адрес $name не https: $url" ;;
  esac
  sha="$(printf '%s' "$record" | cut -d' ' -f3)"
  if [ "$name" = SHA256SUMS ]; then
    [ "$sha" = - ] || die "для SHA256SUMS ожидается «-» вместо суммы"
  else
    [ "$sha" != - ] || die "для $name нет SHA-256"
  fi
  printf '%s\n' "$record" >> "$WORK/new"
done

# --- Аутентификация git (как в sync-public.sh) -------------------------------------
export GIT_TERMINAL_PROMPT=0
if printf '%s' "$INSTALL_REPO_URL" | grep -Eq '^[a-z]+://[^/@]*:[^/@]*@'; then
  die "INSTALL_REPO_URL не должен содержать пароль или токен; используйте INSTALL_REPO_TOKEN"
fi
case "$INSTALL_REPO_URL" in
  https://*)
    INSTALL_REPO_TOKEN="${INSTALL_REPO_TOKEN:-${PUBLIC_REPO_TOKEN:-}}"
    if [ -n "$INSTALL_REPO_TOKEN" ]; then
      # GitHub принимает токен как пароль с именем x-access-token, SourceCraft —
      # при любом имени.
      case "$INSTALL_REPO_URL" in
        https://github.com/*) INSTALL_REPO_USER=x-access-token ;;
        *) INSTALL_REPO_USER=release-bot ;;
      esac
      cat >"$WORK/askpass.sh" <<'ASKPASS'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "$INSTALL_REPO_USER" ;;
  *) printf '%s\n' "$INSTALL_REPO_TOKEN" ;;
esac
ASKPASS
      chmod 0700 "$WORK/askpass.sh"
      export GIT_ASKPASS="$WORK/askpass.sh"
      export INSTALL_REPO_TOKEN INSTALL_REPO_USER
    elif [ "$DRY_RUN" -eq 0 ]; then
      die "для push в $INSTALL_REPO_URL нужен INSTALL_REPO_TOKEN"
    fi
    ;;
esac
git_pub() {
  git -c credential.helper= -c core.hooksPath=/dev/null -c commit.gpgsign=false "$@"
}

# --- Клон ветки ------------------------------------------------------------------
log "==> Клонирую $INSTALL_REPO_URL"
git_pub clone --quiet --no-checkout "$INSTALL_REPO_URL" "$WORK/repo" 2>&1 \
  | grep -v 'cloned an empty repository' >&2 || true
[ -d "$WORK/repo/.git" ] || die "не удалось клонировать $INSTALL_REPO_URL"
repo() { git_pub -C "$WORK/repo" "$@"; }

if repo rev-parse --verify -q "refs/remotes/origin/$INSTALL_REPO_BRANCH" >/dev/null; then
  repo checkout --quiet -B "$INSTALL_REPO_BRANCH" "origin/$INSTALL_REPO_BRANCH"
else
  log "    ветки $INSTALL_REPO_BRANCH нет — создаю без истории"
  repo checkout --quiet --orphan "$INSTALL_REPO_BRANCH"
fi
# В ветке только install.sh: всё остальное удаляется из индекса и дерева.
repo rm -r -q --cached --ignore-unmatch . >/dev/null
find "$WORK/repo" -mindepth 1 -maxdepth 1 ! -name .git ! -name install.sh -exec rm -rf {} +

# --- Список релизов ------------------------------------------------------------------
: > "$WORK/old"
if [ -f "$WORK/repo/install.sh" ]; then
  sed -n "/^$BEGIN_MARK\$/,/^$END_MARK\$/p" "$WORK/repo/install.sh" \
    | grep -E "$RECORD_RE" > "$WORK/old" || true
fi
# Строки других тегов сохраняются, строки этого тега заменяются.
awk -v t="$TAG" '$1 != t' "$WORK/old" > "$WORK/kept"
# Новые версии — первыми; внутри тега порядок строк сохраняется (sort -s).
cat "$WORK/new" "$WORK/kept" | LC_ALL=C sort -s -t ' ' -k1,1Vr > "$WORK/records"
log "==> Релизов в списке: $(cut -d' ' -f1 "$WORK/records" | uniq | wc -l | tr -d ' '), последний $(head -n1 "$WORK/records" | cut -d' ' -f1)"

# --- install.sh --------------------------------------------------------------------
awk -v begin="$BEGIN_MARK" -v end="$END_MARK" -v records="$WORK/records" '
  $0 == begin {
    print
    print "RELEASES='"'"'"
    while ((getline line < records) > 0) print line
    print "'"'"'"
    skip = 1
    next
  }
  $0 == end { skip = 0 }
  !skip { print }
' "$TEMPLATE" > "$WORK/install.sh"
sh -n "$WORK/install.sh" || die "итоговый install.sh не проходит sh -n"
[ "$(sed -n "/^$BEGIN_MARK\$/,/^$END_MARK\$/p" "$WORK/install.sh" | grep -cE "$RECORD_RE")" \
  = "$(wc -l < "$WORK/records" | tr -d ' ')" ] || die "список релизов в install.sh не совпадает с ожидаемым"

# Публичный файл не должен ссылаться на внутренний контекст (как export-public.sh).
LEAK_RE='AGENTS\.md|CLAUDE\.md|(^|[^[:alnum:]])\.sourcecraft(/|[^[:alnum:].-]|$)|[Tt]racker\.yandex|agile/board|[Ww]iki\.yandex|homepage/mcp|(^|[^[:alnum:]_-])MCP-[0-9]+|wiki-mcp-server'
# Строки file:// бывают только в проверочных запусках (--allow-file-urls): в них
# локальный путь раннера, наружу они не уходят.
if grep -v -E '^v[^ ]+ [^ ]+ [^ ]+ file://' "$WORK/install.sh" | grep -Eq "$LEAK_RE"; then
  die "install.sh: ссылка на внутренний контекст, в публичный репозиторий нельзя"
fi

cp "$WORK/install.sh" "$WORK/repo/install.sh"
chmod 0644 "$WORK/repo/install.sh"
repo add -- install.sh
[ "$(repo ls-files | tr -d '\n')" = install.sh ] || die "в ветке $INSTALL_REPO_BRANCH должен быть только install.sh"

if repo rev-parse --verify -q HEAD >/dev/null && repo diff --cached --quiet; then
  log "==> install.sh в ветке $INSTALL_REPO_BRANCH уже актуален, ничего не делаю"
  exit 0
fi

export GIT_AUTHOR_NAME="$RELEASE_AUTHOR_NAME"
export GIT_AUTHOR_EMAIL="$RELEASE_AUTHOR_EMAIL"
export GIT_COMMITTER_NAME="$RELEASE_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$RELEASE_AUTHOR_EMAIL"
repo commit --quiet --no-verify -m "wiki-mcp $VERSION"
log "==> Коммит:"
repo log -1 --stat --format='%H%n%an <%ae>%n%n    %s%n' >&2

if [ "$DRY_RUN" -eq 1 ]; then
  log "==> --dry-run: push пропущен. Список релизов:"
  cat "$WORK/records" >&2
  exit 0
fi

log "==> Push $INSTALL_REPO_BRANCH"
# Без force: если ветку за это время обновили, push отклонится, запуск нужно повторить.
repo push --quiet origin "refs/heads/$INSTALL_REPO_BRANCH:refs/heads/$INSTALL_REPO_BRANCH"
log "==> Опубликовано: install.sh ($TAG) -> $INSTALL_REPO_URL, ветка $INSTALL_REPO_BRANCH"
