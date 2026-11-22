#!/usr/bin/env bash
# Копия публичного репозитория на GitHub.
#
#   scripts/release/sync-github.sh <tag> [--dry-run]
#
# GitHub — точная копия публичного репозитория SourceCraft: те же коммиты
# ветки main и те же теги. Скрипт клонирует публичный репозиторий SourceCraft
# (после sync-public.sh в нём уже есть коммит и тег релиза), проверяет, что
# тег <tag> там есть, и пушит на GitHub ветку main и все теги, которых там
# ещё нет, атомарно и без force. Первый запуск переносит всю историю вместе со
# старыми тегами. Повторный запуск ничего не меняет. Если ветка или тег на
# GitHub разошлись с SourceCraft — ошибка: копию правят только отсюда.
# --dry-run делает всё, кроме push, и печатает, что было бы отправлено.
#
# Переменные окружения:
#   PUBLIC_REPO_URL       источник (по умолчанию https://git.sourcecraft.dev/filipov-dev/wiki-mcp.git;
#                         для проверки — путь к локальному bare-репозиторию)
#   PUBLIC_REPO_TOKEN     токен SourceCraft для клона (если не задан — клон без токена)
#   GITHUB_REPO_URL       копия (по умолчанию https://github.com/filipov-dev/wiki-mcp.git;
#                         для проверки — путь к локальному bare-репозиторию)
#   GITHUB_RELEASE_TOKEN  fine-grained токен GitHub (Contents: read and write)
#   PUBLIC_REPO_BRANCH    ветка (по умолчанию main)
# Токены git получает только через GIT_ASKPASS: в URL, аргументах процессов и
# git config их нет.
set +x
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }
usage() { log "usage: $0 <tag> [--dry-run]"; exit 2; }

[ $# -ge 1 ] || usage
TAG="$1"
shift
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    *) usage ;;
  esac
done
if ! printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
  die "тег '$TAG' не похож на релизный (ожидается vX.Y.Z или vX.Y.Z-pre)"
fi

PUBLIC_REPO_URL="${PUBLIC_REPO_URL:-https://git.sourcecraft.dev/filipov-dev/wiki-mcp.git}"
GITHUB_REPO_URL="${GITHUB_REPO_URL:-https://github.com/filipov-dev/wiki-mcp.git}"
BRANCH="${PUBLIC_REPO_BRANCH:-main}"
for url in "$PUBLIC_REPO_URL" "$GITHUB_REPO_URL"; do
  # URL печатается в лог, поэтому учётные данные в нём запрещены.
  if printf '%s' "$url" | grep -Eq '^[a-z]+://[^/@]*(:[^/@]*)?@'; then
    die "адрес репозитория не должен содержать имя, пароль или токен: используйте переменные *_TOKEN"
  fi
done
case "$GITHUB_REPO_URL" in
  https://github.com/*) ;;
  https://* | http://*) die "GITHUB_REPO_URL: допустим только https://github.com/<org>/<repo>.git" ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export GIT_TERMINAL_PROMPT=0

# Помощники читают токен из окружения процесса: в файле и в аргументах его нет.
# Каждый передаётся только своей команде (env GIT_ASKPASS=...), так что токен
# GitHub не уходит в SourceCraft и наоборот.
cat >"$WORK/askpass-sc.sh" <<'ASKPASS'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "release-bot" ;;
  *) printf '%s\n' "${PUBLIC_REPO_TOKEN:-}" ;;
esac
ASKPASS
cat >"$WORK/askpass-gh.sh" <<'ASKPASS'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "x-access-token" ;;
  *) printf '%s\n' "${GITHUB_RELEASE_TOKEN:-}" ;;
esac
ASKPASS
chmod 0700 "$WORK/askpass-sc.sh" "$WORK/askpass-gh.sh"
export PUBLIC_REPO_TOKEN="${PUBLIC_REPO_TOKEN:-}" GITHUB_RELEASE_TOKEN="${GITHUB_RELEASE_TOKEN:-}"
case "$GITHUB_REPO_URL" in
  https://*) [ -n "$GITHUB_RELEASE_TOKEN" ] || [ "$DRY_RUN" -eq 1 ] || die "для push в $GITHUB_REPO_URL нужен GITHUB_RELEASE_TOKEN" ;;
esac

# Без глобальных хелперов учётных данных (токен никуда не сохранится) и хуков.
git_sc() { GIT_ASKPASS="$WORK/askpass-sc.sh" git -c credential.helper= -c core.hooksPath=/dev/null "$@"; }
git_gh() { GIT_ASKPASS="$WORK/askpass-gh.sh" git -c credential.helper= -c core.hooksPath=/dev/null "$@"; }

# --- Источник ----------------------------------------------------------------
log "==> Клонирую $PUBLIC_REPO_URL"
git_sc clone --quiet --bare "$PUBLIC_REPO_URL" "$WORK/src.git" || die "не удалось клонировать $PUBLIC_REPO_URL"
src() { git -C "$WORK/src.git" "$@"; }
src rev-parse --verify -q "refs/tags/$TAG" >/dev/null || die "тега $TAG нет в $PUBLIC_REPO_URL: его ставит sync-public.sh"
src_main="$(src rev-parse --verify -q "refs/heads/$BRANCH")" || die "в $PUBLIC_REPO_URL нет ветки $BRANCH"
src merge-base --is-ancestor "refs/tags/$TAG" "$src_main" || die "тег $TAG не в истории ветки $BRANCH"

# --- Копия -------------------------------------------------------------------
log "==> Читаю $GITHUB_REPO_URL"
git_gh ls-remote "$GITHUB_REPO_URL" > "$WORK/remote" || die "не удалось прочитать $GITHUB_REPO_URL"
remote_ref() { awk -v r="$1" '$2 == r { print $1 }' "$WORK/remote"; }

refspecs=()
gh_main="$(remote_ref "refs/heads/$BRANCH")"
if [ -z "$gh_main" ]; then
  log "    ветки $BRANCH на GitHub нет — переношу всю историю"
  refspecs+=("refs/heads/$BRANCH:refs/heads/$BRANCH")
elif [ "$gh_main" != "$src_main" ]; then
  # Копия может только отставать: её коммит должен быть в истории источника.
  if ! { src cat-file -e "$gh_main^{commit}" 2>/dev/null && src merge-base --is-ancestor "$gh_main" "$src_main"; }; then
    die "ветка $BRANCH на GitHub ($gh_main) разошлась с SourceCraft: копию правят только из CI"
  fi
  refspecs+=("refs/heads/$BRANCH:refs/heads/$BRANCH")
fi

# Теги сравниваются по объекту тега (не по коммиту): аннотированный тег с тем же
# именем, но другим сообщением — тоже расхождение.
while read -r sha ref; do
  case "$ref" in refs/tags/*) ;; *) continue ;; esac
  gh_sha="$(remote_ref "$ref")"
  if [ -z "$gh_sha" ]; then
    refspecs+=("$ref:$ref")
  elif [ "$gh_sha" != "$sha" ]; then
    die "тег ${ref#refs/tags/} на GitHub ($gh_sha) не совпадает с SourceCraft ($sha)"
  fi
done < <(src for-each-ref --format='%(objectname) %(refname)' refs/tags)

if [ ${#refspecs[@]} -eq 0 ]; then
  log "==> GitHub уже совпадает с SourceCraft, ничего не делаю"
  exit 0
fi
log "==> На GitHub: ${refspecs[*]%%:*}"
if [ "$DRY_RUN" -eq 1 ]; then
  log "==> --dry-run: push пропущен"
  exit 0
fi
git_gh -C "$WORK/src.git" push --atomic --quiet "$GITHUB_REPO_URL" "${refspecs[@]}"
log "==> Опубликовано на GitHub: $TAG -> $GITHUB_REPO_URL"
