import { describe, expect, it } from "vitest";
import { YandexWikiClient, YandexWikiError } from "../src/yandexWikiClient.js";

describe("YandexWikiClient", () => {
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
