import { createMcpExpressApp } from "@modelcontextprotocol/sdk/server/express.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import cors from "cors";
import express from "express";
import { readConfig } from "./config.js";
import { FileSandbox } from "./fileSandbox.js";
import { FileIngressManager, registerFileIngressRoute } from "./fileIngress.js";
import { createWikiMcpServer } from "./tools.js";
import { YandexWikiClient } from "./yandexWikiClient.js";

const config = readConfig();

const wikiClient = new YandexWikiClient({
  baseUrl: config.yandexWikiBaseUrl,
  token: config.yandexWikiToken,
  authType: config.yandexWikiAuthType,
  orgId: config.yandexWikiOrgId,
  orgType: config.yandexWikiOrgType
});
const fileSandbox = new FileSandbox(config.wikiFilesRoot);
const fileIngressManager =
  config.wikiFilesRoot === undefined ? undefined : new FileIngressManager(config.wikiFilesRoot);

// createMcpExpressApp включает защиту от DNS rebinding для localhost.
// В Docker мы биндимся на 0.0.0.0, поэтому CORS/Host нужно ограничивать
// уже на уровне окружения и сетевого доступа к compose service.
const app = createMcpExpressApp({ host: config.host });
app.use(cors());
app.use(express.json({ limit: "24mb" }));

if (fileIngressManager !== undefined) {
  registerFileIngressRoute(app, fileIngressManager);
}

app.get("/health", (_req, res) => {
  res.json({
    ok: true,
    transport: "streamable-http",
    mcpPath: config.mcpPath
  });
});

app.post(config.mcpPath, async (req, res) => {
  const requestHost = req.get("host") ?? `localhost:${config.port}`;
  const server = createWikiMcpServer(
    wikiClient,
    fileSandbox,
    fileIngressManager === undefined
      ? undefined
      : {
          service: fileIngressManager,
          baseUrl: `${req.protocol}://${requestHost}`
        }
  );
  const transport = new StreamableHTTPServerTransport({
    sessionIdGenerator: undefined
  });

  try {
    await server.connect(transport);
    await transport.handleRequest(req, res, req.body);
  } catch (error) {
    console.error("Ошибка обработки MCP запроса", error);
    if (!res.headersSent) {
      res.status(500).json({
        jsonrpc: "2.0",
        error: {
          code: -32603,
          message: "Internal server error"
        },
        id: null
      });
    }
  } finally {
    // Stateless transport создается на каждый HTTP запрос, поэтому закрываем
    // его сразу после ответа и не держим память между клиентами.
    await transport.close();
    await server.close();
  }
});

app.get(config.mcpPath, (_req, res) => {
  res.status(405).json({
    jsonrpc: "2.0",
    error: {
      code: -32000,
      message: "Method not allowed"
    },
    id: null
  });
});

app.delete(config.mcpPath, (_req, res) => {
  res.status(405).json({
    jsonrpc: "2.0",
    error: {
      code: -32000,
      message: "Method not allowed"
    },
    id: null
  });
});

const httpServer = app.listen(config.port, config.host, () => {
  console.log(`Yandex Wiki MCP server listening on http://${config.host}:${config.port}${config.mcpPath}`);
});

for (const signal of ["SIGINT", "SIGTERM"] as const) {
  process.on(signal, () => {
    httpServer.close(() => {
      process.exit(0);
    });
  });
}
