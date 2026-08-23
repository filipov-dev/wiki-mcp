import { describe, expect, it } from "vitest";
import { YandexWikiClient, YandexWikiError } from "../src/yandexWikiClient.js";

describe("YandexWikiClient", () => {
  it("передает binary request без изменения байтов", async () => {
    const expectedBytes = new Uint8Array([0, 255, 1, 128]);
    let capturedRequest: Request | undefined;
    const fetchImpl: typeof fetch = async (input, init) => {
      capturedRequest = new Request(input, init);
      return new Response(JSON.stringify({ status: "in_progress" }), {
        headers: {
          "content-type": "application/json"
        }
      });
    };
    const client = new YandexWikiClient({
      baseUrl: "https://api.wiki.yandex.net/v1",
      token: "token",
      authType: "oauth",
      orgId: "123",
      orgType: "org360",
      fetchImpl
    });

    const result = await client.request("PUT", "/upload_sessions/session/upload_part", {
      body: {
        type: "binary",
        value: expectedBytes,
        contentType: "application/octet-stream"
      },
      responseType: "json"
    });

    expect(result).toEqual({ status: "in_progress" });
    expect(capturedRequest?.headers.get("Content-Type")).toBe("application/octet-stream");
    expect(capturedRequest?.headers.get("Accept")).toBe("application/json");
    expect(new Uint8Array(await capturedRequest!.arrayBuffer())).toEqual(expectedBytes);
  });

  it("читает binary response через arrayBuffer без повреждения байтов", async () => {
    const expectedBytes = new Uint8Array([0, 255, 195, 40, 128]);
    const fetchImpl: typeof fetch = async () =>
      new Response(expectedBytes, {
        headers: {
          "content-type": "application/pdf"
        }
      });
    const client = new YandexWikiClient({
      baseUrl: "https://api.wiki.yandex.net/v1",
      token: "token",
      authType: "oauth",
      orgId: "123",
      orgType: "org360",
      fetchImpl
    });

    const result = await client.request("GET", "/pages/1/attachments/2/download", {
      responseType: "binary"
    });

    expect(result).toEqual({
      data: expectedBytes,
      contentType: "application/pdf"
    });
  });

  it("разбирает JSON-ошибку binary endpoint без чтения успешного ответа как text", async () => {
    const fetchImpl: typeof fetch = async () =>
      new Response(JSON.stringify({ error_code: "FILE_NOT_FOUND" }), {
        status: 404,
        statusText: "Not Found",
        headers: {
          "content-type": "application/json"
        }
      });
    const client = new YandexWikiClient({
      baseUrl: "https://api.wiki.yandex.net/v1",
      token: "token",
      authType: "oauth",
      orgId: "123",
      orgType: "org360",
      fetchImpl
    });

    await expect(
      client.request("GET", "/pages/1/attachments/2/download", { responseType: "binary" })
    ).rejects.toMatchObject<Partial<YandexWikiError>>({
      status: 404,
      responseBody: { error_code: "FILE_NOT_FOUND" }
    });
  });

  it("формирует OAuth и X-Org-Id заголовки", () => {
    const client = new YandexWikiClient({
      baseUrl: "https://api.wiki.yandex.net/v1",
      token: "token",
      authType: "oauth",
      orgId: "123",
      orgType: "org360"
    });

    const headers = client.buildHeaders(true);

    expect(headers.get("Authorization")).toBe("OAuth token");
    expect(headers.get("X-Org-Id")).toBe("123");
    expect(headers.get("Content-Type")).toBe("application/json");
  });

  it("формирует IAM и X-Cloud-Org-Id заголовки", () => {
    const client = new YandexWikiClient({
      baseUrl: "https://api.wiki.yandex.net/v1",
      token: "iam-token",
      authType: "iam",
      orgId: "cloud-org",
      orgType: "cloud"
    });

    const headers = client.buildHeaders(false);

    expect(headers.get("Authorization")).toBe("Bearer iam-token");
    expect(headers.get("X-Cloud-Org-Id")).toBe("cloud-org");
    expect(headers.has("Content-Type")).toBe(false);
  });

  it("пробрасывает тело ошибки Yandex Wiki", async () => {
    const fetchImpl: typeof fetch = async () =>
      new Response(JSON.stringify({ error_code: "VALIDATION_ERROR" }), {
        status: 400,
        statusText: "Bad Request",
        headers: {
          "content-type": "application/json"
        }
      });

    const client = new YandexWikiClient({
      baseUrl: "https://api.wiki.yandex.net/v1",
      token: "token",
      authType: "oauth",
      orgId: "123",
      orgType: "org360",
      fetchImpl
    });

    await expect(client.request("GET", "/pages")).rejects.toMatchObject<Partial<YandexWikiError>>({
      status: 400,
      responseBody: { error_code: "VALIDATION_ERROR" }
    });
  });
});
