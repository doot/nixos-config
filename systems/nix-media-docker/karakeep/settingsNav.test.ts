import { createInstance } from "i18next";
import { afterEach, expect, it, vi } from "vitest";

import { zClientConfigSchema } from "@karakeep/shared/types/config";

afterEach(() => vi.unstubAllEnvs());

it.each([
  // name, auto-tagging, strict tagging, web provider, AI settings link
  ["worker-only tagging", "true", "true", undefined, true],
  ["unconfigured defaults", undefined, undefined, undefined, false],
  ["auto-tagging without opt-in", "true", "false", undefined, false],
  ["strict tagging but jobs disabled", "false", "true", undefined, false],
  ["stock provider", undefined, undefined, "http://ollama.invalid", true],
  [
    "provider with tagging disabled",
    "false",
    "false",
    "http://ollama.invalid",
    true,
  ],
] as const)("%s", async (_name, autoTagging, strict, provider, showLink) => {
  vi.stubEnv("OPENAI_API_KEY", undefined);
  vi.stubEnv("OLLAMA_BASE_URL", provider);
  vi.stubEnv("INFERENCE_ENABLE_AUTO_TAGGING", autoTagging);
  vi.stubEnv("INFERENCE_LINKS_EXISTING_TAGS_ONLY", strict);
  // Config is parsed at import time, as it is when the web process starts.
  vi.resetModules();
  const { default: server, clientConfig } =
    await import("@karakeep/shared/config");
  const { settingsNavGroups } = await import("./settingsNav");
  const t = await createInstance().init({ lng: "cimode", resources: {} });
  const paths = settingsNavGroups(t).flatMap(({ items }) =>
    items.map(({ path }) => path),
  );

  expect(paths).toContain("/settings/preferences");
  expect(paths.includes("/settings/ai"), "AI settings link").toBe(showLink);
  expect(server.inference.isConfigured).toBe(!!provider);
  expect(zClientConfigSchema.parse(clientConfig).inference.isConfigured).toBe(
    !!provider,
  );
});
