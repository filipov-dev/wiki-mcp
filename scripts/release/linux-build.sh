#!/usr/bin/env bash
# Релизная сборка wiki-mcp для Linux и упаковка архива.
#
#   scripts/release/linux-build.sh <tag> <x86_64|aarch64> <out-dir>
#
# Бинарник статический (musl, см. musl-build.sh): не зависит от версии glibc
# и от libdbus, поэтому работает в Alpine, distroless, slim-образах и на
# старых дистрибутивах. Обе архитектуры собираются на любом Linux-хосте
# (Docker-образ rust:<версия>-bookworm), кросс-сборка не требует пакетов
# целевой архитектуры.
#
# Архив — wiki-mcp-<tag>-linux-<arch>.tar.gz: те же имена платформ ждут
# формула Homebrew, update-tap.sh и install.sh.
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }

[ $# -eq 3 ] || { log "usage: $0 <tag> <x86_64|aarch64> <out-dir>"; exit 2; }
TAG="$1"
ARCH="$2"
OUT="$3"

cd "$(dirname "$0")/../.."
ROOT="$(pwd)"

bash "$ROOT/scripts/release/check-version.sh" "$TAG"

binary="$(bash "$ROOT/scripts/release/musl-build.sh" "$ARCH" "target/musl-$ARCH")"

bash "$ROOT/scripts/release/package.sh" "$TAG" "linux-$ARCH" "$binary" "$OUT"
