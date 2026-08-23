import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod/v4";
import { FileSandbox } from "./fileSandbox.js";
import { registerAttachmentTools } from "./tools/attachments.js";
import { registerFileIngressTool, type FileIngressService } from "./tools/fileIngress.js";
import { runWikiCall } from "./tools/shared.js";
import { registerUploadSessionTools } from "./tools/uploadSessions.js";
import { type QueryValue, type YandexWikiClient } from "./yandexWikiClient.js";

const fieldsSchema = z
  .array(z.enum(["attributes", "breadcrumbs", "content", "redirect"]))
  .optional()
  .describe("Дополнительные блоки ответа Yandex Wiki. Передаются как query fields через запятую.");

const pageTypeSchema = z.enum(["page", "grid", "cloud_page", "wysiwyg", "template"]);
const locationSchema = z.enum(["top", "bottom"]);

function fieldsToQuery(fields: string[] | undefined): string | undefined {
  return fields?.join(",");
}

export function createWikiMcpServer(
  client: YandexWikiClient,
  fileSandbox = new FileSandbox(undefined),
  fileIngress?: { service: FileIngressService; baseUrl: string }
): McpServer {
  const server = new McpServer(
    {
      name: "yandex-wiki-mcp-server",
      version: "0.1.0"
    },
    {
      capabilities: {
        tools: {}
      }
    }
  );

  server.registerTool(
    "wiki_get_page",
    {
      title: "Получить страницу по slug",
      description: "Возвращает параметры страницы Yandex Wiki по slug через GET /pages.",
      inputSchema: {
        slug: z.string().min(1).describe("Slug страницы, например users/someone/page."),
        fields: fieldsSchema,
        raise_on_redirect: z.boolean().optional().default(false),
        revision_id: z.number().int().positive().optional()
      },
      annotations: {
        readOnlyHint: true
      }
    },
    async ({ slug, fields, raise_on_redirect, revision_id }) =>
      runWikiCall(() =>
        client.request("GET", "/pages", {
          query: {
            slug,
            fields: fieldsToQuery(fields),
            raise_on_redirect,
            revision_id
          }
        })
      )
  );

  server.registerTool(
    "wiki_get_page_by_id",
    {
      title: "Получить страницу по ID",
      description: "Возвращает параметры страницы Yandex Wiki по числовому ID через GET /pages/{id}.",
      inputSchema: {
        id: z.number().int().positive().describe("Числовой ID страницы."),
        fields: fieldsSchema,
        raise_on_redirect: z.boolean().optional().default(false),
        revision_id: z.number().int().positive().optional()
      },
      annotations: {
        readOnlyHint: true
      }
    },
    async ({ id, fields, raise_on_redirect, revision_id }) =>
      runWikiCall(() =>
        client.request("GET", `/pages/${id}`, {
          query: {
            fields: fieldsToQuery(fields),
            raise_on_redirect,
            revision_id
          }
        })
      )
  );

  server.registerTool(
    "wiki_list_descendants",
    {
      title: "Получить список подстраниц",
      description:
        "Возвращает descendant-страницы Yandex Wiki через GET /pages/descendants. Если пользователь просит список всех страниц или подстраниц без уточнения корня, начните со slug=homepage.",
      inputSchema: {
        slug: z
          .string()
          .min(1)
          .optional()
          .default("homepage")
          .describe("Slug корневой страницы, от которой нужно получить все descendant-страницы."),
        fields: fieldsSchema
      },
      annotations: {
        readOnlyHint: true
      }
    },
    async ({ slug, fields }) =>
      runWikiCall(() =>
        client.request("GET", "/pages/descendants", {
          query: {
            slug,
            fields: fieldsToQuery(fields)
          }
        })
      )
  );

  server.registerTool(
    "wiki_create_page",
    {
      title: "Создать страницу",
      description: "Создает страницу Yandex Wiki через POST /pages.",
      inputSchema: {
        title: z.string().min(1).max(255).describe("Заголовок страницы."),
        slug: z.string().min(1).describe("Slug новой страницы."),
        content: z.string().optional().describe("Текст страницы. Для page/wysiwyg обычно YFM/Markdown."),
        page_type: pageTypeSchema.optional().default("page"),
        grid_format: z.enum(["yfm", "wom", "plain"]).optional(),
        cloud_page: z.record(z.string(), z.unknown()).optional(),
        fields: fieldsSchema,
        is_silent: z.boolean().optional().default(false)
      },
      annotations: {
        destructiveHint: false,
        idempotentHint: false
      }
    },
    async ({ title, slug, content, page_type, grid_format, cloud_page, fields, is_silent }) =>
      runWikiCall(() =>
        client.request("POST", "/pages", {
          query: {
            fields: fieldsToQuery(fields),
            is_silent
          },
          body: {
            page_type,
            title,
            slug,
            content,
            grid_format,
            cloud_page
          }
        })
      )
  );

  server.registerTool(
    "wiki_update_page",
    {
      title: "Обновить страницу",
      description: "Обновляет заголовок, контент или редирект страницы через POST /pages/{id}.",
      inputSchema: {
        id: z.number().int().positive().describe("Числовой ID страницы."),
        title: z.string().min(1).max(255).optional(),
        content: z.string().optional(),
        redirect: z
          .object({
            page: z
              .object({
                id: z.number().int().positive().optional(),
                slug: z.string().min(1).optional()
              })
              .nullable()
          })
          .optional()
          .describe("Редирект в формате Yandex Wiki API; page=null снимает редирект."),
        fields: fieldsSchema,
        allow_merge: z.boolean().optional().default(false),
        is_silent: z.boolean().optional().default(false)
      },
      annotations: {
        destructiveHint: false,
        idempotentHint: false
      }
    },
    async ({ id, title, content, redirect, fields, allow_merge, is_silent }) =>
      runWikiCall(() =>
        client.request("POST", `/pages/${id}`, {
          query: {
            allow_merge,
            fields: fieldsToQuery(fields),
            is_silent
          },
          body: {
            title,
            content,
            redirect
          }
        })
      )
  );

  server.registerTool(
    "wiki_append_content",
    {
      title: "Добавить контент",
      description: "Добавляет контент в тело страницы, секцию или якорь через POST /pages/{id}/append-content.",
      inputSchema: {
        id: z.number().int().positive().describe("Числовой ID страницы."),
        content: z.string().min(1),
        target: z.enum(["body", "section", "anchor"]).optional().default("body"),
        location: locationSchema.optional().default("bottom"),
        section_id: z.number().int().positive().optional(),
        anchor_name: z.string().min(1).optional(),
        anchor_fallback: z.boolean().optional().default(false),
        anchor_regex: z.boolean().optional().default(false),
        fields: fieldsSchema,
        is_silent: z.boolean().optional().default(false)
      },
      annotations: {
        destructiveHint: false,
        idempotentHint: false
      }
    },
    async (args) =>
      runWikiCall(() => {
        const body: Record<string, unknown> = {
          content: args.content
        };

        // API принимает ровно одну область вставки: body, section или anchor.
        if (args.target === "section") {
          body.section = {
            id: args.section_id,
            location: args.location
          };
        } else if (args.target === "anchor") {
          body.anchor = {
            name: args.anchor_name,
            fallback: args.anchor_fallback,
            regex: args.anchor_regex
          };
        } else {
          body.body = {
            location: args.location
          };
        }

        return client.request("POST", `/pages/${args.id}/append-content`, {
          query: {
            fields: fieldsToQuery(args.fields),
            is_silent: args.is_silent
          },
          body
        });
      })
  );

  server.registerTool(
    "wiki_delete_page",
    {
      title: "Удалить страницу",
      description: "Удаляет страницу через DELETE /pages/{id}. В Yandex Wiki удаленную страницу можно восстановить ограниченное время.",
      inputSchema: {
        id: z.number().int().positive().describe("Числовой ID страницы.")
      },
      annotations: {
        destructiveHint: true,
        idempotentHint: false
      }
    },
    async ({ id }) => runWikiCall(() => client.request("DELETE", `/pages/${id}`))
  );

  server.registerTool(
    "wiki_raw_request",
    {
      title: "Произвольный запрос к Yandex Wiki API",
      description:
        "Выполняет относительный JSON-запрос к Public API. Используйте для разделов, для которых еще нет typed tool: комментарии, ресурсы, таблицы, пользователи, операции.",
      inputSchema: {
        method: z.enum(["GET", "POST", "PUT", "PATCH", "DELETE"]),
        path: z
          .string()
          .regex(/^\/\S*$/)
          .describe("Путь относительно /v1, например /pages/123/resources."),
        query: z.record(z.string(), z.union([z.string(), z.number(), z.boolean(), z.null()])).optional(),
        body: z.unknown().optional()
      }
    },
    async ({ method, path, query, body }) =>
      runWikiCall(() =>
        client.request(method, path, {
          query: query as Record<string, QueryValue> | undefined,
          body
        })
      )
  );

  registerAttachmentTools(server, client, fileSandbox);
  registerUploadSessionTools(server, client, fileSandbox);
  registerFileIngressTool(server, fileIngress?.service, fileIngress?.baseUrl);

  return server;
}
