import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod/v4";
import type { BinaryDestination, FileSandbox } from "../fileSandbox.js";
import type { WikiBinaryResponse, YandexWikiClient } from "../yandexWikiClient.js";
import { runWikiCall } from "./shared.js";

const destinationSchema = z.discriminatedUnion("type", [
  z.object({
    type: z.literal("base64")
  }),
  z.object({
    type: z.literal("path"),
    path: z.string().min(1),
    overwrite: z.boolean().optional().default(false)
  })
]);

export function registerAttachmentTools(
  server: McpServer,
  client: YandexWikiClient,
  fileSandbox: FileSandbox
): void {
  server.registerTool(
    "wiki_download_attachment_by_slug",
    {
      title: "Скачать вложение по slug и имени",
      description: "Скачивает вложение по slug страницы и имени файла без повреждения бинарных данных.",
      inputSchema: {
        slug: z.string().min(1),
        file_name: z.string().min(1),
        destination: destinationSchema
      },
      annotations: {
        readOnlyHint: true
      }
    },
    async ({ slug, file_name, destination }) =>
      runWikiCall(() =>
        downloadAttachment(client, fileSandbox, "/pages/attachments/download_by_url", destination, {
          url: `${slug.replace(/^\/+|\/+$/g, "")}/.files/${file_name}`,
          download: true
        })
      )
  );

  server.registerTool(
    "wiki_list_attachments",
    {
      title: "Получить вложения страницы",
      description: "Возвращает прикрепленные к странице файлы.",
      inputSchema: {
        page_id: z.number().int().positive(),
        cursor: z.string().min(1).optional(),
        order_by: z.enum(["name", "size", "created_at"]).optional(),
        order_direction: z.enum(["asc", "desc"]).optional().default("asc"),
        page_size: z.number().int().min(1).max(100).optional().default(50)
      },
      annotations: {
        readOnlyHint: true
      }
    },
    async ({ page_id, cursor, order_by, order_direction, page_size }) =>
      runWikiCall(() =>
        client.request("GET", `/pages/${page_id}/attachments`, {
          query: {
            cursor,
            order_by,
            order_direction,
            page_size
          }
        })
      )
  );

  server.registerTool(
    "wiki_attach_uploaded_files",
    {
      title: "Прикрепить загруженные файлы",
      description: "Прикрепляет к странице файлы из завершенных сессий загрузки.",
      inputSchema: {
        page_id: z.number().int().positive(),
        upload_sessions: z.array(z.string().uuid()).min(1)
      },
      annotations: {
        destructiveHint: false,
        idempotentHint: false
      }
    },
    async ({ page_id, upload_sessions }) =>
      runWikiCall(() =>
        client.request("POST", `/pages/${page_id}/attachments`, {
          body: {
            upload_sessions
          }
        })
      )
  );

  server.registerTool(
    "wiki_download_attachment_by_id",
    {
      title: "Скачать вложение по ID",
      description: "Скачивает вложение по ID страницы и постоянному ID файла.",
      inputSchema: {
        page_id: z.number().int().positive(),
        file_id: z.number().int().positive(),
        destination: destinationSchema
      },
      annotations: {
        readOnlyHint: true
      }
    },
    async ({ page_id, file_id, destination }) =>
      runWikiCall(() =>
        downloadAttachment(
          client,
          fileSandbox,
          `/pages/${page_id}/attachments/${file_id}/download`,
          destination
        )
      )
  );

  server.registerTool(
    "wiki_delete_attachment",
    {
      title: "Удалить вложение",
      description: "Удаляет прикрепленный к странице файл.",
      inputSchema: {
        page_id: z.number().int().positive(),
        file_id: z.number().int().positive()
      },
      annotations: {
        destructiveHint: true,
        idempotentHint: false
      }
    },
    async ({ page_id, file_id }) =>
      runWikiCall(() => client.request("DELETE", `/pages/${page_id}/attachments/${file_id}`))
  );
}

async function downloadAttachment(
  client: YandexWikiClient,
  fileSandbox: FileSandbox,
  path: string,
  destination: BinaryDestination,
  query?: Record<string, string | boolean>
) {
  const response = await client.request<WikiBinaryResponse>("GET", path, {
    query,
    responseType: "binary"
  });
  const output = await fileSandbox.write(destination, response);
  const { contentType, ...rest } = output;
  return {
    ...rest,
    content_type: contentType
  };
}
