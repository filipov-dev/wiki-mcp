import { mkdtemp, readFile, rm } from "node:fs/promises";
import { request } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import express from "express";
import { afterEach, describe, expect, it } from "vitest";
import { FileIngressManager, registerFileIngressRoute } from "../src/fileIngress.js";

const tempDirectories: string[] = [];

afterEach(async () => {
  await Promise.all(tempDirectories.splice(0).map((directory) => rm(directory, { recursive: true, force: true })));
});

async function createTempDirectory(): Promise<string> {
  const directory = await mkdtemp(join(tmpdir(), "wiki-file-ingress-"));
  tempDirectories.push(directory);
  return directory;
}

describe("FileIngressManager", () => {
  it("потоково сохраняет точные байты по одноразовому URL", async () => {
    const root = await createTempDirectory();
    const manager = new FileIngressManager(root);
    const bytes = new Uint8Array([0, 255, 195, 40, 128]);
    const ticket = await manager.create("report.pdf", bytes.byteLength, "http://localhost:9904");
    const token = ticket.upload_url.split("/").at(-1);

    expect(token).toBeTruthy();
    expect(ticket.upload_url).toBe(`http://localhost:9904/file-ingress/${token}`);
    expect(ticket.upload_method).toBe("PUT");
    expect(ticket.upload_headers).toEqual({ "Content-Type": "application/octet-stream" });
    expect(ticket.path).toMatch(/^ingress\/[0-9a-f-]+\/report\.pdf$/);

    const result = await manager.accept(token!, Readable.from([bytes]));

    expect(result).toEqual({ path: ticket.path, size: bytes.byteLength });
    expect(new Uint8Array(await readFile(join(root, ticket.path)))).toEqual(bytes);
    await expect(manager.accept(token!, Readable.from([bytes]))).rejects.toThrow("недействителен");
  });

  it("отклоняет пути вместо имени файла и размер выше лимита", async () => {
    const root = await createTempDirectory();
    const manager = new FileIngressManager(root, 10 * 60 * 1000, 10);

    await expect(manager.create("../secret.txt", 5, "http://localhost:9904")).rejects.toThrow(
      "только имя файла"
    );
    await expect(manager.create("report.pdf", 11, "http://localhost:9904")).rejects.toThrow(
      "превышает допустимый лимит"
    );
  });

  it("не раскрывает абсолютный WIKI_FILES_ROOT в ошибке", async () => {
    const parent = await createTempDirectory();
    const missingRoot = join(parent, "missing-sensitive-root");
    const manager = new FileIngressManager(missingRoot);

    const error = await manager.create("report.pdf", 5, "http://localhost:9904").catch((cause: unknown) => cause);

    expect(error).toBeInstanceOf(Error);
    expect((error as Error).message).toBe("WIKI_FILES_ROOT недоступен");
    expect((error as Error).message).not.toContain(missingRoot);
  });

  it("удаляет временный файл, если фактический размер не совпал с заявленным", async () => {
    const root = await createTempDirectory();
    const manager = new FileIngressManager(root);
    const ticket = await manager.create("report.pdf", 5, "http://localhost:9904");
    const token = ticket.upload_url.split("/").at(-1)!;

    await expect(manager.accept(token, Readable.from([new Uint8Array([1, 2, 3])]))).rejects.toThrow(
      "не совпадает с заявленным"
    );
    await expect(readFile(join(root, ticket.path))).rejects.toMatchObject({ code: "ENOENT" });
  });

  it("не принимает файл после истечения одноразового URL", async () => {
    const root = await createTempDirectory();
    const manager = new FileIngressManager(root, 0);
    const ticket = await manager.create("report.pdf", 1, "http://localhost:9904");
    const token = ticket.upload_url.split("/").at(-1)!;

    await expect(manager.accept(token, Readable.from([new Uint8Array([1])]))).rejects.toThrow("истек");
    await expect(readFile(join(root, ticket.path))).rejects.toMatchObject({ code: "ENOENT" });
  });

  it("принимает application/octet-stream через HTTP PUT", async () => {
    const root = await createTempDirectory();
    const manager = new FileIngressManager(root);
    const app = express();
    registerFileIngressRoute(app, manager);
    const server = app.listen(0, "127.0.0.1");

    try {
      if (!server.listening) {
        await new Promise<void>((resolve, reject) => {
          server.once("listening", resolve);
          server.once("error", reject);
        });
      }
      const address = server.address();
      if (address === null || typeof address === "string") {
        throw new Error("Тестовый HTTP server не получил TCP-порт");
      }
      const baseUrl = `http://127.0.0.1:${address.port}`;
      const bytes = new Uint8Array([0, 255, 128, 1]);
      const ticket = await manager.create("report.pdf", bytes.byteLength, baseUrl);

      const response = await new Promise<{ status: number; body: unknown }>((resolve, reject) => {
        const upload = request(
          ticket.upload_url,
          {
            method: "PUT",
            headers: {
              "content-length": bytes.byteLength,
              "content-type": "application/octet-stream"
            }
          },
          (incoming) => {
            const chunks: Buffer[] = [];
            incoming.on("data", (chunk: Buffer) => chunks.push(chunk));
            incoming.on("end", () => {
              resolve({
                status: incoming.statusCode ?? 0,
                body: JSON.parse(Buffer.concat(chunks).toString("utf8")) as unknown
              });
            });
          }
        );
        upload.on("error", reject);
        upload.end(bytes);
      });

      expect(response.status).toBe(201);
      expect(response.body).toEqual({ path: ticket.path, size: bytes.byteLength });
      expect(new Uint8Array(await readFile(join(root, ticket.path)))).toEqual(bytes);
    } finally {
      const closed = new Promise<void>((resolve, reject) =>
        server.close((error) => {
          if (error === undefined) resolve();
          else reject(error);
        })
      );
      server.closeAllConnections();
      await closed;
    }
  });

  it("отклоняет HTTP upload с другим Content-Type", async () => {
    const root = await createTempDirectory();
    const manager = new FileIngressManager(root);
    const app = express();
    registerFileIngressRoute(app, manager);
    const server = app.listen(0, "127.0.0.1");

    try {
      if (!server.listening) {
        await new Promise<void>((resolve, reject) => {
          server.once("listening", resolve);
          server.once("error", reject);
        });
      }
      const address = server.address();
      if (address === null || typeof address === "string") {
        throw new Error("Тестовый HTTP server не получил TCP-порт");
      }
      const ticket = await manager.create("report.pdf", 3, `http://127.0.0.1:${address.port}`);

      const response = await fetch(ticket.upload_url, {
        method: "PUT",
        headers: { "content-type": "text/plain" },
        body: "abc"
      });

      expect(response.status).toBe(415);
      expect(await response.json()).toEqual({ error: "Content-Type должен быть application/octet-stream" });
    } finally {
      const closed = new Promise<void>((resolve, reject) =>
        server.close((error) => {
          if (error === undefined) resolve();
          else reject(error);
        })
      );
      server.closeAllConnections();
      await closed;
    }
  });
});
