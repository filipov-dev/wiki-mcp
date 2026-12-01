#!/usr/bin/env bash
# Экспорт публичной копии кода на релизный тег.
#
#   scripts/release/export-public.sh <tag> <out-dir> [--source-ref <rev>]
#
# Берёт дерево коммита тега через `git archive` (рабочая копия не используется,
# незакоммиченные файлы не попадут), копирует только пути из белого списка,
# затем страховочно удаляет запрещённые имена и проверяет результат:
#   1. в дереве нет запрещённых файлов и симлинков, есть файлы для сборки;
#   2. в текстах нет ссылок на внутреннюю инфраструктуру (см. LEAK_PATTERNS);
#   3. gitleaks не находит секретов.
# Любое нарушение — ненулевой код выхода; <out-dir> при этом остаётся для разбора.
#
# --source-ref нужен в CI: там тег может не быть получен локально, и дерево
# берётся по SHA коммита, на который указывает тег.
#
# Спецификация. crates/wiki-api/spec/ публикуется целиком: снимок официальной
# спецификации (wiki.upstream.json), файл-дополнение (overlay.json), скрипт
# объединения (build_openapi.py), результат (wiki.openapi.json, его читает
# build.rs) и README.md с описанием. Без них публичный код не собирается или
# не пересобирает спецификацию, поэтому они в REQUIRED_FILES. Проверка
# отставания снимка (spec_drift.py) для сборки не нужна и публикуется вместе
# с каталогом, без отдельной проверки.
set -euo pipefail

usage() {
  echo "usage: $0 <tag> <out-dir> [--source-ref <rev>]" >&2
  exit 2
}

[ $# -ge 2 ] || usage
TAG="$1"
OUT="$2"
shift 2
SOURCE_REF=""
while [ $# -gt 0 ]; do
  case "$1" in
    --source-ref) [ $# -ge 2 ] || usage; SOURCE_REF="$2"; shift 2 ;;
    *) usage ;;
  esac
done

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# В Docker-кубе CI каталог репозитория может принадлежать другому uid:
# safe.directory из командной строки снимает проверку владельца только для него.
git_src() { git -c safe.directory="$ROOT" -C "$ROOT" "$@"; }

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

# --- Белый список: только эти пути из корня репозитория попадают наружу. -----
# Новый публичный файл или каталог нужно добавить сюда явно.
REQUIRED_PATHS=(
  Cargo.toml
  Cargo.lock
  crates
  docker
  http.example.toml
  README.md
  LICENSE-MIT
  LICENSE-APACHE
  install.sh
  rust-toolchain.toml
)
OPTIONAL_PATHS=(
  docs
  Dockerfile
  compose.yaml
  .gitignore
  .dockerignore
  .env.example
)

# Файлы, без которых публичный код не собирается: проверяются после экспорта.
REQUIRED_FILES=(
  crates/wiki-api/Cargo.toml
  crates/wiki-mcp-core/Cargo.toml
  crates/wiki-mcp/Cargo.toml
  crates/wiki-api/spec/README.md
  crates/wiki-api/spec/build_openapi.py
  crates/wiki-api/spec/overlay.json
  crates/wiki-api/spec/wiki.openapi.json
  crates/wiki-api/spec/wiki.upstream.json
)

# --- Чёрный список имён: удаляются на любой глубине после копирования. -------
# Файлы: инструкции агентов и локальные env-файлы (кроме .env.example).
BLACKLIST_FILE_NAMES=(AGENTS.md CLAUDE.md .env .envrc)
BLACKLIST_FILE_GLOBS=('.env.*')
BLACKLIST_FILE_KEEP=(.env.example)
# Каталоги: настройки агентов, CI и локальные планы.
BLACKLIST_DIR_NAMES=(.claude .sourcecraft .plans)

# --- Признаки утечки внутреннего контекста в текстах (grep -E). --------------
# Каждая строка: <описание>|<разрешённые пути>|<регулярное выражение>.
# Совпадение вне разрешённых путей — ошибка. Разрешённые пути — префиксы путей
# от корня экспорта через пробел (пусто — нигде).
#
# Проект — клиент Wiki, поэтому сам Wiki упоминать можно: API-хост
# api.wiki.yandex.net, интерфейс wiki.yandex.ru, справочник на
# yandex.ru/support/wiki. Запрещены ссылки на Wiki самого проекта (раздел
# homepage/mcp), на его Tracker (задачи и доски; Tracker проекту как клиенту
# Wiki не нужен вовсе), ключи задач и имя приватного репозитория — где угодно,
# включая спецификацию. Если в новом снимке спецификации Wiki появится
# законная ссылка на Tracker, сузьте шаблон, а не исключайте файл.
LEAK_PATTERNS=(
  'инструкции агентов||AGENTS\.md|CLAUDE\.md'
  'конфигурация CI||(^|[^[:alnum:]])\.sourcecraft(/|[^[:alnum:].-]|$)'
  'Tracker проекта||agile/board|[Tt]racker\.yandex'
  'Wiki проекта||homepage/mcp'
  'ключ задачи Tracker||(^|[^[:alnum:]_-])MCP-[0-9]+'
  'приватный репозиторий||wiki-mcp-server'
)

# --- Источник ----------------------------------------------------------------
if [ -z "$SOURCE_REF" ]; then
  SOURCE_REF="refs/tags/$TAG"
fi
COMMIT="$(git_src rev-parse --verify -q "${SOURCE_REF}^{commit}")" \
  || die "не найден коммит для $SOURCE_REF"
log "==> Экспорт $TAG (коммит $COMMIT)"

if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then
  die "каталог $OUT не пуст"
fi
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

# --- Копирование по белому списку --------------------------------------------
paths=()
for p in "${REQUIRED_PATHS[@]}"; do
  git_src cat-file -e "$COMMIT:$p" 2>/dev/null || die "в $TAG нет обязательного пути $p"
  paths+=("$p")
done
for p in "${OPTIONAL_PATHS[@]}"; do
  if git_src cat-file -e "$COMMIT:$p" 2>/dev/null; then
    paths+=("$p")
  fi
done

git_src archive --format=tar "$COMMIT" -- "${paths[@]}" | tar -xf - -C "$OUT"

# --- Чёрный список -----------------------------------------------------------
find_blacklisted() {
  local args=() name
  for name in "${BLACKLIST_DIR_NAMES[@]}"; do
    args+=(-o \( -type d -name "$name" \))
  done
  for name in "${BLACKLIST_FILE_NAMES[@]}" "${BLACKLIST_FILE_GLOBS[@]}"; do
    args+=(-o \( ! -type d -name "$name" \))
  done
  local keep=()
  for name in "${BLACKLIST_FILE_KEEP[@]}"; do
    keep+=(! -name "$name")
  done
  # Первый "-o" лишний: убираем его.
  find "$OUT" -mindepth 1 \( "${args[@]:1}" \) "${keep[@]}" -prune -print
}

while IFS= read -r victim; do
  [ -n "$victim" ] || continue
  log "    удаляю ${victim#"$OUT"/}"
  rm -rf -- "$victim"
done < <(find_blacklisted)
# Каталоги, в которых были только запрещённые файлы (например, docs/ с одним AGENTS.md).
find "$OUT" -mindepth 1 -type d -empty -delete

# --- Проверки ----------------------------------------------------------------
fail=0

log "==> Проверка: запрещённые файлы"
left="$(find_blacklisted)"
if [ -n "$left" ]; then
  log "  остались запрещённые файлы:"
  printf '    %s\n' "$left" >&2
  fail=1
fi

log "==> Проверка: обязательные файлы"
for p in "${REQUIRED_FILES[@]}"; do
  if [ ! -f "$OUT/$p" ]; then
    log "  нет $p: без него публичный код не собирается"
    fail=1
  fi
done

log "==> Проверка: симлинки"
links="$(find "$OUT" -type l)"
if [ -n "$links" ]; then
  log "  симлинки в экспорте запрещены:"
  printf '    %s\n' "$links" >&2
  fail=1
fi

log "==> Проверка: ссылки на внутреннюю инфраструктуру"
for entry in "${LEAK_PATTERNS[@]}"; do
  desc="${entry%%|*}"
  rest="${entry#*|}"
  allow="${rest%%|*}"
  regex="${rest#*|}"
  # -I: бинарные файлы пропускаем. Регистр учитывается: иначе ключ задачи
  # совпал бы с именами вроде wiki-mcp-0.1.0.
  rc=0
  hits="$(cd "$OUT" && grep -rnIE -- "$regex" .)" || rc=$?
  [ "$rc" -le 1 ] || die "grep не смог проверить экспорт (код $rc)"
  if [ -n "$hits" ] && [ -n "$allow" ]; then
    # Строки grep: ./<путь>:<строка>:<текст>. Пути с разрешённым префиксом пропускаем.
    hits="$(printf '%s\n' "$hits" | awk -v allow="$allow" '
      BEGIN { n = split(allow, prefixes, " ") }
      { path = substr($0, 3); for (i = 1; i <= n; i++) if (index(path, prefixes[i]) == 1) next; print }
    ')"
  fi
  if [ -n "$hits" ]; then
    log "  найдено ($desc):"
    # Строки спецификации бывают очень длинными: в лог — только начало.
    printf '%s\n' "$hits" | cut -c1-300 | sed 's/^/    /' >&2
    fail=1
  fi
done

log "==> Проверка: gitleaks"
GITLEAKS="$(bash "$ROOT/scripts/release/install-gitleaks.sh")"
# --verbose печатает файл и правило каждой находки, --redact скрывает само значение.
if ! "$GITLEAKS" dir "$OUT" --no-banner --no-color --verbose --redact --exit-code 1 >&2; then
  log "  gitleaks нашёл возможные секреты"
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  die "экспорт $TAG не прошёл проверки, публикация запрещена"
fi

count="$(find "$OUT" -type f | wc -l | tr -d ' ')"
log "==> Экспорт готов: $OUT ($count файлов)"
