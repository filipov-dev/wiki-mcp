#!/usr/bin/env bash
# Локальный «релиз» для проверки install.sh без сети (задачи verify).
#
#   scripts/ci/install-fixture.sh <binary> <platform> <out-dir>
#
# В <out-dir>:
#   wiki-mcp-<tag>-<platform>.tar.gz  архив package.sh с этим бинарником;
#   архивы двух других платформ — заглушки (install.sh их не скачивает);
#   SHA256SUMS, assets (формат update-tap.sh --assets-out, адреса file://);
#   installer.tar.gz — ветка install локального bare-репозитория после
#   update-installer.sh, упакованная git archive: так же codeload отдаёт
#   tar.gz ветки, и `tar -xzO | sh` проверяется как у пользователя;
#   tag — тег релиза (v<версия workspace>).
# Тег — текущая версия workspace: package.sh сверяет его с Cargo.toml.
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

[ $# -eq 3 ] || { log "usage: $0 <binary> <platform> <out-dir>"; exit 2; }
BINARY="$1"
PLATFORM="$2"
OUT="$3"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
version="$(sed -n '/^\[workspace.package\]/,/^\[/ s/^version = "\(.*\)"$/\1/p' "$ROOT/Cargo.toml")"
[ -n "$version" ] || die "не нашёл версию workspace в Cargo.toml"
TAG="v$version"

rm -rf "$OUT"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

if command -v sha256sum >/dev/null 2>&1; then
  sha256_of() { sha256sum "$1" | cut -d' ' -f1; }
else
  sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
fi

log "==> Архив $PLATFORM ($TAG)"
bash "$ROOT/scripts/release/package.sh" "$TAG" "$PLATFORM" "$BINARY" "$OUT" >/dev/null

names=()
for p in macos-universal linux-x86_64 linux-aarch64; do
  name="wiki-mcp-$TAG-$p.tar.gz"
  names+=("$name")
  [ -f "$OUT/$name" ] || printf 'placeholder for %s\n' "$p" > "$OUT/$name"
done
for name in "${names[@]}"; do
  printf '%s  %s\n' "$(sha256_of "$OUT/$name")" "$name"
done | LC_ALL=C sort -k2 > "$OUT/SHA256SUMS"

: > "$OUT/assets"
for name in "${names[@]}"; do
  printf '%s %s file://%s/%s\n' "$name" "$(sha256_of "$OUT/$name")" "$OUT" "$name" >> "$OUT/assets"
done
printf 'SHA256SUMS - file://%s/SHA256SUMS\n' "$OUT" >> "$OUT/assets"

log "==> update-installer.sh в локальный bare-репозиторий"
bare="$OUT/public.git"
git init --quiet --bare "$bare"
export RELEASE_AUTHOR_NAME="install test" RELEASE_AUTHOR_EMAIL="install-test@example.invalid"
INSTALL_REPO_URL="$bare" bash "$ROOT/scripts/release/update-installer.sh" "$TAG" "$OUT/assets" --allow-file-urls
# Повтор с теми же ассетами ничего не меняет.
before="$(git -C "$bare" rev-parse refs/heads/install)"
INSTALL_REPO_URL="$bare" bash "$ROOT/scripts/release/update-installer.sh" "$TAG" "$OUT/assets" --allow-file-urls
[ "$(git -C "$bare" rev-parse refs/heads/install)" = "$before" ] || die "повтор update-installer.sh создал новый коммит"
[ "$(git -C "$bare" ls-tree --name-only refs/heads/install)" = install.sh ] \
  || die "в ветке install должен быть только install.sh"

git -C "$bare" archive --format=tar.gz --prefix="wiki-mcp-install/" refs/heads/install > "$OUT/installer.tar.gz"
printf '%s\n' "$TAG" > "$OUT/tag"
log "==> Готово: $OUT"
