#!/bin/sh
# HTTP-режим статического бинарника в чистом образе (Alpine, Debian slim):
# запускает serve --http на loopback и прогоняет scripts/ci/http-smoke.sh.
# POSIX sh: в Alpine нет bash.
#
#   scripts/ci/http-serve-smoke.sh <binary>
#
# Нужен curl: если его нет, ставится через apk или apt-get (нужен root). В Debian
# slim вместе с ним ставится ca-certificates: без корневых сертификатов системы
# serve не создаёт HTTPS-клиент Wiki API. Сначала проверяется, что serve --http
# без корневых сертификатов (если их нет) завершается понятной ошибкой, а не
# паникой, а --allow-write сверх прав профиля (профиля нет: только чтение) —
# ошибкой запуска. К Wiki API проверка не обращается.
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
PORT=18767
PID=""
cleanup() {
  if [ -n "$PID" ]; then
    kill "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
# Профили — во временном каталоге: без профиля сервер работает только на чтение.
export WIKI_MCP_CONFIG_DIR="$WORK/config"

log "==> serve --help описывает HTTP-режим"
"$BIN" serve --help >"$WORK/help.out" 2>&1 || { cat "$WORK/help.out" >&2; die "serve --help"; }
for flag in --http --listen --allowed-host --allowed-origin --org-id --cloud-org-id; do
  grep -q -- "$flag" "$WORK/help.out" || die "serve --help: нет $flag"
done

log "==> Флаги stdio-режима с --http — ошибка запуска"
for extra in "--allow-path /tmp" "--status"; do
  # shellcheck disable=SC2086
  if "$BIN" serve --http $extra >"$WORK/conflict.out" 2>&1; then
    die "serve --http $extra не завершился ошибкой"
  fi
  grep -q 'cannot be used with' "$WORK/conflict.out" \
    || { cat "$WORK/conflict.out" >&2; die "serve --http $extra: неожиданная ошибка"; }
done

log "==> serve --http --allow-write без профиля с правом записи — ошибка запуска"
# Права HTTP-сервера, как и в stdio, берутся из профиля: флаги только сужают их.
if timeout 20 "$BIN" serve --http --allow-write --listen "127.0.0.1:$PORT" >"$WORK/access.out" 2>&1; then
  die "serve --http --allow-write запустился с профилем только для чтения"
fi
grep -q "allows only \`read\`" "$WORK/access.out" \
  || { cat "$WORK/access.out" >&2; die "serve --http --allow-write: неожиданная ошибка"; }

# Debian slim: корневых сертификатов нет — понятная ошибка вместо паники.
if [ ! -e /etc/ssl/certs/ca-certificates.crt ]; then
  log "==> serve --http без корневых сертификатов"
  if "$BIN" serve --http --listen "127.0.0.1:$PORT" >"$WORK/no-ca.out" 2>"$WORK/no-ca.err"; then
    die "serve --http без корневых сертификатов не завершился ошибкой"
  fi
  if grep -q 'panicked' "$WORK/no-ca.err"; then
    cat "$WORK/no-ca.err" >&2
    die "serve --http без корневых сертификатов: паника"
  fi
  grep -q 'Wiki API client' "$WORK/no-ca.err" \
    || { cat "$WORK/no-ca.err" >&2; die "serve --http без корневых сертификатов: неожиданная ошибка"; }
fi

if ! command -v curl >/dev/null 2>&1 || [ ! -e /etc/ssl/certs/ca-certificates.crt ]; then
  if command -v apk >/dev/null 2>&1; then
    apk add --no-cache -q curl ca-certificates >/dev/null
  elif command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends curl ca-certificates >/dev/null
  else
    die "нужны curl и корневые сертификаты"
  fi
fi

log "==> serve --http на 127.0.0.1:$PORT"
"$BIN" serve --http --listen "127.0.0.1:$PORT" >"$WORK/serve.out" 2>"$WORK/serve.err" &
PID=$!

i=0
until curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -ge 50 ] || ! kill -0 "$PID" 2>/dev/null; then
    cat "$WORK/serve.err" >&2
    die "сервер не ответил на /health"
  fi
  sleep 0.2
done
grep -q "wiki-mcp: MCP endpoint http://127.0.0.1:$PORT/mcp" "$WORK/serve.err" \
  || { cat "$WORK/serve.err" >&2; die "serve --http не напечатал адрес эндпоинта"; }

sh "$(dirname "$0")/http-smoke.sh" "http://127.0.0.1:$PORT"

# SIGTERM (docker stop): сервер завершается сам и без ошибки.
# Сторож: если сервер завис, через 10 секунд он убивается и код будет не 0.
kill -TERM "$PID"
( sleep 10; kill -KILL "$PID" 2>/dev/null ) &
WATCHDOG=$!
status=0
wait "$PID" || status=$?
PID=""
kill "$WATCHDOG" 2>/dev/null || true
wait "$WATCHDOG" 2>/dev/null || true
[ "$status" -eq 0 ] || { cat "$WORK/serve.err" >&2; die "serve --http завершился с кодом $status (SIGTERM)"; }

# stdout в HTTP-режиме не используется: там не должно быть ничего.
if [ -s "$WORK/serve.out" ]; then
  cat "$WORK/serve.out" >&2
  die "serve --http писал в stdout"
fi
if grep -q 'panicked' "$WORK/serve.err"; then
  cat "$WORK/serve.err" >&2
  die "serve --http: паника"
fi
# Фиктивные токен и организация из http-smoke.sh не попадают в логи.
if grep -q -e 'http-smoke-dummy-token' -e 'http-smoke-org' "$WORK/serve.err"; then
  cat "$WORK/serve.err" >&2
  die "фиктивный токен или ID организации в логах serve --http"
fi
log "==> Готово: HTTP-режим работает"
