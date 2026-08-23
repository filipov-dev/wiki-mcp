import { formatYandexWikiError } from "../yandexWikiClient.js";

export function jsonResult(payload: unknown) {
  return {
    content: [
      {
        type: "text" as const,
        text: JSON.stringify(payload, null, 2)
      }
    ]
  };
}

export async function runWikiCall(action: () => Promise<unknown>) {
  try {
    return jsonResult(await action());
  } catch (error) {
    return {
      isError: true,
      content: [
        {
          type: "text" as const,
          text: formatYandexWikiError(error)
        }
      ]
    };
  }
}
