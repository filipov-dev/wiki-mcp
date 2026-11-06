#!/usr/bin/env bash
# Проверки на Linux в Docker-образе rust:<версия> (задача verify-linux).
# Запускается из корня репозитория: shellcheck скриптов, fmt, clippy и тесты
# всего workspace, свежесть объединённой спецификации и запуск spec_drift.py
# без сети.
set -euo pipefail

cd "$(dirname "$0")/../.."

echo "==> shellcheck"
if ! command -v shellcheck >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends shellcheck >/dev/null
fi
shellcheck --version | sed -n 2p
# -S warning: замечания уровня info различаются между версиями shellcheck.
# Скрипты для Alpine и Debian slim и install.sh (его исполняет пользовательский
# sh: dash, busybox) — POSIX sh, поэтому -s sh.
shellcheck -S warning -s sh install.sh scripts/ci/musl-smoke.sh scripts/ci/install-test.sh \
  scripts/ci/http-smoke.sh scripts/ci/http-serve-smoke.sh
shellcheck -S warning scripts/ci/linux-verify.sh scripts/ci/macos-build.sh scripts/ci/install-fixture.sh \
  scripts/release/*.sh

echo "==> python3: объединённая спецификация совпадает с пересборкой"
if ! command -v python3 >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 >/dev/null
fi
# Байткод не пишем: каталог spec/ попадает в git status раннера.
PYTHONDONTWRITEBYTECODE=1 python3 -I crates/wiki-api/spec/build_openapi.py --check
# Скрипт workflow spec-drift без сети: снимок против самого себя — пустой отчёт.
# Так verify ловит поломку скрипта, который иначе запускается только из main.
PYTHONDONTWRITEBYTECODE=1 python3 -I crates/wiki-api/spec/spec_drift.py \
  --spec crates/wiki-api/spec/wiki.upstream.json --skip-llms

# Тулчейн и компоненты (rustfmt, clippy) берутся из rust-toolchain.toml.
# Без аргументов rustup ставит именно активный по этому файлу тулчейн.
echo "==> Тулчейн из rust-toolchain.toml"
rustup toolchain install --profile minimal
rustc --version
cargo --version

echo "==> cargo fmt --all --check"
cargo fmt --all --check

echo "==> cargo clippy --all-targets -- -D warnings"
cargo clippy --locked --all-targets -- -D warnings

echo "==> cargo test"
cargo test --locked
