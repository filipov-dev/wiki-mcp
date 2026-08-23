import { describe, expect, it } from "vitest";
import { readConfig } from "../src/config.js";

describe("readConfig", () => {
  it("читает опциональный корень файловой песочницы", () => {
    const config = readConfig({
      YANDEX_WIKI_TOKEN: "token",
      YANDEX_WIKI_ORG_ID: "org",
      WIKI_FILES_ROOT: "/data/wiki-files"
    });

    expect(config.wikiFilesRoot).toBe("/data/wiki-files");
  });
});
