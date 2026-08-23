import { randomUUID } from "node:crypto";
import { link, open, realpath, rename, stat, unlink } from "node:fs/promises";
import { basename, dirname, isAbsolute, resolve, sep, win32 } from "node:path";

export const MAX_BINARY_BYTES = 16 * 1024 * 1024;
const MAX_BASE64_LENGTH = Math.ceil(MAX_BINARY_BYTES / 3) * 4;

export type BinarySource =
  | {
      type: "base64";
      data: string;
    }
  | {
      type: "path";
      path: string;
      offset?: number;
      length?: number;
    };

export type BinaryDestination =
  | {
      type: "base64";
    }
  | {
      type: "path";
      path: string;
      overwrite?: boolean;
    };

export interface BinaryPayload {
  data: Uint8Array;
  contentType: string | null;
}

export type BinaryOutput =
  | {
      type: "base64";
      data: string;
      size: number;
      contentType: string;
    }
  | {
      type: "path";
      path: string;
      size: number;
      contentType: string;
    };

export class FileSandbox {
  public constructor(private readonly root: string | undefined) {}

  public async read(source: BinarySource): Promise<Uint8Array> {
    if (source.type === "base64") {
      return decodeBase64(source.data);
    }

    const root = await this.getRoot();
    validateRelativePath(source.path);
    let candidate: string;
    try {
      candidate = await realpath(resolve(root, source.path));
    } catch {
      throw new Error(`Не удалось прочитать файл '${source.path}'`);
    }
    assertInsideRoot(root, candidate);

    const fileStats = await stat(candidate).catch(() => {
      throw new Error(`Не удалось прочитать файл '${source.path}'`);
    });
    if (!fileStats.isFile()) {
      throw new Error(`Путь '${source.path}' не указывает на файл`);
    }

    const offset = source.offset ?? 0;
    const length = source.length ?? Math.max(0, fileStats.size - offset);
    if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(length) || length < 0) {
      throw new Error("Смещение и длина файла должны быть неотрицательными целыми числами");
    }
    if (length > MAX_BINARY_BYTES) {
      throw new Error("Размер бинарных данных не должен превышать 16 МиБ");
    }

    const handle = await open(candidate, "r").catch(() => {
      throw new Error(`Не удалось прочитать файл '${source.path}'`);
    });
    try {
      const buffer = Buffer.alloc(length);
      const { bytesRead } = await handle.read(buffer, 0, length, offset);
      return new Uint8Array(buffer.subarray(0, bytesRead));
    } finally {
      await handle.close();
    }
  }

  public async write(destination: BinaryDestination, payload: BinaryPayload): Promise<BinaryOutput> {
    if (destination.type === "base64") {
      if (payload.data.byteLength > MAX_BINARY_BYTES) {
        throw new Error("Base64-ответ не должен превышать 16 МиБ; используйте path-режим");
      }

      return {
        type: "base64",
        data: Buffer.from(payload.data).toString("base64"),
        size: payload.data.byteLength,
        contentType: payload.contentType ?? "application/octet-stream"
      };
    }

    const root = await this.getRoot();
    validateRelativePath(destination.path);
    const target = resolve(root, destination.path);
    const parent = await realpath(dirname(target)).catch(() => {
      throw new Error(`Не удалось сохранить файл '${destination.path}'`);
    });
    assertInsideRoot(root, parent);

    const temporaryPath = resolve(parent, `.${basename(target)}.${randomUUID()}.tmp`);
    const handle = await open(temporaryPath, "wx").catch(() => {
      throw new Error(`Не удалось сохранить файл '${destination.path}'`);
    });
    let writeFailed = false;
    try {
      await handle.writeFile(payload.data);
    } catch {
      writeFailed = true;
    } finally {
      await handle.close();
    }
    if (writeFailed) {
      await unlink(temporaryPath).catch(() => undefined);
      throw new Error(`Не удалось сохранить файл '${destination.path}'`);
    }

    try {
      if (destination.overwrite === true) {
        await rename(temporaryPath, target);
      } else {
        await link(temporaryPath, target);
        await unlink(temporaryPath);
      }
    } catch (error) {
      if (isNodeError(error) && error.code === "EEXIST") {
        throw new Error(`Файл '${destination.path}' уже существует`, { cause: error });
      }
      throw new Error(`Не удалось сохранить файл '${destination.path}'`, { cause: error });
    } finally {
      await unlink(temporaryPath).catch(() => undefined);
    }

    return {
      type: "path",
      path: destination.path,
      size: payload.data.byteLength,
      contentType: payload.contentType ?? "application/octet-stream"
    };
  }

  private async getRoot(): Promise<string> {
    if (this.root === undefined) {
      throw new Error("Path-режим отключен: задайте WIKI_FILES_ROOT");
    }

    return realpath(this.root).catch(() => {
      throw new Error("WIKI_FILES_ROOT недоступен");
    });
  }
}

export function decodeBase64(value: string): Uint8Array {
  if (value.length > MAX_BASE64_LENGTH) {
    throw new Error("Размер бинарных данных не должен превышать 16 МиБ");
  }

  if (value.length % 4 !== 0) {
    throw new Error("Некорректные base64-данные");
  }

  const data = Buffer.from(value, "base64");
  if (data.byteLength > MAX_BINARY_BYTES) {
    throw new Error("Размер бинарных данных не должен превышать 16 МиБ");
  }

  if (data.toString("base64") !== value) {
    throw new Error("Некорректные base64-данные");
  }

  return new Uint8Array(data);
}

function validateRelativePath(relativePath: string): void {
  if (relativePath.length === 0 || isAbsolute(relativePath) || win32.isAbsolute(relativePath)) {
    throw new Error("Путь к файлу должен быть только относительным");
  }

  if (relativePath.split(/[\\/]/).includes("..")) {
    throw new Error("Путь выходит за разрешенный каталог");
  }
}

function assertInsideRoot(root: string, candidate: string): void {
  if (candidate !== root && !candidate.startsWith(`${root}${sep}`)) {
    throw new Error("Путь выходит за разрешенный каталог");
  }
}

function isNodeError(error: unknown): error is NodeJS.ErrnoException {
  return error instanceof Error && "code" in error;
}
