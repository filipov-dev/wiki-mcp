#!/usr/bin/env bash
# Формула Homebrew для релиза: шаблон + суммы + адреса архивов.
#
#   scripts/release/homebrew-formula.sh <tag> <sha256sums-file> --url-base <url>
#   scripts/release/homebrew-formula.sh <tag> <sha256sums-file> --links-json <file>
#
# Печатает Formula/wiki-mcp.rb в stdout. Результат зависит только от
# аргументов: шаблон scripts/release/homebrew/wiki-mcp.rb.in, суммы из
# SHA256SUMS (формат sha256sum) и адреса трёх архивов.
#
# Адреса архивов:
#   --url-base <url>     адрес архива = <url>/<имя архива>. update-tap.sh
#                        передаёт адрес загрузки релиза GitHub:
#                        https://github.com/<org>/<repo>/releases/download/<tag>;
#   --links-json <file>  {"tag", "status", "assets": [{"name", "link"}]}:
#                        адрес архива — поле link ассета с тем же именем
#                        (update-tap.sh --links-json, для ручного запуска).
#
# Адреса проверяются: только https, без символов, которые ломают строку Ruby
# (", \, #, пробелы), и без признаков подписанной временной ссылки
# (X-Amz-Signature, Expires= и т. п.): формула с такой ссылкой перестанет
# работать, когда ссылка истечёт.
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }
usage() {
  log "usage: $0 <tag> <sha256sums-file> (--url-base <url> | --links-json <file>)"
  exit 2
}

[ $# -ge 4 ] || usage
TAG="$1"
SUMS="$2"
shift 2
URL_BASE=""
LINKS_JSON=""
while [ $# -gt 0 ]; do
  case "$1" in
    --url-base) [ $# -ge 2 ] || usage; URL_BASE="${2%/}"; shift 2 ;;
    --links-json) [ $# -ge 2 ] || usage; LINKS_JSON="$2"; shift 2 ;;
    *) usage ;;
  esac
done
if [ -n "$URL_BASE" ] && [ -n "$LINKS_JSON" ]; then usage; fi
if [ -z "$URL_BASE" ] && [ -z "$LINKS_JSON" ]; then usage; fi

if ! printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
  die "тег '$TAG' не похож на релизный (ожидается vX.Y.Z или vX.Y.Z-pre)"
fi
VERSION="${TAG#v}"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TEMPLATE="$ROOT/scripts/release/homebrew/wiki-mcp.rb.in"
[ -f "$TEMPLATE" ] || die "нет шаблона $TEMPLATE"
[ -f "$SUMS" ] || die "нет файла сумм $SUMS"
if [ -n "$LINKS_JSON" ]; then
  [ -f "$LINKS_JSON" ] || die "нет файла $LINKS_JSON"
  command -v jq >/dev/null 2>&1 || die "для --links-json нужен jq"
  jq -e 'type == "object" and (.assets | type == "array")' "$LINKS_JSON" >/dev/null 2>&1 \
    || die "$LINKS_JSON: ожидается ответ API релиза с полем assets"
  json_tag="$(jq -r '.tag // empty' "$LINKS_JSON")"
  [ -z "$json_tag" ] || [ "$json_tag" = "$TAG" ] \
    || die "$LINKS_JSON описывает релиз $json_tag, а не $TAG"
  json_status="$(jq -r '.status // empty' "$LINKS_JSON")"
  [ -z "$json_status" ] || [ "$json_status" = published ] \
    || die "релиз $TAG в статусе '$json_status': формуле нужен опубликованный релиз"
fi

# sha256 <имя архива>: сумма из SHA256SUMS. Принимаются "<sum>  <name>" и
# "<sum> *<name>" (двоичный режим sha256sum).
sha256_of() {
  local name="$1" found
  found="$(awk -v n="$name" '{ f = $2; sub(/^\*/, "", f) } NF == 2 && f == n { print $1 }' "$SUMS")"
  [ -n "$found" ] || die "в $SUMS нет суммы для $name"
  [ "$(printf '%s\n' "$found" | wc -l | tr -d ' ')" = 1 ] || die "в $SUMS несколько сумм для $name"
  printf '%s' "$found" | grep -Eq '^[0-9a-f]{64}$' || die "в $SUMS неверная сумма для $name"
  printf '%s' "$found"
}

url_of() {
  local name="$1" url
  if [ -n "$URL_BASE" ]; then
    url="$URL_BASE/$name"
  else
    url="$(jq -r --arg n "$name" '[.assets[] | select(.name == $n) | .link // empty] | if length == 1 then .[0] else empty end' "$LINKS_JSON")"
    [ -n "$url" ] || die "в $LINKS_JSON нет ровно одного ассета $name со ссылкой"
  fi
  # Адрес попадает в строку Ruby в двойных кавычках: запрещаем всё, что её
  # ломает или включает интерполяцию.
  printf '%s' "$url" | grep -Eq '^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._~:/?@!$&()*+,;=%-]*$' \
    || die "недопустимый адрес для $name: $url"
  if printf '%s' "$url" | grep -Eiq '[?&](x-amz-(signature|expires|credential|security-token)|expires|signature|sig|se|token)='; then
    die "адрес $name похож на временную подписанную ссылку, формула с ним сломается: $url"
  fi
  printf '%s' "$url"
}

export VERSION
# brew сам извлекает версию из имени файла в адресе, и `brew audit --strict`
# считает явный `version` тогда лишним. Если хоть один адрес не кончается именем
# архива (ссылка API может быть непрозрачной), версия указывается явно.
OMIT_VERSION=1
for platform in macos-universal linux-x86_64 linux-aarch64; do
  name="wiki-mcp-$TAG-$platform.tar.gz"
  key="$(printf '%s' "$platform" | tr 'a-z-' 'A-Z_')"
  sum="$(sha256_of "$name")"
  url="$(url_of "$name")"
  export "${key}_SHA256=$sum" "${key}_URL=$url"
  path="${url%%\?*}"
  [ "${path##*/}" = "$name" ] || OMIT_VERSION=0
done
export OMIT_VERSION

# Подстановка @NAME@ -> ENVIRON["NAME"] без регулярных выражений в значении:
# & и \ в адресах не имеют особого смысла. Неизвестный плейсхолдер — ошибка.
awk '
  ENVIRON["OMIT_VERSION"] == 1 && $0 == "  version \"@VERSION@\"" { next }
  {
    line = $0; out = ""
    while (match(line, /@[A-Z0-9_]+@/)) {
      key = substr(line, RSTART + 1, RLENGTH - 2)
      if (!(key in ENVIRON)) { print "неизвестный плейсхолдер @" key "@" > "/dev/stderr"; exit 1 }
      out = out substr(line, 1, RSTART - 1) ENVIRON[key]
      line = substr(line, RSTART + RLENGTH)
    }
    print out line
  }
' "$TEMPLATE"
