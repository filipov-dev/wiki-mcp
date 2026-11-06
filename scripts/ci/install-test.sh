#!/bin/sh
# Проверка install.sh на локальном «релизе» из install-fixture.sh, без сети.
# POSIX sh: запускается в Alpine, Debian slim и на macOS.
#
#   scripts/ci/install-test.sh <fixture-dir>
#
# Сценарии: установка через `tar -xzO | sh` (как с codeload) в ~/.local/bin
# и предупреждение про PATH; повтор — «уже установлено»; обновление чужой
# версии; --version (с «v» и без), --prefix, --bin-dir, --force, --list;
# неизвестная версия; подменённый архив (сумма не сходится — бинарник не
# тронут); локальная копия install.sh без встроенного списка.
# Если в системе нет ни curl, ни wget, проверяется понятная ошибка, и
# скрипт просит запустить себя после установки curl (так делает CI в Debian slim).
set -eu

log() { printf '%s\n' "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

[ $# -eq 1 ] || { log "usage: $0 <fixture-dir>"; exit 2; }
FIX="$(cd "$1" && pwd)"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TAG="$(cat "$FIX/tag")"
VERSION="${TAG#v}"
[ -f "$FIX/installer.tar.gz" ] || die "нет $FIX/installer.tar.gz (install-fixture.sh)"

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
mkdir -p "$HOME"
export WIKI_MCP_INSTALL_TEST=1
unset WIKI_MCP_INSTALL_RELEASES

if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  os="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-$ID}")"
else
  os="$(uname -s) $(uname -r)"
fi
log "==> $os, $(uname -m), install.sh для $TAG"

# run_installer <log> [args...]: install.sh из tar.gz ветки install через pipe.
run_installer() {
  out="$1"
  shift
  tar -xzOf "$FIX/installer.tar.gz" | sh -s -- "$@" >"$out" 2>&1
}
expect_version() {
  [ -x "$1" ] || die "нет бинарника $1"
  got="$("$1" --version </dev/null)"
  [ "$got" = "wiki-mcp $VERSION" ] || die "$1 --version: '$got', ожидалось 'wiki-mcp $VERSION'"
}
show() { sed 's/^/    | /' "$1" >&2; }

if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
  log "==> Нет curl и wget: ожидается понятная ошибка"
  if run_installer "$T/no-dl.log"; then
    die "install.sh отработал без curl и wget"
  fi
  grep -q 'curl or wget is required' "$T/no-dl.log" || { show "$T/no-dl.log"; die "нет понятной ошибки"; }
  show "$T/no-dl.log"
  log "==> Поставьте curl и запустите проверку снова"
  exit 3
fi

log "==> Установка по умолчанию: ~/.local/bin"
run_installer "$T/1.log" || { show "$T/1.log"; die "установка не удалась"; }
show "$T/1.log"
expect_version "$HOME/.local/bin/wiki-mcp"
grep -q 'Checksum OK' "$T/1.log" || die "нет сообщения о проверке суммы"
grep -q 'is not in PATH' "$T/1.log" || die "нет предупреждения про PATH"

log "==> Повтор: уже установлено"
run_installer "$T/2.log" || { show "$T/2.log"; die "повтор не удался"; }
grep -q 'is already installed' "$T/2.log" || { show "$T/2.log"; die "повтор не сообщил, что версия уже стоит"; }

log "==> Обновление другой версии"
printf '#!/bin/sh\necho "wiki-mcp 0.0.1"\n' > "$HOME/.local/bin/wiki-mcp"
chmod 0755 "$HOME/.local/bin/wiki-mcp"
run_installer "$T/3.log" || { show "$T/3.log"; die "обновление не удалось"; }
expect_version "$HOME/.local/bin/wiki-mcp"

log "==> --version без «v», --prefix; каталог в PATH — без предупреждения"
PATH="$T/prefix/bin:$PATH" run_installer "$T/4.log" --version "$VERSION" --prefix "$T/prefix" \
  || { show "$T/4.log"; die "--prefix не сработал"; }
expect_version "$T/prefix/bin/wiki-mcp"
if grep -q 'is not in PATH' "$T/4.log"; then
  show "$T/4.log"
  die "лишнее предупреждение про PATH"
fi

log "==> --bin-dir и --force"
run_installer "$T/5.log" --version "$TAG" --bin-dir "$T/bin dir" || { show "$T/5.log"; die "--bin-dir не сработал"; }
expect_version "$T/bin dir/wiki-mcp"
run_installer "$T/6.log" --bin-dir "$T/bin dir" --force || { show "$T/6.log"; die "--force не сработал"; }
grep -q 'Installed' "$T/6.log" || { show "$T/6.log"; die "--force не переустановил"; }

log "==> --list"
run_installer "$T/7.log" --list || { show "$T/7.log"; die "--list не сработал"; }
grep -qx "$TAG" "$T/7.log" || { show "$T/7.log"; die "--list не показал $TAG"; }

log "==> Неизвестная версия"
if run_installer "$T/8.log" --version v999.0.0 --bin-dir "$T/none"; then
  die "неизвестная версия установилась"
fi
grep -q 'is not available' "$T/8.log" || { show "$T/8.log"; die "нет понятной ошибки про версию"; }
[ ! -e "$T/none" ] || die "для неизвестной версии создан каталог"

log "==> Подменённый архив: сумма не сходится"
mkdir "$T/bad"
for f in "$FIX"/wiki-mcp-*.tar.gz; do
  cp "$f" "$T/bad/"
done
for f in "$T"/bad/wiki-mcp-*.tar.gz; do
  printf 'tampered' >> "$f"
done
sed "s#file://$FIX/wiki-mcp-#file://$T/bad/wiki-mcp-#" "$FIX/assets" \
  | sed "s/^/$TAG /" > "$T/bad.releases"
cp "$HOME/.local/bin/wiki-mcp" "$T/before"
if WIKI_MCP_INSTALL_RELEASES="$T/bad.releases" run_installer "$T/9.log" --force; then
  die "подменённый архив установился"
fi
grep -q 'checksum mismatch' "$T/9.log" || { show "$T/9.log"; die "нет ошибки про сумму"; }
cmp -s "$T/before" "$HOME/.local/bin/wiki-mcp" || die "после ошибки суммы бинарник изменился"

log "==> Локальная копия install.sh без встроенного списка"
sed "s/^/$TAG /" "$FIX/assets" > "$T/good.releases"
WIKI_MCP_INSTALL_RELEASES="$T/good.releases" sh "$ROOT/install.sh" --bin-dir "$T/local" >"$T/10.log" 2>&1 \
  || { show "$T/10.log"; die "локальная копия не установила"; }
expect_version "$T/local/wiki-mcp"

log "==> Готово: install.sh работает"
