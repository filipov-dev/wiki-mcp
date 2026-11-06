#!/usr/bin/env bash
# Публикация кода релиза в публичный репозиторий.
#
#   scripts/release/sync-public.sh <tag> [--dry-run]
#
# Шаги: проверяет, что тега ещё нет в публичном репозитории (если есть — выход
# с кодом 0 без изменений), экспортирует дерево тега через export-public.sh,
# клонирует публичный репозиторий, заменяет его рабочее дерево экспортом
# (.git сохраняется), делает один коммит "Release <tag>" поверх ветки,
# ставит аннотированный тег и пушит ветку и тег атомарно, без force.
# --dry-run делает всё, кроме push, и печатает итоговое дерево.
#
# Переменные окружения:
#   PUBLIC_REPO_URL      адрес публичного репозитория
#                        (по умолчанию https://git.sourcecraft.dev/filipov-dev/wiki-mcp.git;
#                        для проверки можно указать путь к локальному bare-репозиторию)
#   PUBLIC_REPO_BRANCH   ветка публичного репозитория (по умолчанию main)
#   PUBLIC_REPO_TOKEN    персональный токен SourceCraft с правом push в публичный
#                        репозиторий; нужен для https без --dry-run. Передаётся
#                        git только через GIT_ASKPASS: не попадает ни в URL,
#                        ни в аргументы процессов, ни в git config.
#   RELEASE_AUTHOR_NAME  автор коммита и тега (по умолчанию "wiki-mcp release bot")
#   RELEASE_AUTHOR_EMAIL почта автора (по умолчанию noreply@wiki-mcp.invalid)
#   SOURCE_REF           коммит-источник вместо refs/tags/<tag>; в CI по умолчанию
#                        берётся SOURCECRAFT_COMMIT_SHA, если тег не получен локально.
#
# Первый релиз в пустой репозиторий создаёт ветку PUBLIC_REPO_BRANCH; если
# у репозитория не задана ветка по умолчанию, её выбирают в настройках вручную.
set +x
set -euo pipefail

usage() {
  echo "usage: $0 <tag> [--dry-run]" >&2
  exit 2
}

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

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PUBLIC_REPO_URL="${PUBLIC_REPO_URL:-https://git.sourcecraft.dev/filipov-dev/wiki-mcp.git}"
PUBLIC_REPO_BRANCH="${PUBLIC_REPO_BRANCH:-main}"
RELEASE_AUTHOR_NAME="${RELEASE_AUTHOR_NAME:-wiki-mcp release bot}"
RELEASE_AUTHOR_EMAIL="${RELEASE_AUTHOR_EMAIL:-noreply@wiki-mcp.invalid}"

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }
git_src() { git -c safe.directory="$ROOT" -C "$ROOT" "$@"; }

# Только релизные теги вида v1.2.3 и v1.2.3-rc.1: имя тега попадает в
# сообщение коммита и в refspec, лишние символы там не нужны.
if ! printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
  die "тег '$TAG' не похож на релизный (ожидается vX.Y.Z или vX.Y.Z-pre)"
fi

# --- Коммит-источник ---------------------------------------------------------
if [ -z "${SOURCE_REF:-}" ]; then
  if git_src rev-parse --verify -q "refs/tags/$TAG^{commit}" >/dev/null; then
    SOURCE_REF="refs/tags/$TAG"
  elif [ "${SOURCECRAFT_COMMIT_REF:-}" = "refs/tags/$TAG" ] && [ -n "${SOURCECRAFT_COMMIT_SHA:-}" ]; then
    # CI запущен этим тегом, но сам тег в checkout не попал.
    SOURCE_REF="$SOURCECRAFT_COMMIT_SHA"
  else
    die "тег $TAG не найден локально, и SOURCECRAFT_COMMIT_REF не указывает на него"
  fi
fi
SOURCE_COMMIT="$(git_src rev-parse --verify -q "${SOURCE_REF}^{commit}")" \
  || die "не найден коммит для $SOURCE_REF"
# Дата релизного коммита — дата исходного коммита: повторный запуск даёт тот же результат.
SOURCE_DATE="$(git_src log -1 --format=%cI "$SOURCE_COMMIT")"

# --- Аутентификация ----------------------------------------------------------
WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

export GIT_TERMINAL_PROMPT=0
# URL печатается в лог, поэтому учётные данные в нём запрещены.
if printf '%s' "$PUBLIC_REPO_URL" | grep -Eq '^[a-z]+://[^/@]*:[^/@]*@'; then
  die "PUBLIC_REPO_URL не должен содержать пароль или токен; используйте PUBLIC_REPO_TOKEN"
fi
case "$PUBLIC_REPO_URL" in
  https://*)
    if [ -n "${PUBLIC_REPO_TOKEN:-}" ]; then
      # SourceCraft принимает персональный токен как пароль при любом имени
      # пользователя. Помощник читает токен из окружения процесса: в файле
      # и в аргументах его нет.
      cat >"$WORK/askpass.sh" <<'ASKPASS'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "release-bot" ;;
  *) printf '%s\n' "$PUBLIC_REPO_TOKEN" ;;
esac
ASKPASS
      chmod 0700 "$WORK/askpass.sh"
      export GIT_ASKPASS="$WORK/askpass.sh"
      export PUBLIC_REPO_TOKEN
    elif [ "$DRY_RUN" -eq 0 ]; then
      die "для push в $PUBLIC_REPO_URL нужен PUBLIC_REPO_TOKEN"
    fi
    ;;
esac
# Общие настройки git для публичного клона: без глобальных хелперов
# учётных данных (чтобы токен никуда не сохранился), без хуков и подписи.
git_pub() {
  git -c credential.helper= -c core.hooksPath=/dev/null \
    -c commit.gpgsign=false -c tag.gpgsign=false "$@"
}

# --- Тег уже опубликован? ----------------------------------------------------
log "==> Проверяю тег $TAG в $PUBLIC_REPO_URL"
remote_tags="$(git_pub ls-remote --tags "$PUBLIC_REPO_URL" "refs/tags/$TAG")" \
  || die "не удалось прочитать $PUBLIC_REPO_URL"
if [ -n "$remote_tags" ]; then
  log "==> Тег $TAG уже есть в публичном репозитории, ничего не делаю"
  exit 0
fi

# --- Экспорт -----------------------------------------------------------------
bash "$ROOT/scripts/release/export-public.sh" "$TAG" "$WORK/export" --source-ref "$SOURCE_COMMIT"

# --- Клон публичного репозитория ---------------------------------------------
log "==> Клонирую публичный репозиторий"
git_pub clone --quiet "$PUBLIC_REPO_URL" "$WORK/public" 2>&1 \
  | grep -v 'cloned an empty repository' >&2 || true
[ -d "$WORK/public/.git" ] || die "не удалось клонировать $PUBLIC_REPO_URL"
pub() { git_pub -C "$WORK/public" "$@"; }

if pub rev-parse --verify -q "refs/remotes/origin/$PUBLIC_REPO_BRANCH" >/dev/null; then
  pub checkout --quiet -B "$PUBLIC_REPO_BRANCH" "origin/$PUBLIC_REPO_BRANCH"
else
  # Пустой репозиторий: первая публикация начинает историю ветки с нуля.
  log "    ветки $PUBLIC_REPO_BRANCH нет — первый релиз"
  pub symbolic-ref HEAD "refs/heads/$PUBLIC_REPO_BRANCH"
fi

# --- Замена дерева -----------------------------------------------------------
find "$WORK/public" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
cp -R "$WORK/export/." "$WORK/public/"
pub add --all

export GIT_AUTHOR_NAME="$RELEASE_AUTHOR_NAME"
export GIT_AUTHOR_EMAIL="$RELEASE_AUTHOR_EMAIL"
export GIT_COMMITTER_NAME="$RELEASE_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$RELEASE_AUTHOR_EMAIL"
export GIT_AUTHOR_DATE="$SOURCE_DATE"
export GIT_COMMITTER_DATE="$SOURCE_DATE"

# --allow-empty: у каждого релиза свой коммит, даже если код не менялся.
pub commit --quiet --allow-empty --no-verify -m "Release $TAG"
pub tag -a "$TAG" -m "Release $TAG"

log "==> Релизный коммит:"
pub log -1 --stat --format='%H%n%an <%ae>%n%ad%n%n    %s%n' >&2

if [ "$DRY_RUN" -eq 1 ]; then
  log "==> --dry-run: push пропущен. Дерево публичного репозитория:"
  pub ls-tree -r --name-only HEAD >&2
  exit 0
fi

log "==> Push $PUBLIC_REPO_BRANCH и $TAG"
pub push --atomic --quiet origin \
  "refs/heads/$PUBLIC_REPO_BRANCH:refs/heads/$PUBLIC_REPO_BRANCH" \
  "refs/tags/$TAG:refs/tags/$TAG"
log "==> Опубликовано: $TAG -> $PUBLIC_REPO_URL"
