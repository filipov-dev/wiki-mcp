import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { createHash } from "node:crypto";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { FileSandbox } from "../src/fileSandbox.js";
import { FileIngressManager } from "../src/fileIngress.js";
import { createWikiMcpServer } from "../src/tools.js";
import type { FileIngressService } from "../src/tools/fileIngress.js";
import { YandexWikiClient } from "../src/yandexWikiClient.js";

const cleanups: Array<() => Promise<void>> = [];

afterEach(async () => {
  await Promise.all(cleanups.splice(0).map((cleanup) => cleanup()));
});

async function createTestClient(
  fetchImpl: typeof fetch = async () => Response.json({ ok: true }),
  filesRoot?: string,
  fileIngress?: { service: FileIngressService; baseUrl: string }
) {
  const wikiClient = new YandexWikiClient({
    baseUrl: "https://api.wiki.yandex.net/v1",
    token: "test-token",
    authType: "oauth",
    orgId: "test-org",
    orgType: "org360",
    fetchImpl
  });
  const server = createWikiMcpServer(wikiClient, new FileSandbox(filesRoot), fileIngress);
  const client = new Client({ name: "test-client", version: "1.0.0" });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  await server.connect(serverTransport);
  await client.connect(clientTransport);
  cleanups.push(async () => {
    await client.close();
    await server.close();
  });
  return client;
}

async function createTempDirectory(prefix: string): Promise<string> {
  const directory = await mkdtemp(join(tmpdir(), prefix));
  cleanups.push(() => rm(directory, { recursive: true, force: true }));
  return directory;
}

function readToolJson(result: Awaited<ReturnType<Client["callTool"]>>): unknown {
  const text = result.content.find((block) => block.type === "text")?.text;
  if (text === undefined) {
    throw new Error("Tool не вернул text content");
  }
  return JSON.parse(text) as unknown;
}

describe("attachment и upload-session tools", () => {
  it("регистрирует типизированные tools для файлов", async () => {
    const client = await createTestClient();

    const { tools } = await client.listTools();
    const names = tools.map((tool) => tool.name);

    expect(names).toEqual(
      expect.arrayContaining([
        "wiki_download_attachment_by_slug",
        "wiki_list_attachments",
        "wiki_attach_uploaded_files",
        "wiki_download_attachment_by_id",
        "wiki_delete_attachment",
        "wiki_create_upload_session",
        "wiki_abort_all_upload_sessions",
        "wiki_get_upload_session",
        "wiki_upload_file_part",
        "wiki_finish_upload_session",
        "wiki_abort_upload_session",
        "wiki_create_file_ingress"
      ])
    );
  });

  it("создает одноразовый URL для прямой передачи файла", async () => {
    const root = await createTempDirectory("wiki-files-root-");
    const client = await createTestClient(undefined, root, {
      service: new FileIngressManager(root),
      baseUrl: "http://localhost:9904"
    });

    const result = await client.callTool({
      name: "wiki_create_file_ingress",
      arguments: { file_name: "report.pdf", file_size: 5 }
    });
    const payload = readToolJson(result) as Record<string, unknown>;

    expect(result.isError).not.toBe(true);
    expect(payload.upload_url).toMatch(/^http:\/\/localhost:9904\/file-ingress\/[0-9a-f-]+$/);
    expect(payload.path).toMatch(/^ingress\/[0-9a-f-]+\/report\.pdf$/);
    expect(payload.expires_at).toEqual(expect.any(String));
  });

  it("маршрутизирует список, прикрепление и удаление вложений", async () => {
    const requests: Request[] = [];
    const fetchImpl: typeof fetch = async (input, init) => {
      requests.push(new Request(input, init));
      return Response.json({ ok: true });
    };
    const client = await createTestClient(fetchImpl);
    const sessionId = "123e4567-e89b-42d3-a456-426614174000";

    await client.callTool({
      name: "wiki_list_attachments",
      arguments: {
        page_id: 42,
        cursor: "next-page",
        order_by: "size",
        order_direction: "desc",
        page_size: 25
      }
    });
    await client.callTool({
      name: "wiki_attach_uploaded_files",
      arguments: {
        page_id: 42,
        upload_sessions: [sessionId]
      }
    });
    await client.callTool({
      name: "wiki_delete_attachment",
      arguments: {
        page_id: 42,
        file_id: 7
      }
    });

    expect(requests).toHaveLength(3);
    expect(requests[0]?.method).toBe("GET");
    expect(requests[0]?.url).toBe(
      "https://api.wiki.yandex.net/v1/pages/42/attachments?cursor=next-page&order_by=size&order_direction=desc&page_size=25"
    );
    expect(requests[1]?.method).toBe("POST");
    expect(await requests[1]!.json()).toEqual({ upload_sessions: [sessionId] });
    expect(requests[2]?.method).toBe("DELETE");
    expect(requests[2]?.url).toBe("https://api.wiki.yandex.net/v1/pages/42/attachments/7");
  });

  it("скачивает вложения по slug и ID без повреждения binary-байтов", async () => {
    const requests: Request[] = [];
    const bytes = new Uint8Array([0, 255, 195, 40, 128]);
    const fetchImpl: typeof fetch = async (input, init) => {
      requests.push(new Request(input, init));
      return new Response(bytes, {
        headers: {
          "content-type": "application/pdf"
        }
      });
    };
    const root = await createTempDirectory("wiki-files-root-");
    await mkdir(join(root, "downloads"));
    const client = await createTestClient(fetchImpl, root);

    const bySlug = await client.callTool({
      name: "wiki_download_attachment_by_slug",
      arguments: {
        slug: "homepage/docs",
        file_name: "manual.pdf",
        destination: { type: "base64" }
      }
    });
    const byId = await client.callTool({
      name: "wiki_download_attachment_by_id",
      arguments: {
        page_id: 42,
        file_id: 7,
        destination: { type: "path", path: "downloads/manual.pdf" }
      }
    });

    expect(requests[0]?.url).toBe(
      "https://api.wiki.yandex.net/v1/pages/attachments/download_by_url?url=homepage%2Fdocs%2F.files%2Fmanual.pdf&download=true"
    );
    expect(requests[0]?.headers.get("Accept")).toBe("application/octet-stream");
    expect(requests[1]?.url).toBe("https://api.wiki.yandex.net/v1/pages/42/attachments/7/download");
    expect(readToolJson(bySlug)).toEqual({
      type: "base64",
      data: "AP/DKIA=",
      size: 5,
      content_type: "application/pdf"
    });
    expect(readToolJson(byId)).toEqual({
      type: "path",
      path: "downloads/manual.pdf",
      size: 5,
      content_type: "application/pdf"
    });
    expect(new Uint8Array(await readFile(join(root, "downloads", "manual.pdf")))).toEqual(bytes);
  });

  it("маршрутизирует создание, чтение, завершение и прерывание upload sessions", async () => {
    const requests: Request[] = [];
    const fetchImpl: typeof fetch = async (input, init) => {
      requests.push(new Request(input, init));
      return Response.json({ status: "in_progress" });
    };
    const client = await createTestClient(fetchImpl);
    const sessionId = "123e4567-e89b-42d3-a456-426614174000";

    await client.callTool({
      name: "wiki_create_upload_session",
      arguments: { file_name: "archive.zip", file_size: 10_485_760 }
    });
    await client.callTool({ name: "wiki_abort_all_upload_sessions", arguments: {} });
    await client.callTool({ name: "wiki_get_upload_session", arguments: { session_id: sessionId } });
    await client.callTool({ name: "wiki_finish_upload_session", arguments: { session_id: sessionId } });
    await client.callTool({ name: "wiki_abort_upload_session", arguments: { session_id: sessionId } });

    expect(requests).toHaveLength(5);
    expect(requests[0]?.method).toBe("POST");
    expect(requests[0]?.url).toBe("https://api.wiki.yandex.net/v1/upload_sessions");
    expect(await requests[0]!.json()).toEqual({ file_name: "archive.zip", file_size: 10_485_760 });
    expect(requests[1]?.method).toBe("POST");
    expect(requests[1]?.url).toBe("https://api.wiki.yandex.net/v1/upload_sessions/abort_all");
    expect(requests[2]?.method).toBe("GET");
    expect(requests[2]?.url).toBe(`https://api.wiki.yandex.net/v1/upload_sessions/${sessionId}`);
    expect(requests[3]?.method).toBe("POST");
    expect(requests[3]?.url).toBe(`https://api.wiki.yandex.net/v1/upload_sessions/${sessionId}/finish`);
    expect(requests[4]?.method).toBe("POST");
    expect(requests[4]?.url).toBe(`https://api.wiki.yandex.net/v1/upload_sessions/${sessionId}/abort`);
  });

  it("загружает части из base64 и разрешенного локального файла как octet-stream", async () => {
    const requests: Request[] = [];
    const fetchImpl: typeof fetch = async (input, init) => {
      requests.push(new Request(input, init));
      return Response.json({ status: "in_progress" });
    };
    const root = await createTempDirectory("wiki-files-root-");
    const lastPart = new Uint8Array([0, 255, 128]);
    const regularPart = Buffer.alloc(5 * 1024 * 1024, 0xa5);
    await writeFile(join(root, "regular-part.bin"), regularPart);
    const client = await createTestClient(fetchImpl, root);
    const sessionId = "123e4567-e89b-42d3-a456-426614174000";

    await client.callTool({
      name: "wiki_upload_file_part",
      arguments: {
        session_id: sessionId,
        part_number: 1,
        is_last_part: false,
        source: { type: "path", path: "regular-part.bin" }
      }
    });
    await client.callTool({
      name: "wiki_upload_file_part",
      arguments: {
        session_id: sessionId,
        part_number: 2,
        is_last_part: true,
        source: { type: "base64", data: Buffer.from(lastPart).toString("base64") }
      }
    });

    expect(requests).toHaveLength(2);
    expect(requests[0]?.method).toBe("PUT");
    expect(requests[0]?.url).toBe(
      `https://api.wiki.yandex.net/v1/upload_sessions/${sessionId}/upload_part?part_number=1`
    );
    expect(requests[0]?.headers.get("Content-Type")).toBe("application/octet-stream");
    const uploadedRegularPart = Buffer.from(await requests[0]!.arrayBuffer());
    expect(uploadedRegularPart.byteLength).toBe(5 * 1024 * 1024);
    expect(createHash("sha256").update(uploadedRegularPart).digest("hex")).toBe(
      "97c7107777f8faa2c897d476ed4f81ee74a7795e22487c91ca98473c14f1636d"
    );
    expect(requests[1]?.url).toBe(
      `https://api.wiki.yandex.net/v1/upload_sessions/${sessionId}/upload_part?part_number=2`
    );
    expect(new Uint8Array(await requests[1]!.arrayBuffer())).toEqual(lastPart);
  }, 15_000);

  it("проверяет размер обычной части и границы part_number до отправки", async () => {
    let requestCount = 0;
    const fetchImpl: typeof fetch = async () => {
      requestCount += 1;
      return Response.json({ ok: true });
    };
    const client = await createTestClient(fetchImpl);
    const sessionId = "123e4567-e89b-42d3-a456-426614174000";

    const shortPart = await client.callTool({
      name: "wiki_upload_file_part",
      arguments: {
        session_id: sessionId,
        part_number: 1,
        is_last_part: false,
        source: { type: "base64", data: "AQID" }
      }
    });
    const invalidPartNumber = await client.callTool({
      name: "wiki_upload_file_part",
      arguments: {
        session_id: sessionId,
        part_number: 10_001,
        is_last_part: true,
        source: { type: "base64", data: "AQID" }
      }
    });

    expect(shortPart.isError).toBe(true);
    expect(readToolJson(shortPart)).toMatchObject({ error: expect.stringContaining("не меньше 5 МиБ") });
    expect(invalidPartNumber.isError).toBe(true);
    expect(requestCount).toBe(0);
  });

  it("не раскрывает абсолютный путь файловой песочницы в MCP-ошибке", async () => {
    const root = await createTempDirectory("wiki-files-sensitive-");
    const client = await createTestClient(undefined, root);

    const result = await client.callTool({
      name: "wiki_upload_file_part",
      arguments: {
        session_id: "123e4567-e89b-42d3-a456-426614174000",
        part_number: 1,
        is_last_part: true,
        source: { type: "path", path: "missing.bin" }
      }
    });
    const payload = JSON.stringify(readToolJson(result));

    expect(result.isError).toBe(true);
    expect(payload).toContain("missing.bin");
    expect(payload).not.toContain(root);
  });

  it("не раскрывает корень при ошибке сохранения скачанного файла", async () => {
    const root = await createTempDirectory("wiki-files-sensitive-");
    const fetchImpl: typeof fetch = async () =>
      new Response(new Uint8Array([1, 2, 3]), {
        headers: { "content-type": "application/octet-stream" }
      });
    const client = await createTestClient(fetchImpl, root);

    const result = await client.callTool({
      name: "wiki_download_attachment_by_id",
      arguments: {
        page_id: 42,
        file_id: 7,
        destination: { type: "path", path: "missing/result.bin" }
      }
    });
    const payload = JSON.stringify(readToolJson(result));

    expect(result.isError).toBe(true);
    expect(payload).toContain("missing/result.bin");
    expect(payload).not.toContain(root);
  });
});
