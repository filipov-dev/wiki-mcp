#!/usr/bin/env bash
# Упаковка собранного бинарника в релизный архив.
#
#   scripts/release/package.sh <tag> <platform> <binary> <out-dir>
#
# Создаёт <out-dir>/wiki-mcp-<tag>-<platform>.tar.gz с одним каталогом
# wiki-mcp-<tag>-<platform>/: бинарник wiki-mcp, README.md,
# LICENSE-MIT и LICENSE-APACHE. Владелец файлов в архиве — root (0:0), без
# расширенных атрибутов macOS.
#
# В stdout печатает строку в формате sha256sum ("<sha256>  <имя архива>").
# Если задан SOURCECRAFT_OUTPUT (куб SourceCraft CI), дописывает туда
# SHA256=<sha256>: из этого значения задача публикации собирает SHA256SUMS.
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

[ $# -eq 4 ] || { log "usage: $0 <tag> <platform> <binary> <out-dir>"; exit 2; }
TAG="$1"
PLATFORM="$2"
BINARY="$3"
OUT="$4"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BIN_NAME="wiki-mcp"

case "$PLATFORM" in
  macos-universal | linux-x86_64 | linux-aarch64) ;;
  *) die "неизвестная платформа '$PLATFORM' (macos-universal, linux-x86_64, linux-aarch64)" ;;
esac
[ -f "$BINARY" ] || die "бинарник не найден: $BINARY"
bash "$ROOT/scripts/release/check-version.sh" "$TAG"

name="$BIN_NAME-$TAG-$PLATFORM"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
archive="$OUT/$name.tar.gz"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/$name"
cp "$BINARY" "$stage/$name/$BIN_NAME"
chmod 0755 "$stage/$name/$BIN_NAME"
for doc in README.md LICENSE-MIT LICENSE-APACHE; do
  cp "$ROOT/$doc" "$stage/$name/$doc"
  chmod 0644 "$stage/$name/$doc"
done

log "==> Архив $archive"
if tar --version 2>/dev/null | grep -q 'GNU tar'; then
  tar -C "$stage" --sort=name --owner=0 --group=0 --numeric-owner \
    -cf - "$name" | gzip -9n > "$archive"
else
  # bsdtar (macOS): без AppleDouble-файлов ._* и расширенных атрибутов,
  # иначе в архив попадут com.apple.provenance и подобные метки.
  COPYFILE_DISABLE=1 tar -C "$stage" --no-mac-metadata --no-xattrs \
    --uid 0 --gid 0 --uname root --gname root \
    -cf - "$name" | gzip -9n > "$archive"
fi

listing="$(tar -tzf "$archive" | LC_ALL=C sort)"
expected="$(printf '%s\n' "$name/" "$name/$BIN_NAME" "$name/LICENSE-APACHE" "$name/LICENSE-MIT" "$name/README.md" | LC_ALL=C sort)"
[ "$listing" = "$expected" ] || die "неожиданное содержимое архива:
$listing"

if command -v sha256sum >/dev/null 2>&1; then
  sum="$(sha256sum "$archive" | cut -d' ' -f1)"
else
  sum="$(shasum -a 256 "$archive" | cut -d' ' -f1)"
fi
log "    sha256 $sum"
if [ -n "${SOURCECRAFT_OUTPUT:-}" ]; then
  printf 'SHA256=%s\n' "$sum" >> "$SOURCECRAFT_OUTPUT"
fi
printf '%s  %s\n' "$sum" "$name.tar.gz"
