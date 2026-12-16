#!/bin/sh
# Проверка статического Linux-бинарника (musl) в «голом» образе: Alpine,
# Debian slim и подобных. POSIX sh: в Alpine нет bash.
#
#   scripts/ci/musl-smoke.sh <binary> [--with-secret-service]
#
# Без флага образ не меняется (пакеты не ставятся):
#   - бинарник запускается (--version, --help, auth --help, auth login --help,
#     serve --help);
#   - auth status и serve без Secret Service завершаются понятной ошибкой
#     с подсказкой про хранилище токенов, без паники; serve ничего не пишет
#     в stdout.
# С --with-secret-service скрипт ставит D-Bus, gnome-keyring и secret-tool
# (apk или apt-get, нужен root), поднимает сессионную шину с разблокированным
# хранилищем и проверяет настоящий путь токена через Secret Service (ставит и
# ca-certificates: без корневых сертификатов системы serve не создаёт
# HTTPS-клиент, а в Debian slim их нет):
#   - auth login --skip-check сохраняет тестовый токен (скрытый ввод через pty);
#   - secret-tool (libsecret) видит ту же запись;
#   - в profiles.toml есть организация и тип токена, но нет токена;
#   - auth login --token-stdin --token-type iam заменяет токен и тип;
#   - auth status --skip-check видит токен, тип и организацию, но не печатает
#     токен;
#   - serve отвечает на MCP initialize и tools/list через stdio: с профилем
#     только для чтения нет пишущих инструментов, но есть api_request и
#     api_search;
#   - serve с удалённым флагом не даёт инструментов Wiki, только подсказку;
#   - после правки profiles.toml (allow_destructive и allow_path; на Linux
#     одобрения нет) auth status показывает уровень destructive и разрешённые
#     каталоги, в MCP-сессии есть пишущие и удаляющие инструменты, а с правами
#     записи удаляющих нет;
#   - auth logout удаляет запись.
# Токен и ID организации — фиктивные значения, к Wiki API скрипт не
# обращается: MCP-сессия не вызывает инструменты.
set -eu

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

[ $# -ge 1 ] || { log "usage: $0 <binary> [--with-secret-service]"; exit 2; }
BIN="$1"
MODE="${2:-}"
case "$MODE" in
  "" | --with-secret-service) ;;
  *) log "usage: $0 <binary> [--with-secret-service]"; exit 2 ;;
esac
case "$BIN" in
  /*) ;;
  *) BIN="$(pwd)/$BIN" ;;
esac
[ -x "$BIN" ] || die "бинарник не найден: $BIN"

SERVICE="dev.filipov.wiki-mcp"
PROFILE="musl-smoke"
TOKEN="musl-smoke-dummy-value"
TOKEN2="musl-smoke-dummy-value-2"
ORG_ID="12345"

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

no_panic() {
  if grep -q 'panicked' "$1"; then
    cat "$1" >&2
    die "$2: паника"
  fi
}

no_token() {
  if grep -q "$TOKEN" "$1"; then
    die "$2 вывел значение токена"
  fi
}

# MCP-сессия через stdio: initialize, initialized, tools/list. Пауза перед
# закрытием stdin даёт серверу ответить: на EOF он завершается. Аргументы —
# дополнительные аргументы serve.
mcp_session() {
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"musl-smoke","version":"0"}}}'
    sleep 1
    printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
    sleep 3
  } | timeout 30 "$BIN" serve --profile "$PROFILE" "$@" >"$WORK/mcp.out" 2>"$WORK/mcp.err"
}

# --- Без Secret Service ---------------------------------------------------------
if [ -z "${SMOKE_IN_SESSION:-}" ]; then
  log "==> --version"
  "$BIN" --version
  for args in "--help" "auth --help" "auth login --help" "serve --help"; do
    log "==> $args"
    # shellcheck disable=SC2086 # аргументы разделяются намеренно
    "$BIN" $args >"$WORK/help.out" 2>&1 || { cat "$WORK/help.out" >&2; die "$args завершился с ошибкой"; }
    no_panic "$WORK/help.out" "$args"
  done
fi

if [ -z "$MODE" ]; then
  log "==> auth status без Secret Service: ожидается понятная ошибка"
  # Сессионной шины нет: адрес из окружения убираем, чтобы проверка не зависела от хоста.
  unset DBUS_SESSION_BUS_ADDRESS
  if timeout 30 "$BIN" auth status --skip-check --profile "$PROFILE" >"$WORK/status.out" 2>"$WORK/status.err"; then
    cat "$WORK/status.out" >&2
    die "auth status прошёл без системного хранилища"
  fi
  no_panic "$WORK/status.err" "auth status"
  grep -q 'Secret Service' "$WORK/status.err" \
    || { cat "$WORK/status.err" >&2; die "auth status завершился без подсказки про Secret Service"; }
  sed 's/^/    /' "$WORK/status.err" >&2

  log "==> serve без Secret Service: ожидается понятная ошибка"
  if mcp_session; then
    die "serve запустился без токена"
  fi
  no_panic "$WORK/mcp.err" "serve"
  grep -q "cannot load profile \`$PROFILE\`" "$WORK/mcp.err" \
    || { cat "$WORK/mcp.err" >&2; die "serve завершился без ожидаемой ошибки"; }
  grep -q 'Secret Service' "$WORK/mcp.err" \
    || { cat "$WORK/mcp.err" >&2; die "serve завершился без подсказки про Secret Service"; }
  sed 's/^/    /' "$WORK/mcp.err" >&2
  [ ! -s "$WORK/mcp.out" ] || die "serve писал в stdout без MCP-сессии"
  log "==> Готово: бинарник работает без дополнительных пакетов"
  exit 0
fi

# --- С Secret Service -----------------------------------------------------------
if [ -z "${SMOKE_IN_SESSION:-}" ]; then
  [ "$(id -u)" = 0 ] || die "для установки пакетов нужен root"
  log "==> Ставлю D-Bus, gnome-keyring и secret-tool"
  if command -v apk >/dev/null 2>&1; then
    apk add --no-cache -q dbus gnome-keyring libsecret util-linux-misc ca-certificates >/dev/null
  elif command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      dbus-daemon gnome-keyring libsecret-tools bsdutils ca-certificates >/dev/null
  else
    die "неизвестный менеджер пакетов"
  fi
  # gnome-keyring под root в контейнере падает на сбросе capabilities, поэтому
  # сессия работает от непривилегированного пользователя, как на рабочей машине.
  if ! id smoke >/dev/null 2>&1; then
    if command -v useradd >/dev/null 2>&1; then
      useradd -m smoke
    else
      adduser -D smoke
    fi
  fi
  chmod 0755 "$WORK"
  cp "$BIN" "$WORK/wiki-mcp"
  cp "$0" "$WORK/musl-smoke.sh"
  chmod 0755 "$WORK/wiki-mcp" "$WORK/musl-smoke.sh"
  # Сессионная шина живёт, пока работает дочерний скрипт.
  su smoke -s /bin/sh -c "SMOKE_IN_SESSION=1 dbus-run-session -- sh '$WORK/musl-smoke.sh' '$WORK/wiki-mcp' --with-secret-service"
  exit 0
fi

log "==> Разблокированное хранилище gnome-keyring"
# Пароль хранилища — одноразовый, только для этого контейнера.
printf '%s' "musl-smoke-keyring" \
  | gnome-keyring-daemon --unlock --components=secrets >/dev/null
# Демон регистрирует org.freedesktop.secrets не мгновенно. Проверка через
# NameHasOwner не запускает демон по D-Bus activation, в отличие от secret-tool.
i=0
until dbus-send --session --print-reply --dest=org.freedesktop.DBus /org/freedesktop/DBus \
  org.freedesktop.DBus.NameHasOwner string:org.freedesktop.secrets 2>/dev/null | grep -q 'boolean true'; do
  i=$((i + 1))
  [ "$i" -lt 40 ] || die "Secret Service не поднялся"
  sleep 0.5
done

log "==> auth login --skip-check (скрытый ввод)"
# rpassword читает токен из терминала: script даёт процессу pty.
printf '%s\n' "$TOKEN" \
  | script -qec "'$BIN' auth login --skip-check --profile $PROFILE --org-id $ORG_ID" /dev/null \
  >"$WORK/login.out" 2>&1 || { cat "$WORK/login.out" >&2; die "auth login завершился с ошибкой"; }
no_panic "$WORK/login.out" "auth login"
grep -q 'Token saved in the system keychain' "$WORK/login.out" \
  || { cat "$WORK/login.out" >&2; die "auth login не сохранил токен"; }

log "==> secret-tool видит запись"
stored="$(secret-tool lookup service "$SERVICE" username "$PROFILE" || true)"
[ "$stored" = "$TOKEN" ] || die "secret-tool не нашёл токен профиля $PROFILE"

log "==> Профиль без токена"
PROFILES="$XDG_CONFIG_HOME/wiki-mcp/profiles.toml"
[ -s "$PROFILES" ] || die "auth login не записал $PROFILES"
grep -q "id = \"$ORG_ID\"" "$PROFILES" || { cat "$PROFILES" >&2; die "в профиле нет организации"; }
grep -q 'token_type = "oauth"' "$PROFILES" || { cat "$PROFILES" >&2; die "в профиле нет типа токена"; }
no_token "$PROFILES" "profiles.toml"

log "==> auth login --token-stdin --token-type iam"
printf '%s\n' "$TOKEN2" | "$BIN" auth login --token-stdin --token-type iam --skip-check --profile "$PROFILE" \
  >"$WORK/login2.out" 2>&1 || { cat "$WORK/login2.out" >&2; die "auth login --token-stdin завершился с ошибкой"; }
no_panic "$WORK/login2.out" "auth login --token-stdin"
grep -q 'Token replaced in the system keychain' "$WORK/login2.out" \
  || { cat "$WORK/login2.out" >&2; die "auth login --token-stdin не заменил токен"; }
stored="$(secret-tool lookup service "$SERVICE" username "$PROFILE" || true)"
[ "$stored" = "$TOKEN2" ] || die "secret-tool не видит новый токен профиля $PROFILE"
grep -q 'token_type = "iam"' "$PROFILES" || { cat "$PROFILES" >&2; die "тип токена не сменился на iam"; }

log "==> auth status --skip-check"
"$BIN" auth status --skip-check --profile "$PROFILE" >"$WORK/status.out" 2>&1 \
  || { cat "$WORK/status.out" >&2; die "auth status завершился с ошибкой"; }
no_panic "$WORK/status.out" "auth status"
grep -q 'Token: *stored' "$WORK/status.out" || { cat "$WORK/status.out" >&2; die "auth status не видит токен"; }
grep -q 'Type: *Yandex Cloud IAM token' "$WORK/status.out" \
  || { cat "$WORK/status.out" >&2; die "auth status не показал тип токена"; }
grep -q "Org: *Yandex 360 \`$ORG_ID\`" "$WORK/status.out" \
  || { cat "$WORK/status.out" >&2; die "auth status не показал организацию"; }
no_token "$WORK/status.out" "auth status"
sed 's/^/    /' "$WORK/status.out" >&2

log "==> serve: ворота для агента без связок"
mcp_session || true
no_panic "$WORK/mcp.err" "serve (агент без связок)"
if ! grep -q '"id":1,.*"serverInfo"' "$WORK/mcp.out"; then
  cat "$WORK/mcp.out" "$WORK/mcp.err" >&2
  die "serve не ответил на initialize"
fi
grep -q '"name":"access_status"' "$WORK/mcp.out" \
  || { cat "$WORK/mcp.out" "$WORK/mcp.err" >&2; die "агент без связок получил не только access_status"; }
grep -q '"name":"get_page"' "$WORK/mcp.out" \
  && { cat "$WORK/mcp.out" >&2; die "агент без связок видит инструменты Wiki"; }
AGENT_KEY="$(sed -n 's/.*the agent `\([a-zA-Z0-9_-]*\)` is not bound.*/\1/p' "$WORK/mcp.err" | head -n 1)"
[ -n "$AGENT_KEY" ] || { cat "$WORK/mcp.err" >&2; die "serve не назвал ключ агента в предупреждении"; }
log "    агент: $AGENT_KEY — связываю через secret-tool"
# Группа destructive + все наборы: не сужает права профиля в следующих секциях.
printf '%s' '{"level":"destructive","all_toolsets":true,"toolsets":[]}' \
  | secret-tool store --label="wiki-mcp smoke group" service wiki-mcp.group username default
printf '%s' "[{\"agent\":\"$AGENT_KEY\",\"groups\":[\"default\"]}]" \
  | secret-tool store --label="wiki-mcp smoke bindings" service wiki-mcp.agents username "$PROFILE"

log "==> serve: MCP initialize и tools/list (профиль только для чтения, агент связан)"
mcp_session || true
no_panic "$WORK/mcp.err" "serve"
no_token "$WORK/mcp.out" "serve"
no_token "$WORK/mcp.err" "serve"
if ! grep -q '"id":1,.*"serverInfo"' "$WORK/mcp.out"; then
  cat "$WORK/mcp.out" "$WORK/mcp.err" >&2
  die "serve не ответил на initialize"
fi
if ! grep -q '"id":2,.*"tools"' "$WORK/mcp.out"; then
  cat "$WORK/mcp.out" "$WORK/mcp.err" >&2
  die "serve не ответил на tools/list"
fi
grep -q '"name":"get_page"' "$WORK/mcp.out" || die "в tools/list нет get_page"
grep -q '"name":"api_search"' "$WORK/mcp.out" || die "в tools/list нет api_search"
grep -q '"name":"api_request"' "$WORK/mcp.out" || die "в tools/list нет api_request"
if grep -q '"readOnlyHint":false' "$WORK/mcp.out" || grep -q '"name":"create_page"' "$WORK/mcp.out"; then
  die "с профилем только для чтения зарегистрированы пишущие инструменты"
fi
log "    tools/list: $(grep -o '"name":"[a-z0-9_]*"' "$WORK/mcp.out" | wc -l | tr -d ' ') инструментов"

log "==> serve с удалённым флагом: только подсказка"
mcp_session --allow-destructive || true
no_panic "$WORK/mcp.err" "serve --allow-destructive"
no_token "$WORK/mcp.out" "serve --allow-destructive"
no_token "$WORK/mcp.err" "serve --allow-destructive"
grep -q 'wiki-mcp ui' "$WORK/mcp.err" \
  || { cat "$WORK/mcp.err" >&2; die "serve не объяснил, что флаг удалён"; }
grep -q '"name":"setup_required"' "$WORK/mcp.out" \
  || { cat "$WORK/mcp.out" "$WORK/mcp.err" >&2; die "serve с удалённым флагом не дал подсказку агенту"; }
if grep -q '"name":"get_page"' "$WORK/mcp.out"; then
  die "serve с удалённым флагом дал инструменты Wiki"
fi

log "==> Права профиля: destructive и каталог $WORK"
awk -v dir="$WORK" '
  $0 == "allow_write = false" { print "allow_write = true"; next }
  $0 == "allow_destructive = false" { print "allow_destructive = true"; print "allow_path = [\"" dir "\"]"; next }
  { print }
' "$PROFILES" >"$WORK/profiles.toml"
cat "$WORK/profiles.toml" >"$PROFILES"
grep -q 'allow_destructive = true' "$PROFILES" || { cat "$PROFILES" >&2; die "профиль не получил уровень destructive"; }
grep -qF "allow_path = [\"$WORK\"]" "$PROFILES" || { cat "$PROFILES" >&2; die "профиль не получил каталог"; }

log "==> auth status: права из профиля"
"$BIN" auth status --skip-check --profile "$PROFILE" >"$WORK/status.out" 2>&1 \
  || { cat "$WORK/status.out" >&2; die "auth status завершился с ошибкой"; }
no_panic "$WORK/status.out" "auth status"
no_token "$WORK/status.out" "auth status"
grep -q 'Access: *destructive (read, write and delete tools' "$WORK/status.out" \
  || { cat "$WORK/status.out" >&2; die "auth status не показал уровень destructive из профиля"; }
grep -q '^Files: ' "$WORK/status.out" \
  || { cat "$WORK/status.out" >&2; die "auth status не показал разрешённые каталоги"; }
sed 's/^/    /' "$WORK/status.out" >&2

log "==> serve: пишущие и удаляющие инструменты из прав профиля"
mcp_session || true
no_panic "$WORK/mcp.err" "serve (профиль destructive)"
grep -q '"name":"create_page"' "$WORK/mcp.out" \
  || { cat "$WORK/mcp.out" "$WORK/mcp.err" >&2; die "с профилем destructive нет create_page"; }
grep -q '"destructiveHint":true' "$WORK/mcp.out" \
  || die "с профилем destructive нет удаляющих инструментов"
log "    tools/list: $(grep -o '"name":"[a-z0-9_]*"' "$WORK/mcp.out" | wc -l | tr -d ' ') инструментов"

log "==> serve: с правами записи удаляющих инструментов нет"
sed -e 's/allow_destructive = true/allow_destructive = false/' "$PROFILES" >"$WORK/profiles.toml"
cat "$WORK/profiles.toml" >"$PROFILES"
mcp_session || true
no_panic "$WORK/mcp.err" "serve (профиль write)"
grep -q '"name":"create_page"' "$WORK/mcp.out" \
  || { cat "$WORK/mcp.out" "$WORK/mcp.err" >&2; die "с профилем write нет create_page"; }
if grep -q '"destructiveHint":true' "$WORK/mcp.out"; then
  die "с профилем write есть удаляющие инструменты"
fi

log "==> auth logout"
"$BIN" auth logout --profile "$PROFILE" >"$WORK/logout.out" 2>&1 \
  || { cat "$WORK/logout.out" >&2; die "auth logout завершился с ошибкой"; }
if secret-tool lookup service "$SERVICE" username "$PROFILE" >/dev/null 2>&1; then
  die "после logout запись осталась в Secret Service"
fi

log "==> Готово: токен сохраняется, читается и удаляется через Secret Service, serve отвечает"
