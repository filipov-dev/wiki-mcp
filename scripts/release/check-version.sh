#!/usr/bin/env bash
# Проверка релизного тега против версии workspace.
#
#   scripts/release/check-version.sh <tag>
#
# Тег vX.Y.Z (или vX.Y.Z-pre) должен совпадать с `version` из [workspace.package]
# корневого Cargo.toml. Иначе — ненулевой код выхода: релиз останавливается
# до публикации кода и сборок. Версию поднимает scripts/release/bump-version.sh.
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

[ $# -eq 1 ] || { log "usage: $0 <tag>"; exit 2; }
TAG="$1"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# Тот же формат, что в sync-public.sh: имя тега попадает в имена файлов и URL API.
if ! printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
  die "тег '$TAG' не похож на релизный (ожидается vX.Y.Z или vX.Y.Z-pre)"
fi

# Версия из секции [workspace.package]; строки version в других секциях не учитываются.
version="$(awk '
  /^\[/ { in_pkg = ($0 == "[workspace.package]"); next }
  in_pkg && /^version[[:space:]]*=/ {
    sub(/^version[[:space:]]*=[[:space:]]*"/, ""); sub(/".*$/, ""); print; exit
  }
' "$ROOT/Cargo.toml")"
[ -n "$version" ] || die "в Cargo.toml не найдена version в [workspace.package]"

if [ "v$version" != "$TAG" ]; then
  die "тег $TAG не совпадает с версией workspace $version; поднимите версию через scripts/release/bump-version.sh"
fi
log "==> Версия $version совпадает с тегом $TAG"
