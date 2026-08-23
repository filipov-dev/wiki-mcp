import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod/v4";
import { DEFAULT_FILE_INGRESS_MAX_BYTES, type FileIngressTicket } from "../fileIngress.js";
import { jsonResult } from "./shared.js";

export interface FileIngressService {
  create(fileName: string, fileSize: number, baseUrl: string): Promise<FileIngressTicket>;
}

export function registerFileIngressTool(
  server: McpServer,
  service?: FileIngressService,
  baseUrl = "http://localhost:3000"
): void {
  server.registerTool(
    "wiki_create_file_ingress",
    {
      title: "Подготовить прямую передачу файла",
      description:
        "Создает одноразовый URL для потоковой передачи файла из песочницы агента в WIKI_FILES_ROOT. Выполните HTTP PUT или curl --upload-file с application/octet-stream, затем используйте возвращенный path в wiki_upload_file_part. Не читайте файл как base64.",
      inputSchema: {
        file_name: z.string().min(1).describe("Только имя файла без каталогов."),
        file_size: z
          .number()
          .int()
          .positive()
          .max(DEFAULT_FILE_INGRESS_MAX_BYTES)
          .safe()
          .describe("Точный размер файла в байтах, не более 256 МиБ.")
      },
      annotations: {
        destructiveHint: false,
        idempotentHint: false
      }
    },
    async ({ file_name, file_size }) => {
      if (service === undefined) {
        return {
          isError: true,
          content: [{ type: "text" as const, text: "File ingress отключен: задайте WIKI_FILES_ROOT" }]
        };
      }

      return jsonResult(await service.create(file_name, file_size, baseUrl));
    }
  );
}
