import { randomUUID } from "node:crypto";
import { mkdir, open, realpath, rename, unlink } from "node:fs/promises";
import { basename, dirname, join, win32 } from "node:path";
import type { Express } from "express";

export const DEFAULT_FILE_INGRESS_MAX_BYTES = 256 * 1024 * 1024;
export const DEFAULT_FILE_INGRESS_TTL_MS = 10 * 60 * 1000;

interface PendingIngress {
  path: string;
  expectedSize: number;
  expiresAt: number;
}

export interface FileIngressTicket {
  upload_url: string;
  upload_method: "PUT";
  upload_headers: { "Content-Type": "application/octet-stream" };
  path: string;
  expires_at: string;
}

export interface FileIngressResult {
  path: string;
  size: number;
}

export class FileIngressManager {
  private readonly pending = new Map<string, PendingIngress>();

  public constructor(
    private readonly root: string,
    private readonly ttlMs = DEFAULT_FILE_INGRESS_TTL_MS,
    private readonly maxBytes = DEFAULT_FILE_INGRESS_MAX_BYTES
  ) {}

  public async create(fileName: string, fileSize: number, baseUrl: string): Promise<FileIngressTicket> {
    await this.getRoot();
    this.removeExpiredTickets();
    if (
      fileName.length === 0 ||
      fileName === "." ||
      fileName === ".." ||
      basename(fileName) !== fileName ||
      win32.basename(fileName) !== fileName
    ) {
      throw new Error("Передавайте только имя файла без пути");
    }
    if (!Number.isSafeInteger(fileSize) || fileSize <= 0 || fileSize > this.maxBytes) {
      throw new Error(`Размер файла превышает допустимый лимит ${this.maxBytes} байт`);
    }
    const token = randomUUID();
    const relativePath = `ingress/${token}/${fileName}`;
    const expiresAt = Date.now() + this.ttlMs;
    this.pending.set(token, {
      path: relativePath,
      expectedSize: fileSize,
      expiresAt
    });

    return {
      upload_url: `${baseUrl.replace(/\/$/, "")}/file-ingress/${token}`,
      upload_method: "PUT",
      upload_headers: { "Content-Type": "application/octet-stream" },
      path: relativePath,
      expires_at: new Date(expiresAt).toISOString()
    };
  }

  public async accept(token: string, source: AsyncIterable<Uint8Array>): Promise<FileIngressResult> {
    const ingress = this.pending.get(token);
    if (ingress === undefined || ingress.expiresAt <= Date.now()) {
      this.pending.delete(token);
      throw new Error("Одноразовый URL недействителен или истек");
    }
    this.pending.delete(token);

    const root = await this.getRoot();
    const target = join(root, ingress.path);
    await mkdir(dirname(target), { recursive: true });
    const temporaryPath = `${target}.uploading`;
    const handle = await open(temporaryPath, "wx");
    let size = 0;

    try {
      for await (const chunk of source) {
        size += chunk.byteLength;
        if (size > ingress.expectedSize) {
          throw new Error("Размер загруженного файла превышает заявленный");
        }
        await handle.writeFile(chunk);
      }
      if (size !== ingress.expectedSize) {
        throw new Error("Размер загруженного файла не совпадает с заявленным");
      }
      await handle.close();
      await rename(temporaryPath, target);
    } catch (error) {
      await handle.close().catch(() => undefined);
      await unlink(temporaryPath).catch(() => undefined);
      throw error;
    }

    return { path: ingress.path, size };
  }

  private async getRoot(): Promise<string> {
    return realpath(this.root).catch(() => {
      throw new Error("WIKI_FILES_ROOT недоступен");
    });
  }

  private removeExpiredTickets(): void {
    const now = Date.now();
    for (const [token, ingress] of this.pending) {
      if (ingress.expiresAt <= now) {
        this.pending.delete(token);
      }
    }
  }
}

export function registerFileIngressRoute(app: Express, manager: FileIngressManager): void {
  app.put("/file-ingress/:token", async (req, res) => {
    const contentType = req.get("content-type")?.split(";", 1)[0]?.trim().toLowerCase();
    if (contentType !== "application/octet-stream") {
      res.status(415).json({ error: "Content-Type должен быть application/octet-stream" });
      return;
    }

    try {
      const result = await manager.accept(req.params.token, req);
      res.status(201).json(result);
    } catch (error) {
      const message = error instanceof Error ? error.message : "";
      if (message.includes("недействителен") || message.includes("истек")) {
        res.status(410).json({ error: message });
      } else if (message.includes("размер") || message.includes("Размер")) {
        res.status(400).json({ error: message });
      } else if (message === "WIKI_FILES_ROOT недоступен") {
        res.status(503).json({ error: message });
      } else {
        res.status(500).json({ error: "Не удалось сохранить файл" });
      }
    }
  });
}
