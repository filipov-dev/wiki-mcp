#!/usr/bin/env bash
# Статическая сборка wiki-mcp под Linux (musl) в Docker-образе
# rust:<версия>-bookworm. Используется в релизе (linux-build.sh) и в verify.
#
#   scripts/release/musl-build.sh <x86_64|aarch64> <out-dir>
#
# Кладёт бинарник в <out-dir>/wiki-mcp и печатает его путь в stdout
# (всё остальное — в stderr).
#
# Способ сборки: cargo-zigbuild с Zig в роли C-компилятора и линкера для
# обеих архитектур на любом Linux-хосте. Rust для *-linux-musl сам несёт
# статическую musl (crt и libc.a в rust-std), а Zig даёт кросс-компилятор C
# для aws-lc-sys (rustls) без отдельного musl-тулчейна под каждую архитектуру.
# libdbus и OpenSSL не нужны: keyring работает с Secret Service через zbus
# (чистый Rust), поэтому бинарник не зависит ни от одной разделяемой библиотеки.
#
# После сборки проверяется, что ELF собран под нужную архитектуру и не
# требует динамического загрузчика и библиотек (нет PT_INTERP и DT_NEEDED).
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

# Закреплённая версия: поддерживает Zig из install-zig.sh.
CARGO_ZIGBUILD_VERSION="0.24.0"

[ $# -eq 2 ] || { log "usage: $0 <x86_64|aarch64> <out-dir>"; exit 2; }
ARCH="$1"
OUT="$2"

cd "$(dirname "$0")/../.."
ROOT="$(pwd)"
BIN_NAME="wiki-mcp"

case "$ARCH" in
  x86_64) RUST_TARGET=x86_64-unknown-linux-musl; ELF_MACHINE="X86-64" ;;
  aarch64) RUST_TARGET=aarch64-unknown-linux-musl; ELF_MACHINE="AArch64" ;;
  *) die "неизвестная архитектура '$ARCH' (x86_64 или aarch64)" ;;
esac
command -v readelf >/dev/null 2>&1 || die "нужен readelf (binutils)"

log "==> Тулчейн из rust-toolchain.toml"
rustup toolchain install --profile minimal >&2
rustup target add "$RUST_TARGET" >&2
rustc --version >&2
cargo --version >&2

ZIG_DIR="$(bash "$ROOT/scripts/release/install-zig.sh")"
export PATH="$ZIG_DIR:$PATH"
log "    zig $(zig version)"

TOOLS_ROOT="$ROOT/target/release-tools/cargo-zigbuild-$CARGO_ZIGBUILD_VERSION"
if ! "$TOOLS_ROOT/bin/cargo-zigbuild" --version 2>/dev/null | grep -q " $CARGO_ZIGBUILD_VERSION\$"; then
  log "==> cargo install cargo-zigbuild $CARGO_ZIGBUILD_VERSION"
  cargo install --locked --quiet --version "$CARGO_ZIGBUILD_VERSION" \
    --root "$TOOLS_ROOT" cargo-zigbuild >&2
fi
export PATH="$TOOLS_ROOT/bin:$PATH"

log "==> cargo zigbuild --release --locked --target $RUST_TARGET"
# Символы в релизном бинарнике не нужны: без них он заметно меньше.
# Профиль в Cargo.toml не меняется, strip включается только здесь.
export CARGO_PROFILE_RELEASE_STRIP=symbols
cargo zigbuild --release --locked --target "$RUST_TARGET" -p "$BIN_NAME" >&2
binary="target/$RUST_TARGET/release/$BIN_NAME"
[ -f "$binary" ] || die "бинарник не найден: $binary"

log "==> Проверка бинарника"
machine="$(readelf -h "$binary" | awk -F: '/Machine:/ { gsub(/^[ \t]+/, "", $2); print $2 }')"
case "$machine" in
  *"$ELF_MACHINE"*) log "    ELF: $machine" ;;
  *) die "бинарник собран не для $ARCH: $machine" ;;
esac
if readelf -lW "$binary" | grep -q 'INTERP'; then
  die "бинарник требует динамический загрузчик (PT_INTERP), а должен быть статическим"
fi
needed="$(readelf -dW "$binary" | awk '/\(NEEDED\)/ { print $NF }')"
[ -z "$needed" ] || die "бинарник зависит от разделяемых библиотек: $needed"
log "    статический: нет PT_INTERP и DT_NEEDED"
case "$(uname -m)" in
  x86_64 | amd64) host_arch=x86_64 ;;
  aarch64 | arm64) host_arch=aarch64 ;;
  *) host_arch="" ;;
esac
if [ "$host_arch" = "$ARCH" ]; then
  "$binary" --version >&2
fi

mkdir -p "$OUT"
install -m 0755 "$binary" "$OUT/$BIN_NAME"
echo "$OUT/$BIN_NAME"
