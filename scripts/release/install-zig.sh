#!/usr/bin/env bash
# Ставит закреплённую версию Zig в target/release-tools/ и печатает путь
# к каталогу с бинарником zig в stdout (всё остальное — в stderr).
#
# Zig нужен только как C-компилятор и линкер для cargo-zigbuild: статическая
# сборка под *-unknown-linux-musl для обеих архитектур с одного Linux-хоста
# (см. musl-build.sh). Архив скачивается с ziglang.org и проверяется по SHA-256,
# зашитому в этот скрипт.
#
# Обновление версии: поменять ZIG_VERSION и суммы ниже на значения поля shasum
# из https://ziglang.org/download/index.json и проверить, что версию
# поддерживает закреплённый в musl-build.sh cargo-zigbuild.
set -euo pipefail

ZIG_VERSION="0.15.2"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

expected_sha256() {
  case "$1" in
    x86_64-linux) echo "02aa270f183da276e5b5920b1dac44a63f1a49e55050ebde3aecc9eb82f93239" ;;
    aarch64-linux) echo "958ed7d1e00d0ea76590d27666efbf7a932281b3d7ba0c6b01b0ff26498f667f" ;;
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

[ "$(uname -s)" = Linux ] || die "Zig для релизной сборки ставится только на Linux"
case "$(uname -m)" in
  x86_64 | amd64) host="x86_64-linux" ;;
  aarch64 | arm64) host="aarch64-linux" ;;
  *) die "неподдерживаемая архитектура $(uname -m)" ;;
esac

name="zig-$host-$ZIG_VERSION"
INSTALL_DIR="$ROOT/target/release-tools/$name"
if [ -x "$INSTALL_DIR/zig" ] && [ "$("$INSTALL_DIR/zig" version 2>/dev/null)" = "$ZIG_VERSION" ]; then
  echo "$INSTALL_DIR"
  exit 0
fi

sha="$(expected_sha256 "$host")" || die "нет суммы для $host"
command -v xz >/dev/null 2>&1 || die "нужен xz (пакет xz-utils)"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

log "==> Скачиваю Zig $ZIG_VERSION ($host)"
curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 \
  -o "$tmp/$name.tar.xz" "https://ziglang.org/download/$ZIG_VERSION/$name.tar.xz"

actual="$(sha256_of "$tmp/$name.tar.xz")"
if [ "$actual" != "$sha" ]; then
  log "Zig: SHA-256 не совпадает для $name.tar.xz"
  log "  ожидалось: $sha"
  log "  получено:  $actual"
  exit 1
fi

# Распаковываем в отдельный пустой каталог и переносим целиком: zig ищет
# свою стандартную библиотеку (lib/) рядом с бинарником.
mkdir "$tmp/unpacked"
# --no-same-owner: в архиве владелец uid 1000, а root при распаковке его
# сохраняет. Каталоги чужого uid в target/ раннер CI потом не может удалить
# (уборка рабочего каталога идёт от root без CAP_DAC_OVERRIDE), и задача
# падает на #tear-down-environment.
tar --no-same-owner -xJf "$tmp/$name.tar.xz" -C "$tmp/unpacked"
[ -x "$tmp/unpacked/$name/zig" ] || die "в архиве нет $name/zig"
rm -rf "$INSTALL_DIR"
mkdir -p "$(dirname "$INSTALL_DIR")"
mv "$tmp/unpacked/$name" "$INSTALL_DIR"
log "==> Zig установлен: $INSTALL_DIR"
echo "$INSTALL_DIR"
