#!/usr/bin/env bash
# Подпись macOS-бинарника wiki-mcp сертификатом Developer ID Application
# и (по флагу) нотаризация через notarytool.
#
#   scripts/release/macos-sign.sh <binary> [--notarize]
#
# Бинарник подписывается на месте: hardened runtime, secure timestamp,
# стабильный идентификатор (SIGN_IDENTIFIER). Стабильные Team ID и идентификатор
# дают постоянный designated requirement: после обновления бинарника Keychain
# не спрашивает заново доступ к сохранённым токенам Wiki.
#
# Переменные окружения (секреты передаются из CI явно, в лог не выводятся):
#   MACOS_DEVID_P12_BASE64      base64 от .p12 с сертификатом и закрытым ключом
#                               Developer ID Application.
#   MACOS_DEVID_P12_PASSWORD    пароль от этого .p12.
#   APPLE_NOTARY_KEY_P8_BASE64  base64 от .p8 ключа App Store Connect API (team key).
#   APPLE_NOTARY_KEY_ID         Key ID этого ключа.
#   APPLE_NOTARY_ISSUER_ID      Issuer ID (UUID) из App Store Connect.
#   SIGN_IDENTITY               необязательно. По умолчанию — единственная
#                               identity «Developer ID Application» из временного
#                               keychain. Можно задать имя или SHA-1 сертификата.
#                               «-» — ad-hoc подпись без keychain и нотаризации
#                               (для проверки скрипта без настоящего сертификата).
#                               Если .p12 не передан, явная identity ищется
#                               в обычных keychain пользователя (локальная подпись).
#   SIGN_IDENTIFIER             идентификатор подписи, по умолчанию
#                               dev.filipov.wiki-mcp.
#   NOTARY_TIMEOUT              лимит ожидания notarytool --wait, по умолчанию 30m.
#
# Голый Mach-O нельзя «степлить»: билет нотаризации хранится у Apple, и
# Gatekeeper проверяет его онлайн при первом запуске скачанного файла. На
# нотаризацию отправляется zip (ditto), подписанный бинарник остаётся на месте.
#
# Временный keychain, файлы ключей и zip живут в каталоге mktemp и удаляются
# в trap при любом исходе; из списка поиска keychain убирается только наш.
set -euo pipefail
# Трассировка выдала бы секреты в лог, даже если скрипт запустили через bash -x.
set +x
umask 077

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }
usage() {
  log "usage: $0 <binary> [--notarize]"
  exit 2
}

BINARY=""
NOTARIZE=false
while [ $# -gt 0 ]; do
  case "$1" in
    --notarize) NOTARIZE=true; shift ;;
    -h|--help) usage ;;
    -*) usage ;;
    *)
      [ -z "$BINARY" ] || usage
      BINARY="$1"
      shift
      ;;
  esac
done
[ -n "$BINARY" ] || usage
[ -f "$BINARY" ] || die "бинарник не найден: $BINARY"
[ "$(uname -s)" = "Darwin" ] || die "подпись возможна только на macOS"

SIGN_IDENTITY="${SIGN_IDENTITY:-}"
SIGN_IDENTIFIER="${SIGN_IDENTIFIER:-dev.filipov.wiki-mcp}"
NOTARY_TIMEOUT="${NOTARY_TIMEOUT:-30m}"

# --- Ad-hoc: без keychain, без timestamp, без нотаризации. ------------------
if [ "$SIGN_IDENTITY" = "-" ]; then
  if [ "$NOTARIZE" = true ]; then
    log "==> SIGN_IDENTITY=-: ad-hoc подпись, нотаризация пропущена"
  fi
  log "==> codesign (ad-hoc) $BINARY"
  codesign --force --options runtime --timestamp=none \
    --identifier "$SIGN_IDENTIFIER" --sign - "$BINARY"
  log "==> codesign --verify --strict"
  codesign --verify --strict --verbose=2 "$BINARY"
  log "==> codesign -dvv"
  codesign -dvv "$BINARY" 2>&1
  exit 0
fi

# --- Проверка входных данных до создания каких-либо временных объектов. ------
USE_P12=false
if [ -n "${MACOS_DEVID_P12_BASE64:-}" ]; then
  USE_P12=true
  [ -n "${MACOS_DEVID_P12_PASSWORD:-}" ] || die "не задан MACOS_DEVID_P12_PASSWORD"
elif [ -z "$SIGN_IDENTITY" ]; then
  die "не задан MACOS_DEVID_P12_BASE64 (или SIGN_IDENTITY для локальной подписи, «-» для ad-hoc)"
fi
if [ "$NOTARIZE" = true ]; then
  missing=()
  for name in APPLE_NOTARY_KEY_P8_BASE64 APPLE_NOTARY_KEY_ID APPLE_NOTARY_ISSUER_ID; do
    [ -n "${!name:-}" ] || missing+=("$name")
  done
  [ ${#missing[@]} -eq 0 ] || die "для --notarize не заданы: ${missing[*]}"
fi

# --- Временные объекты и их уборка. -----------------------------------------
TMP_DIR=""
KEYCHAIN=""

# Текущий пользовательский список поиска keychain -> массив SEARCH_LIST.
# security печатает пути в кавычках с отступом; пути могут содержать пробелы.
read_search_list() {
  local line path
  SEARCH_LIST=()
  while IFS= read -r line; do
    path="${line#"${line%%[![:space:]]*}"}"
    path="${path#\"}"
    path="${path%\"}"
    [ -n "$path" ] && SEARCH_LIST+=("$path")
  done < <(security list-keychains -d user)
}

# Убирает из списка поиска только наш keychain. Остальные элементы (login и
# keychain параллельных сборок на этом раннере) остаются в прежнем порядке.
remove_from_search_list() {
  local kc="$1" path keep=()
  read_search_list
  for path in ${SEARCH_LIST[@]+"${SEARCH_LIST[@]}"}; do
    [ "$path" = "$kc" ] || keep+=("$path")
  done
  security list-keychains -d user -s ${keep[@]+"${keep[@]}"}
}

cleanup() {
  local rc=$?
  set +e
  if [ -n "$KEYCHAIN" ]; then
    remove_from_search_list "$KEYCHAIN" >/dev/null 2>&1
    security delete-keychain "$KEYCHAIN" >/dev/null 2>&1
  fi
  if [ -n "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/wiki-mcp-sign.XXXXXX")"
chmod 700 "$TMP_DIR"

KEYCHAIN_ARGS=()
if [ "$USE_P12" = true ]; then
  log "==> Временный keychain"
  KEYCHAIN="$TMP_DIR/signing.keychain-db"
  # Пароль keychain одноразовый и живёт только в этом процессе.
  keychain_password="$(uuidgen)"
  p12_file="$TMP_DIR/devid.p12"
  printf '%s' "$MACOS_DEVID_P12_BASE64" | base64 --decode > "$p12_file" \
    || die "MACOS_DEVID_P12_BASE64 не декодируется из base64"

  security create-keychain -p "$keychain_password" "$KEYCHAIN"
  security set-keychain-settings -lut 3600 "$KEYCHAIN"
  security unlock-keychain -p "$keychain_password" "$KEYCHAIN"
  # security не умеет читать пароль .p12 из stdin без TTY, поэтому -P.
  # Пароль виден в списке процессов только на время импорта.
  security import "$p12_file" -k "$KEYCHAIN" -f pkcs12 \
    -P "$MACOS_DEVID_P12_PASSWORD" \
    -T /usr/bin/codesign -T /usr/bin/security >/dev/null \
    || die "не удалось импортировать .p12 (неверный файл или пароль)"
  rm -f "$p12_file"
  # Без partition list codesign упрётся в диалог доступа к ключу.
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
    -k "$keychain_password" "$KEYCHAIN" >/dev/null
  # Keychain нужен в списке поиска: codesign достраивает по нему цепочку.
  read_search_list
  security list-keychains -d user -s "$KEYCHAIN" ${SEARCH_LIST[@]+"${SEARCH_LIST[@]}"}
  KEYCHAIN_ARGS=(--keychain "$KEYCHAIN")

  if [ -z "$SIGN_IDENTITY" ]; then
    identities="$(security find-identity -v -p codesigning "$KEYCHAIN" \
      | grep '"Developer ID Application: ' || true)"
    count="$(printf '%s' "$identities" | grep -c . || true)"
    [ "$count" -eq 1 ] \
      || die "в .p12 ожидалась ровно одна identity «Developer ID Application», найдено: $count"
    # Подписываем по SHA-1: имя может совпасть с identity в других keychain.
    SIGN_IDENTITY="$(printf '%s\n' "$identities" | awk '{print $2}')"
    log "    identity: $(printf '%s\n' "$identities" | sed -E 's/^[^"]*//')"
  fi
fi

# --- Подпись и проверка. -----------------------------------------------------
log "==> codesign $BINARY (identifier $SIGN_IDENTIFIER)"
codesign --force --options runtime --timestamp \
  --identifier "$SIGN_IDENTIFIER" \
  ${KEYCHAIN_ARGS[@]+"${KEYCHAIN_ARGS[@]}"} \
  --sign "$SIGN_IDENTITY" "$BINARY"

log "==> codesign --verify --strict (все архитектуры)"
codesign --verify --strict --all-architectures --verbose=2 "$BINARY"

log "==> codesign -dvv"
details="$(codesign -dvv "$BINARY" 2>&1)"
printf '%s\n' "$details"
printf '%s\n' "$details" | grep -q '^Authority=Developer ID Application: ' \
  || log "ПРЕДУПРЕЖДЕНИЕ: подпись не сертификатом Developer ID Application — нотаризация её не примет"
printf '%s\n' "$details" | grep -q 'flags=.*runtime' \
  || die "в подписи нет hardened runtime"
printf '%s\n' "$details" | grep -q '^Timestamp=' \
  || die "в подписи нет secure timestamp"

if [ "$NOTARIZE" != true ]; then
  exit 0
fi

# --- Нотаризация. ------------------------------------------------------------
log "==> Нотаризация"
key_file="$TMP_DIR/AuthKey_${APPLE_NOTARY_KEY_ID}.p8"
printf '%s' "$APPLE_NOTARY_KEY_P8_BASE64" | base64 --decode > "$key_file" \
  || die "APPLE_NOTARY_KEY_P8_BASE64 не декодируется из base64"
chmod 600 "$key_file"
notary_auth=(--key "$key_file" --key-id "$APPLE_NOTARY_KEY_ID" --issuer "$APPLE_NOTARY_ISSUER_ID")

zip_file="$TMP_DIR/$(basename "$BINARY").zip"
ditto -c -k --keepParent "$BINARY" "$zip_file"

result="$TMP_DIR/notary-submit.json"
submit_rc=0
xcrun notarytool submit "$zip_file" "${notary_auth[@]}" \
  --wait --timeout "$NOTARY_TIMEOUT" --output-format json > "$result" || submit_rc=$?

submission_id="$(plutil -extract id raw -o - "$result" 2>/dev/null || true)"
status="$(plutil -extract status raw -o - "$result" 2>/dev/null || true)"
message="$(plutil -extract message raw -o - "$result" 2>/dev/null || true)"
log "    submission: ${submission_id:-неизвестно}"
log "    status: ${status:-неизвестно}${message:+ ($message)}"

if [ "$submit_rc" -ne 0 ] || [ "$status" != "Accepted" ]; then
  if [ -n "$submission_id" ]; then
    log "==> Журнал нотаризации"
    notary_log="$TMP_DIR/notary-log.json"
    if xcrun notarytool log "$submission_id" "${notary_auth[@]}" "$notary_log" >/dev/null; then
      cat "$notary_log" >&2
    fi
  else
    # Отправка не дошла до Apple: показываем ответ notarytool как есть.
    cat "$result" >&2
  fi
  die "нотаризация не прошла (код $submit_rc, статус ${status:-нет})"
fi

# Для голого бинарника spctl по умолчанию отвечает «не приложение»; контекст
# primary-signature показывает источник доверия (ожидается Notarized Developer ID).
# Сразу после Accepted онлайн-проверка может ещё не видеть билет — не фатально.
log "==> spctl --assess (информационно)"
spctl --assess --type open --context context:primary-signature -vv "$BINARY" 2>&1 || true
