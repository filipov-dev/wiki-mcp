#!/usr/bin/env bash
# Поднимает версию workspace перед релизом.
#
#   scripts/release/bump-version.sh X.Y.Z
#
# Меняет version в [workspace.package] корневого Cargo.toml, версии
# path-зависимостей между крейтами workspace (crates/*/Cargo.toml) и записи
# крейтов workspace в Cargo.lock. Сторонние зависимости не обновляются.
# Ничего не коммитит и тегов не ставит: печатает следующие шаги.
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

[ $# -eq 1 ] || { log "usage: $0 X.Y.Z"; exit 2; }
NEW="$1"
if ! printf '%s' "$NEW" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
  die "версия '$NEW' не похожа на X.Y.Z или X.Y.Z-pre (без префикса v)"
fi

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

OLD="$(awk '
  /^\[/ { in_pkg = ($0 == "[workspace.package]"); next }
  in_pkg && /^version[[:space:]]*=/ {
    sub(/^version[[:space:]]*=[[:space:]]*"/, ""); sub(/".*$/, ""); print; exit
  }
' Cargo.toml)"
[ -n "$OLD" ] || die "в Cargo.toml не найдена version в [workspace.package]"
if [ "$OLD" = "$NEW" ]; then
  log "==> Версия уже $NEW, менять нечего"
  exit 0
fi

# Замена через временный файл: sed -i по-разному работает в GNU и BSD.
rewrite() {
  local file="$1" program="$2" tmp
  tmp="$(mktemp "$file.XXXXXX")"
  awk -v old="$OLD" -v new="$NEW" "$program" "$file" > "$tmp"
  if cmp -s "$file" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  # Не mv: mktemp создаёт файл с правами 0600, и они перешли бы на исходный.
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

log "==> Cargo.toml: $OLD -> $NEW"
# shellcheck disable=SC2016 # $0 здесь — переменная awk, а не shell.
rewrite Cargo.toml '
  /^\[/ { in_pkg = ($0 == "[workspace.package]") }
  in_pkg && $0 ~ "^version[[:space:]]*=[[:space:]]*\"" old "\"" { sub("\"" old "\"", "\"" new "\"") }
  { print }
' || die "не удалось заменить версию в Cargo.toml"

# Path-зависимости между крейтами указывают и version: при смене минорной версии
# старое требование ^OLD перестало бы совпадать с новым крейтом.
for manifest in crates/*/Cargo.toml; do
  if rewrite "$manifest" '
    /path[[:space:]]*=[[:space:]]*"\.\.\/wiki-/ { sub("version[[:space:]]*=[[:space:]]*\"" old "\"", "version = \"" new "\"") }
    { print }
  '; then
    log "    $manifest"
  fi
done

log "==> Cargo.lock: только крейты workspace"
# Сначала без сети: записи крейтов workspace обновляются из манифестов.
cargo update --workspace --offline >/dev/null 2>&1 || cargo update --workspace

# Имена крейтов — из секции [package] каждого манифеста.
while IFS= read -r crate; do
  if ! awk -v n="$crate" -v v="$NEW" '
    $0 == "name = \"" n "\"" { getline; if ($0 == "version = \"" v "\"") found = 1 }
    END { exit !found }
  ' Cargo.lock; then
    die "в Cargo.lock у $crate не версия $NEW"
  fi
done < <(awk -F'"' '
  /^\[/ { in_pkg = ($0 == "[package]"); next }
  in_pkg && /^name[[:space:]]*=/ { print $2; in_pkg = 0 }
' crates/*/Cargo.toml)

cat >&2 <<EOF

Версия поднята до $NEW. Дальше:
  1. Проверить: cargo fmt --all --check && cargo clippy --all-targets -- -D warnings && cargo test
  2. Закоммитить Cargo.toml, crates/*/Cargo.toml и Cargo.lock в рабочей ветке задачи,
     открыть PR в main и дождаться зелёного verify.
  3. После merge поставить тег на коммит main и запушить его:
       git fetch origin && git tag -a v$NEW -m "Release v$NEW" origin/main
       git push origin v$NEW
     Тег запускает workflow release в CI. Сам CI тегов не ставит.
EOF
