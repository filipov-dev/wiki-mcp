import { z } from "zod/v4";

const configSchema = z.object({
  host: z.string().default("0.0.0.0"),
  port: z.coerce.number().int().min(1).max(65535).default(3000),
  mcpPath: z.string().regex(/^\//).default("/mcp"),
  yandexWikiBaseUrl: z.url().default("https://api.wiki.yandex.net/v1"),
  yandexWikiToken: z.string().min(1, "YANDEX_WIKI_TOKEN обязателен"),
  yandexWikiAuthType: z.enum(["oauth", "iam"]).default("oauth"),
  yandexWikiOrgId: z.string().min(1, "YANDEX_WIKI_ORG_ID обязателен"),
  yandexWikiOrgType: z.enum(["org360", "cloud"]).default("org360"),
  wikiFilesRoot: z.string().min(1).optional()
});

export type AppConfig = z.infer<typeof configSchema>;

export function readConfig(env: NodeJS.ProcessEnv = process.env): AppConfig {
  // Все имена переменных оставлены явными: так проще сопоставить `.env`,
  // Docker Compose и инструкции Yandex Wiki по заголовкам авторизации.
  return configSchema.parse({
    host: env.HOST,
    port: env.PORT,
    mcpPath: env.MCP_PATH,
    yandexWikiBaseUrl: env.YANDEX_WIKI_BASE_URL,
    yandexWikiToken: env.YANDEX_WIKI_TOKEN,
    yandexWikiAuthType: env.YANDEX_WIKI_AUTH_TYPE,
    yandexWikiOrgId: env.YANDEX_WIKI_ORG_ID,
    yandexWikiOrgType: env.YANDEX_WIKI_ORG_TYPE,
    wikiFilesRoot: env.WIKI_FILES_ROOT || undefined
  });
}
