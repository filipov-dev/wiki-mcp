#!/usr/bin/env bash
# Ставит закреплённую версию gitleaks в target/release-tools/ и печатает путь
# к бинарнику в stdout (всё остальное — в stderr).
#
# Архив скачивается с GitHub Releases и проверяется по SHA-256, зашитому
# в этот скрипт. Файл checksums.txt из того же релиза не используется: он
# лежит рядом с архивом и не защищает от подмены релиза.
#
# Обновление версии: поменять GITLEAKS_VERSION и все суммы ниже на значения из
# https://github.com/gitleaks/gitleaks/releases/download/v<версия>/gitleaks_<версия>_checksums.txt
set -euo pipefail

GITLEAKS_VERSION="8.30.1"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
INSTALL_DIR="$ROOT/target/release-tools/gitleaks-$GITLEAKS_VERSION"
BIN="$INSTALL_DIR/gitleaks"

log() { printf '%s\n' "$*" >&2; }

expected_sha256() {
  case "$1" in
    linux_x64) echo "551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb" ;;
    linux_arm64) echo "e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080" ;;
    darwin_x64) echo "dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709" ;;
    darwin_arm64) echo "b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5" ;;
    *) return 1 ;;
  esac
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

if [ -x "$BIN" ] && "$BIN" version 2>/dev/null | grep -qx "v\{0,1\}$GITLEAKS_VERSION"; then
  echo "$BIN"
  exit 0
fi

case "$(uname -s)" in
  Linux) os="linux" ;;
  Darwin) os="darwin" ;;
  *) log "gitleaks: неподдерживаемая ОС $(uname -s)"; exit 1 ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch="x64" ;;
  aarch64 | arm64) arch="arm64" ;;
  *) log "gitleaks: неподдерживаемая архитектура $(uname -m)"; exit 1 ;;
esac
platform="${os}_${arch}"
sha="$(expected_sha256 "$platform")" || { log "gitleaks: нет суммы для $platform"; exit 1; }

archive="gitleaks_${GITLEAKS_VERSION}_${platform}.tar.gz"
url="https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/${archive}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

log "==> Скачиваю gitleaks $GITLEAKS_VERSION ($platform)"
curl --proto '=https' --tlsv1.2 -fsSL --retry 3 -o "$tmp/$archive" "$url"

actual="$(sha256_of "$tmp/$archive")"
if [ "$actual" != "$sha" ]; then
  log "gitleaks: SHA-256 не совпадает для $archive"
  log "  ожидалось: $sha"
  log "  получено:  $actual"
  exit 1
fi

# Распаковываем в отдельный пустой каталог и берём только бинарник.
mkdir -p "$tmp/unpacked"
tar -xzf "$tmp/$archive" -C "$tmp/unpacked" gitleaks
mkdir -p "$INSTALL_DIR"
install -m 0755 "$tmp/unpacked/gitleaks" "$BIN"
log "==> gitleaks установлен: $BIN"
echo "$BIN"
