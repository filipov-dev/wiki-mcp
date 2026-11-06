#!/bin/sh
# Проверка статического Linux-бинарника (musl) в «голом» образе: Alpine,
# Debian slim и подобных. POSIX sh: в Alpine нет bash.
#
#   scripts/ci/musl-smoke.sh <binary>
#
# Образ не меняется (пакеты не ставятся): бинарник должен запускаться как есть.
# Проверки хранилища токенов (Secret Service) и MCP-сессии добавляются вместе
# с соответствующими подкомандами.
set -eu

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

[ $# -eq 1 ] || { log "usage: $0 <binary>"; exit 2; }
BIN="$1"
case "$BIN" in
  /*) ;;
  *) BIN="$(pwd)/$BIN" ;;
esac
[ -x "$BIN" ] || die "бинарник не найден: $BIN"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# Профили и конфигурация — во временном каталоге, а не в домашнем.
export HOME="$WORK/home"
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$XDG_CONFIG_HOME"

if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  os="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-$ID}")"
else
  os="$(uname -s)"
fi
log "==> $os, $(uname -m)"

log "==> --version"
"$BIN" --version
log "==> --help"
"$BIN" --help >"$WORK/help.out" 2>&1 || { cat "$WORK/help.out" >&2; die "--help завершился с ошибкой"; }
if grep -q 'panicked' "$WORK/help.out"; then
  cat "$WORK/help.out" >&2
  die "--help: паника"
fi

log "==> Готово: бинарник работает без дополнительных пакетов"
