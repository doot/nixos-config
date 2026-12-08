import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:http";
import type { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { json } from "node:stream/consumers";
import { pathToFileURL } from "node:url";
import { afterEach, expect, it, vi } from "vitest";

afterEach(() => vi.unstubAllEnvs());

const modelConfig = {
  textModel: "fixture-model",
  imageModel: "fixture-model",
  contextLength: 128,
  maxOutputTokens: 16,
  outputSchema: "plain" as const,
};

const socketUrl = (path: string) =>
  pathToFileURL(path).href.replace(/^file:/, "unix:");

it("selects Ollama from OLLAMA_BASE_URL and decodes streamed POST /api/generate over its Unix socket", async () => {
  const dir = await mkdtemp(join(tmpdir(), "kk-"));
  const socketPath = join(dir, "generate fixture.sock");
  const requests: unknown[] = [];
  let redirectNext = false;
  const peers = new Set<Socket>();
  const server = createServer(async (req, res) => {
    if (req.method !== "POST" || req.url !== "/api/generate") {
      res.writeHead(404).end();
      return;
    }
    peers.add(req.socket);
    requests.push(await json(req));
    if (redirectNext) {
      redirectNext = false;
      res.writeHead(307, { Location: "/api/generate" }).end();
      return;
    }
    res.writeHead(200, { "Content-Type": "application/x-ndjson" });
    res.write('{"response":"fixture ","done":false}\n');
    res.end(
      '{"response":"ok","done":true,"prompt_eval_count":2,"eval_count":3}\n',
    );
  });

  try {
    await once(server.listen(socketPath), "listening");
    expect(server.address()).toBe(socketPath);
    vi.stubEnv("OPENAI_API_KEY", undefined);
    // Not a usable HTTP proxy; a Unix client must not consult this setting.
    vi.stubEnv("OPENAI_PROXY_URL", socketUrl(join(dir, "unused.sock")));
    vi.stubEnv("INFERENCE_TEXT_MODEL", modelConfig.textModel);
    vi.stubEnv("OLLAMA_BASE_URL", socketUrl(socketPath));
    vi.resetModules(); // config.ts reads the environment at import time.
    const { InferenceClientFactory, OllamaInferenceClient } =
      await import("@karakeep/shared/inference");
    for (let job = 0; job < 3; job++) {
      const client = InferenceClientFactory.build();
      expect(client).toBeInstanceOf(OllamaInferenceClient);
      await expect(
        client!.inferFromText("fixture prompt", {}),
      ).resolves.toEqual({
        response: "fixture ok",
        totalTokens: 5,
      });
    }
    // A pool can use multiple connections, but not a fresh one per job.
    expect(peers.size).toBeLessThan(3);
    // Same synthetic HTTP origin and timeout, different Unix socket.
    const missing = join(dir, "missing.sock");
    const other = new OllamaInferenceClient({
      ...modelConfig,
      baseUrl: socketUrl(missing),
    });
    await expect(
      other.inferFromText("fixture prompt", {}),
    ).rejects.toMatchObject({
      cause: { code: "ENOENT", address: missing },
    });
    expect(requests).toEqual(
      Array(3).fill(
        expect.objectContaining({
          model: "fixture-model",
          prompt: "fixture prompt",
          stream: true,
        }),
      ),
    );
    redirectNext = true;
    const nextJob = InferenceClientFactory.build()!;
    await expect(nextJob.inferFromText("fixture prompt", {})).rejects.toThrow();
    expect(requests).toHaveLength(4);
  } finally {
    await server[Symbol.asyncDispose]();
    await rm(dir, { recursive: true, force: true });
  }
});

it.each([
  "unix:relative.sock",
  "unix:/run/model.sock",
  "unix:///",
  "unix:////run/model.sock",
  "unix://localhost/run/model.sock",
  "unix://user@localhost/run/model.sock",
  "unix://localhost:9000/run/model.sock",
  "unix:///run/model.sock?mode=test",
  "unix:///run/model.sock?",
  "unix:///run/model.sock#section",
  "unix:///run/model.sock#",
  "unix:///run/model.sock%00suffix",
  "unix:///run%2Fmodel.sock",
  "unix:///run/%ZZ",
  `unix:///${"é".repeat(54)}`,
])(
  "rejects malformed or ambiguous Unix endpoint %s before dispatch",
  async (baseUrl) => {
    const { OllamaInferenceClient } =
      await import("@karakeep/shared/inference");
    expect(
      () => new OllamaInferenceClient({ ...modelConfig, baseUrl }),
    ).toThrow();
  },
);

it.each(["http", "https"])(
  "keeps the existing %s SDK origin and base path",
  async (scheme) => {
    const { OllamaInferenceClient } =
      await import("@karakeep/shared/inference");
    const baseUrl = `${scheme}://fixture.invalid:8080/prefix`;
    const client = new OllamaInferenceClient({ ...modelConfig, baseUrl });
    expect(client.ollama).toMatchObject({ config: { host: baseUrl } });
  },
);
