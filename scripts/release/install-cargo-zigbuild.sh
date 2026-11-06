#!/usr/bin/env bash
# Ставит закреплённую версию cargo-zigbuild в target/release-tools/ и печатает
# путь к каталогу с бинарником в stdout (всё остальное — в stderr).
#
# Готовый бинарник из релиза cargo-zigbuild на GitHub проверяется по SHA-256,
# зашитому в этот скрипт. Раньше cargo-zigbuild собирался `cargo install` в каждом
# прогоне: раннеры fast эфемерные, кеша между прогонами нет, и сборка из
# исходников занимала минуты в каждой musl-сборке (verify и оба релизных
# Linux-задания). Сама сборка wiki-mcp от этого не зависит: cargo-zigbuild лишь
# вызывает cargo с Zig в роли компилятора C и линкера.
#
# Для x86_64 берётся статический musl-бинарник, для aarch64 — glibc (musl-сборки
# под aarch64 в релизе cargo-zigbuild нет; образ rust:*-bookworm на glibc).
# На других хостах — запасной путь `cargo install --locked`.
#
# Обновление версии: поменять CARGO_ZIGBUILD_VERSION и суммы ниже на значения
# из файлов *.tar.xz.sha256 релиза (они же — поле digest в GitHub API) и проверить,
# что версия поддерживает Zig из install-zig.sh.
set -euo pipefail

CARGO_ZIGBUILD_VERSION="0.24.0"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

expected_sha256() {
  case "$1" in
    x86_64-unknown-linux-musl) echo "52be2cb85ad3875682564a29bac1832b2ab3db68b1c504765c92d5249cc9b96f" ;;
    aarch64-unknown-linux-gnu) echo "de42626985f428033078dfc12ac8a59ee713f8e5627235ec883b1c899bee895c" ;;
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

INSTALL_DIR="$ROOT/target/release-tools/cargo-zigbuild-$CARGO_ZIGBUILD_VERSION/bin"
if "$INSTALL_DIR/cargo-zigbuild" --version 2>/dev/null | grep -q " $CARGO_ZIGBUILD_VERSION\$"; then
  echo "$INSTALL_DIR"
  exit 0
fi

host=""
if [ "$(uname -s)" = Linux ]; then
  case "$(uname -m)" in
    x86_64 | amd64) host="x86_64-unknown-linux-musl" ;;
    aarch64 | arm64) host="aarch64-unknown-linux-gnu" ;;
  esac
fi

if [ -z "$host" ]; then
  log "==> cargo install cargo-zigbuild $CARGO_ZIGBUILD_VERSION (готового бинарника для $(uname -s) $(uname -m) нет)"
  cargo install --locked --quiet --version "$CARGO_ZIGBUILD_VERSION" \
    --root "$(dirname "$INSTALL_DIR")" cargo-zigbuild >&2
  echo "$INSTALL_DIR"
  exit 0
fi

sha="$(expected_sha256 "$host")" || die "нет суммы для $host"
command -v xz >/dev/null 2>&1 || die "нужен xz (пакет xz-utils)"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

name="cargo-zigbuild-$host"
log "==> Скачиваю cargo-zigbuild $CARGO_ZIGBUILD_VERSION ($host)"
curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 \
  -o "$tmp/$name.tar.xz" \
  "https://github.com/rust-cross/cargo-zigbuild/releases/download/v$CARGO_ZIGBUILD_VERSION/$name.tar.xz"

actual="$(sha256_of "$tmp/$name.tar.xz")"
if [ "$actual" != "$sha" ]; then
  log "cargo-zigbuild: SHA-256 не совпадает для $name.tar.xz"
  log "  ожидалось: $sha"
  log "  получено:  $actual"
  exit 1
fi

mkdir "$tmp/unpacked"
# --no-same-owner: в архиве владелец uid 1001; каталоги чужого uid в target/
# раннер потом не может удалить (см. install-zig.sh).
tar --no-same-owner -xJf "$tmp/$name.tar.xz" -C "$tmp/unpacked"
[ -x "$tmp/unpacked/$name/cargo-zigbuild" ] || die "в архиве нет $name/cargo-zigbuild"
mkdir -p "$INSTALL_DIR"
mv "$tmp/unpacked/$name/cargo-zigbuild" "$INSTALL_DIR/cargo-zigbuild"
"$INSTALL_DIR/cargo-zigbuild" --version 2>/dev/null | grep -q " $CARGO_ZIGBUILD_VERSION\$" \
  || die "cargo-zigbuild из архива не запускается или не той версии"
log "==> cargo-zigbuild установлен: $INSTALL_DIR"
echo "$INSTALL_DIR"
