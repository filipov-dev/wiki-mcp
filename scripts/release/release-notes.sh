#!/usr/bin/env bash
# Описание релиза (Markdown) по файлу SHA256SUMS.
#
#   scripts/release/release-notes.sh <tag> <SHA256SUMS> [--links <github-release-url>]
#
# Строки таблицы — по архивам из SHA256SUMS: у старых релизов нет
# Windows-архива, и описание показывает ровно то, что есть в релизе.
#
# Без --links — описание релиза на GitHub, где архивы лежат вложениями.
# С --links <адрес релиза на GitHub> — описание релиза в SourceCraft: архивов
# там нет, вместо имён — прямые ссылки на файлы релиза GitHub
# (<адрес>/../download/<tag>/<имя>).
set -euo pipefail

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

[ $# -eq 2 ] || [ $# -eq 4 ] || { printf 'usage: %s <tag> <SHA256SUMS> [--links <github-release-url>]\n' "$0" >&2; exit 2; }
TAG="$1"
SUMS="$2"
LINKS=""
if [ $# -eq 4 ]; then
  [ "$3" = --links ] || die "неизвестный аргумент $3"
  LINKS="$4"
  printf '%s' "$LINKS" | grep -Eq '^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/releases/tag/v[0-9A-Za-z.-]+$' \
    || die "--links: ожидается адрес релиза https://github.com/<org>/<repo>/releases/tag/<tag>"
fi
[ -f "$SUMS" ] || die "нет файла $SUMS"
BIN=wiki-mcp

# Платформы в порядке таблицы: суффикс архива и подпись.
PLATFORMS=(
  "macos-universal.tar.gz|macOS (universal: Apple silicon and Intel), signed and notarized"
  "linux-x86_64.tar.gz|Linux x86_64 (static, musl)"
  "linux-aarch64.tar.gz|Linux aarch64 (static, musl)"
  "windows-x86_64.zip|Windows x86_64 (not code-signed: SmartScreen may warn on first run)"
)

names="$(awk '{ f = $2; sub(/^\*/, "", f); print f }' "$SUMS")"
rows=""
for entry in "${PLATFORMS[@]}"; do
  name="$BIN-$TAG-${entry%%|*}"
  printf '%s\n' "$names" | grep -Fxq -- "$name" || continue
  if [ -n "$LINKS" ]; then
    cell="[\`$name\`](${LINKS%/tag/*}/download/$TAG/$name)"
  else
    cell="\`$name\`"
  fi
  rows="$rows
| ${entry#*|} | $cell |"
done
[ -n "$rows" ] || die "в $SUMS нет архивов $BIN-$TAG-*"

if [ -n "$LINKS" ]; then
  head="Prebuilt \`$BIN\` $TAG binaries are attached to the [GitHub release]($LINKS)."
else
  head="Prebuilt \`$BIN\` $TAG binaries."
fi

notes="$head

| Platform | Archive |
| --- | --- |$rows

Each archive contains the \`$BIN\` binary, \`README.md\` and the licenses.
For the list of changes, see the commit history.

SHA-256 checksums (also in \`SHA256SUMS\`):

\`\`\`text
$(cat "$SUMS")
\`\`\`"

# Публичный релиз не должен ссылаться на внутренний трекер.
if printf '%s' "$notes" | grep -Eq '(^|[^[:alnum:]_-])MCP-[0-9]+'; then
  die "в описании релиза найден ключ задачи трекера"
fi
printf '%s\n' "$notes"
