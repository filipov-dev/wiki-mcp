#!/usr/bin/env bash
# Быстрая проверка, что раннер достаёт до GitHub: API и хоста загрузки ассетов.
#
#   scripts/ci/github-reach.sh
#
# Первый шаг задач релиза на macOS и Windows: сборка там идёт 20–45 минут, и
# без сети до GitHub она упала бы только на загрузке архива. Токен не нужен:
# проверяется только соединение (любой HTTP-ответ), а не права.
set -euo pipefail

for url in https://api.github.com/ https://uploads.github.com/; do
  code="$(curl --proto '=https' -sS --retry 3 --retry-delay 5 --retry-all-errors \
    --connect-timeout 20 --max-time 60 -o /dev/null -w '%{http_code}' "$url")" || {
    printf 'ОШИБКА: %s недоступен с этого раннера\n' "$url" >&2
    exit 1
  }
  printf '%s: HTTP %s\n' "$url" "$code" >&2
done
