#!/usr/bin/env bash
# Сборка SHA256SUMS из сумм, которые прислали задачи сборки.
#
#   scripts/release/write-checksums.sh <tag> <out-dir> <platform>=<sha256>...
#
# В CI архивы остаются в задачах, где собраны (артефакты SourceCraft CI не
# передаются между задачами), а сумма каждого приходит в задачу публикации
# через outputs задачи. Скрипт пишет <out-dir>/SHA256SUMS в формате sha256sum,
# строки отсортированы по имени архива. Нужны все четыре платформы; архивы
# Linux и macOS — .tar.gz, Windows — .zip.
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

[ $# -ge 3 ] || { log "usage: $0 <tag> <out-dir> <platform>=<sha256>..."; exit 2; }
TAG="$1"
OUT="$2"
shift 2

REQUIRED=(linux-aarch64 linux-x86_64 macos-universal windows-x86_64)

lines=()
seen=" "
for pair in "$@"; do
  platform="${pair%%=*}"
  sum="${pair#*=}"
  case " ${REQUIRED[*]} " in
    *" $platform "*) ;;
    *) die "неизвестная платформа '$platform'" ;;
  esac
  case "$seen" in
    *" $platform "*) die "платформа $platform указана дважды" ;;
  esac
  printf '%s' "$sum" | grep -Eq '^[0-9a-f]{64}$' \
    || die "для $platform нет корректной SHA-256 (получено '$sum')"
  seen="$seen$platform "
  case "$platform" in
    windows-*) ext=zip ;;
    *) ext=tar.gz ;;
  esac
  lines+=("$sum  wiki-mcp-$TAG-$platform.$ext")
done
for platform in "${REQUIRED[@]}"; do
  case "$seen" in
    *" $platform "*) ;;
    *) die "нет суммы для $platform" ;;
  esac
done

mkdir -p "$OUT"
printf '%s\n' "${lines[@]}" | LC_ALL=C sort -k2 > "$OUT/SHA256SUMS"
log "==> $OUT/SHA256SUMS"
cat "$OUT/SHA256SUMS" >&2
