import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod/v4";
import { MAX_BINARY_BYTES, type FileSandbox } from "../fileSandbox.js";
import type { YandexWikiClient } from "../yandexWikiClient.js";
import { runWikiCall } from "./shared.js";

const sessionIdSchema = z.string().uuid();
const sourceSchema = z.discriminatedUnion("type", [
  z.object({
    type: z.literal("base64"),
    data: z.string()
  }),
  z.object({
    type: z.literal("path"),
    path: z.string().min(1),
    offset: z.number().int().nonnegative().optional().default(0),
    length: z.number().int().positive().max(16 * 1024 * 1024).optional()
  })
]);

export function registerUploadSessionTools(
  server: McpServer,
  client: YandexWikiClient,
  fileSandbox: FileSandbox
): void {
  server.registerTool(
    "wiki_create_upload_session",
    {
      title: "Создать сессию загрузки",
      description: "Создает multipart-сессию загрузки файла.",
      inputSchema: {
        file_name: z.string().min(1),
        file_size: z.number().int().positive().safe()
      },
      annotations: {
        destructiveHint: false,
        idempotentHint: false
      }
    },
    async ({ file_name, file_size }) =>
      runWikiCall(() =>
        client.request("POST", "/upload_sessions", {
          body: {
            file_name,
            file_size
          }
        })
      )
  );

  server.registerTool(
    "wiki_abort_all_upload_sessions",
    {
      title: "Прервать все сессии загрузки",
      description: "Прерывает все активные сессии загрузки текущего пользователя.",
      inputSchema: {},
      annotations: {
        destructiveHint: true,
        idempotentHint: true
      }
    },
    async () => runWikiCall(() => client.request("POST", "/upload_sessions/abort_all"))
  );

  server.registerTool(
    "wiki_get_upload_session",
    {
      title: "Получить сессию загрузки",
      description: "Возвращает состояние сессии загрузки файла.",
      inputSchema: {
        session_id: sessionIdSchema
      },
      annotations: {
        readOnlyHint: true
      }
    },
    async ({ session_id }) => runWikiCall(() => client.request("GET", `/upload_sessions/${session_id}`))
  );

  server.registerTool(
    "wiki_upload_file_part",
    {
      title: "Загрузить часть файла",
      description: "Передает binary-часть размером до 16 МиБ в сессию загрузки.",
      inputSchema: {
        session_id: sessionIdSchema,
        part_number: z.number().int().min(1).max(10_000),
        is_last_part: z.boolean().optional().default(false),
        source: sourceSchema
      },
      annotations: {
        destructiveHint: false,
        idempotentHint: true
      }
    },
    async ({ session_id, part_number, is_last_part, source }) =>
      runWikiCall(async () => {
        const data = await fileSandbox.read(source);
        validatePartSize(data.byteLength, is_last_part);
        return client.request("PUT", `/upload_sessions/${session_id}/upload_part`, {
          query: {
            part_number
          },
          body: {
            type: "binary",
            value: data,
            contentType: "application/octet-stream"
          },
          responseType: "json"
        });
      })
  );

  server.registerTool(
    "wiki_finish_upload_session",
    {
      title: "Завершить сессию загрузки",
      description: "Собирает загруженные части и завершает сессию.",
      inputSchema: {
        session_id: sessionIdSchema
      },
      annotations: {
        destructiveHint: false,
        idempotentHint: false
      }
    },
    async ({ session_id }) =>
      runWikiCall(() => client.request("POST", `/upload_sessions/${session_id}/finish`))
  );

  server.registerTool(
    "wiki_abort_upload_session",
    {
      title: "Прервать сессию загрузки",
      description: "Прерывает указанную сессию загрузки.",
      inputSchema: {
        session_id: sessionIdSchema
      },
      annotations: {
        destructiveHint: true,
        idempotentHint: true
      }
    },
    async ({ session_id }) =>
      runWikiCall(() => client.request("POST", `/upload_sessions/${session_id}/abort`))
  );
}

function validatePartSize(size: number, isLastPart: boolean): void {
  const minimumPartSize = 5 * 1024 * 1024;
  if (size === 0) {
    throw new Error("Часть файла не должна быть пустой");
  }
  if (size > MAX_BINARY_BYTES) {
    throw new Error("Размер части файла не должен превышать 16 МиБ");
  }
  if (!isLastPart && size < minimumPartSize) {
    throw new Error("Размер части файла должен быть не меньше 5 МиБ, кроме последней части");
  }
}
