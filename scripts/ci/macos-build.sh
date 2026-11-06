#!/usr/bin/env bash
# Пробная сборка universal-бинарника wiki-mcp на self-hosted macOS-раннере.
# Без подписи: её делает scripts/release/macos-sign.sh. sudo не используется: rustup
# ставится в домашний каталог пользователя, под которым работает раннер.
set -euo pipefail

cd "$(dirname "$0")/../.."

BIN_NAME="wiki-mcp"
TARGETS=(aarch64-apple-darwin x86_64-apple-darwin)
UNIVERSAL_DIR="target/universal-apple-darwin/release"

# rustup ставим в каталоги по умолчанию: ~/.rustup и ~/.cargo.
export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"

# Нужен именно rustup: Homebrew-Rust без rustup не умеет добавлять
# второй target для кросс-сборки x86_64.
if [ -f "$CARGO_HOME/env" ]; then
  # shellcheck disable=SC1091
  . "$CARGO_HOME/env"
fi
if ! command -v rustup >/dev/null 2>&1; then
  echo "==> rustup не найден, ставлю для пользователя $(id -un)"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
    | sh -s -- -y --no-modify-path --profile minimal --default-toolchain none
  # shellcheck disable=SC1091
  . "$CARGO_HOME/env"
fi
# Бинарники rustup должны быть раньше возможного Homebrew-cargo в PATH.
export PATH="$CARGO_HOME/bin:$PATH"

echo "==> Тулчейн из rust-toolchain.toml"
rustup --version
rustup toolchain install --profile minimal
rustup target add "${TARGETS[@]}"
rustc --version
cargo --version

for target in "${TARGETS[@]}"; do
  echo "==> cargo build --release --locked --target $target"
  cargo build --release --locked --target "$target" -p "$BIN_NAME"
done

echo "==> lipo: universal-бинарник"
mkdir -p "$UNIVERSAL_DIR"
lipo -create \
  "target/aarch64-apple-darwin/release/$BIN_NAME" \
  "target/x86_64-apple-darwin/release/$BIN_NAME" \
  -output "$UNIVERSAL_DIR/$BIN_NAME"
lipo -info "$UNIVERSAL_DIR/$BIN_NAME"
"$UNIVERSAL_DIR/$BIN_NAME" --version
