import { mkdtemp, mkdir, readFile, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { decodeBase64, FileSandbox, MAX_BINARY_BYTES } from "../src/fileSandbox.js";

const tempDirectories: string[] = [];

afterEach(async () => {
  await Promise.all(tempDirectories.splice(0).map((directory) => rm(directory, { recursive: true, force: true })));
});

async function createTempDirectory(prefix: string): Promise<string> {
  const directory = await mkdtemp(join(tmpdir(), prefix));
  tempDirectories.push(directory);
  return directory;
}

describe("fileSandbox", () => {
  it("декодирует строгий base64 и сохраняет все байты", () => {
    expect(decodeBase64("AP/DKIA=")).toEqual(new Uint8Array([0, 255, 195, 40, 128]));
    expect(() => decodeBase64("not base64!")).toThrow("Некорректные base64-данные");
  });

  it("отклоняет base64 больше 16 МиБ после декодирования", () => {
    const oversized = Buffer.alloc(MAX_BINARY_BYTES + 1).toString("base64");

    expect(() => decodeBase64(oversized)).toThrow("не должен превышать 16 МиБ");
  });

  it("читает только запрошенный диапазон файла внутри разрешенного каталога", async () => {
    const root = await createTempDirectory("wiki-files-root-");
    await writeFile(join(root, "part.bin"), new Uint8Array([10, 20, 30, 40, 50]));
    const sandbox = new FileSandbox(root);

    const result = await sandbox.read({
      type: "path",
      path: "part.bin",
      offset: 1,
      length: 3
    });

    expect(result).toEqual(new Uint8Array([20, 30, 40]));
  });

  it("не читает абсолютные пути, .. и symlink за пределы каталога", async () => {
    const root = await createTempDirectory("wiki-files-root-");
    const outside = await createTempDirectory("wiki-files-outside-");
    await writeFile(join(outside, "secret.bin"), new Uint8Array([1, 2, 3]));
    await mkdir(join(root, "nested"));
    await symlink(join(outside, "secret.bin"), join(root, "nested", "escape.bin"));
    const sandbox = new FileSandbox(root);

    await expect(sandbox.read({ type: "path", path: join(outside, "secret.bin") })).rejects.toThrow(
      "только относительным"
    );
    await expect(sandbox.read({ type: "path", path: "../secret.bin" })).rejects.toThrow(
      "выходит за разрешенный каталог"
    );
    await expect(sandbox.read({ type: "path", path: "nested/escape.bin" })).rejects.toThrow(
      "выходит за разрешенный каталог"
    );
  });

  it("атомарно сохраняет скачанные байты внутри разрешенного каталога", async () => {
    const root = await createTempDirectory("wiki-files-root-");
    await mkdir(join(root, "downloads"));
    const sandbox = new FileSandbox(root);
    const data = new Uint8Array([0, 255, 128, 1]);

    const result = await sandbox.write(
      { type: "path", path: "downloads/result.bin", overwrite: false },
      { data, contentType: "application/octet-stream" }
    );

    expect(result).toEqual({
      type: "path",
      path: "downloads/result.bin",
      size: 4,
      contentType: "application/octet-stream"
    });
    expect(new Uint8Array(await readFile(join(root, "downloads", "result.bin")))).toEqual(data);
  });

  it("возвращает небольшое скачивание как base64", async () => {
    const sandbox = new FileSandbox(undefined);

    const result = await sandbox.write(
      { type: "base64" },
      { data: new Uint8Array([0, 255, 195, 40, 128]), contentType: "application/pdf" }
    );

    expect(result).toEqual({
      type: "base64",
      data: "AP/DKIA=",
      size: 5,
      contentType: "application/pdf"
    });
  });

  it("не перезаписывает файл без overwrite и заменяет его при overwrite=true", async () => {
    const root = await createTempDirectory("wiki-files-root-");
    const target = join(root, "result.bin");
    await writeFile(target, new Uint8Array([1, 2, 3]));
    const sandbox = new FileSandbox(root);

    await expect(
      sandbox.write(
        { type: "path", path: "result.bin", overwrite: false },
        { data: new Uint8Array([4, 5, 6]), contentType: null }
      )
    ).rejects.toThrow("уже существует");
    expect(new Uint8Array(await readFile(target))).toEqual(new Uint8Array([1, 2, 3]));

    await sandbox.write(
      { type: "path", path: "result.bin", overwrite: true },
      { data: new Uint8Array([4, 5, 6]), contentType: null }
    );

    expect(new Uint8Array(await readFile(target))).toEqual(new Uint8Array([4, 5, 6]));
  });
});
