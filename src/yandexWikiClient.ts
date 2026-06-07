export type AuthType = "oauth" | "iam";
export type OrgType = "org360" | "cloud";

export type QueryValue = string | number | boolean | null | undefined;

export interface YandexWikiClientOptions {
  baseUrl: string;
  token: string;
  authType: AuthType;
  orgId: string;
  orgType: OrgType;
  fetchImpl?: typeof fetch;
}

export interface WikiRequestOptions {
  query?: Record<string, QueryValue>;
  body?: unknown;
}

export class YandexWikiError extends Error {
  public readonly status: number;
  public readonly statusText: string;
  public readonly responseBody: unknown;

  constructor(status: number, statusText: string, responseBody: unknown) {
    super(`Yandex Wiki API вернул ${status} ${statusText}`);
    this.name = "YandexWikiError";
    this.status = status;
    this.statusText = statusText;
    this.responseBody = responseBody;
  }
}

export class YandexWikiClient {
  private readonly baseUrl: URL;
  private readonly fetchImpl: typeof fetch;

  constructor(private readonly options: YandexWikiClientOptions) {
    this.baseUrl = new URL(options.baseUrl.endsWith("/") ? options.baseUrl : `${options.baseUrl}/`);
    this.fetchImpl = options.fetchImpl ?? fetch;
  }

  public async request<T = unknown>(
    method: string,
    path: string,
    requestOptions: WikiRequestOptions = {}
  ): Promise<T> {
    const url = this.buildUrl(path, requestOptions.query);
    const body = requestOptions.body === undefined ? undefined : JSON.stringify(requestOptions.body);
    const response = await this.fetchImpl(url, {
      method,
      headers: this.buildHeaders(body !== undefined),
      body
    });

    const responseBody = await readResponseBody(response);

    if (!response.ok) {
      throw new YandexWikiError(response.status, response.statusText, responseBody);
    }

    return responseBody as T;
  }

  public buildHeaders(hasJsonBody: boolean): Headers {
    const headers = new Headers({
      Accept: "application/json",
      Authorization: `${this.options.authType === "oauth" ? "OAuth" : "Bearer"} ${this.options.token}`
    });

    // В Yandex Wiki один и тот же API использует разные org headers для
    // Yandex 360 и Yandex Cloud Organization.
    headers.set(this.options.orgType === "org360" ? "X-Org-Id" : "X-Cloud-Org-Id", this.options.orgId);

    if (hasJsonBody) {
      headers.set("Content-Type", "application/json");
    }

    return headers;
  }

  private buildUrl(path: string, query: Record<string, QueryValue> | undefined): URL {
    const cleanPath = path.replace(/^\/+/, "");
    const url = new URL(cleanPath, this.baseUrl);

    for (const [key, value] of Object.entries(query ?? {})) {
      if (value !== undefined && value !== null && value !== "") {
        url.searchParams.set(key, String(value));
      }
    }

    return url;
  }
}

async function readResponseBody(response: Response): Promise<unknown> {
  if (response.status === 204) {
    return null;
  }

  const text = await response.text();
  if (text.length === 0) {
    return null;
  }

  const contentType = response.headers.get("content-type") ?? "";
  if (contentType.includes("application/json")) {
    return JSON.parse(text);
  }

  return text;
}

export function formatYandexWikiError(error: unknown): string {
  if (error instanceof YandexWikiError) {
    return JSON.stringify(
      {
        ok: false,
        status: error.status,
        statusText: error.statusText,
        error: error.responseBody
      },
      null,
      2
    );
  }

  return JSON.stringify(
    {
      ok: false,
      error: error instanceof Error ? error.message : String(error)
    },
    null,
    2
  );
}
