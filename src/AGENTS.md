# Инструкции для `src`

- Код должен оставаться строгим TypeScript без `any`, кроме границ с внешним JSON API.
- Комментарии нужны там, где они помогают понять контракт Yandex Wiki или MCP; не дублируйте очевидный код.
- Валидацию входных параметров tools описывайте через `zod`.
- Ошибки Yandex Wiki отдавайте в MCP tool как текст с HTTP статусом и телом ошибки без утечки токенов.
- `yandexWikiClient.ts` отвечает за JSON/binary HTTP transport; binary response нельзя читать через `text()`.
- `fileSandbox.ts` — единственная граница чтения и записи локальных файлов. Не обходите проверку `WIKI_FILES_ROOT` из MCP tools.
- Новые группы tools размещайте в `src/tools/`; `tools.ts` остается точкой композиции сервера.
- `wiki_raw_request` остается JSON-only. Binary-файлы передавайте только через typed tools с лимитами.
