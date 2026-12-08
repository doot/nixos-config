{
  config,
  lib,
  pkgs,
  ...
}: let
  tunnel = config.services.karakeep.inferenceTunnel;
  model = import ../../common/karakeep-model.nix;
  upstream = pkgs.unstable-small.karakeep;
  cloudProviders = ["OPENAI_API_KEY" "OPENAI_BASE_URL" "EMBEDDING_OPENAI_API_KEY" "EMBEDDING_OPENAI_BASE_URL"];
  allProviders = cloudProviders ++ ["OLLAMA_BASE_URL"];
  policy = pkgs.writeText "karakeep-inference-policy.env" ''
    INFERENCE_ENABLE_AUTO_TAGGING=${lib.boolToString tunnel.enable}
    INFERENCE_LINKS_EXISTING_TAGS_ONLY=${lib.boolToString tunnel.enable}
    INFERENCE_ENABLE_AUTO_SUMMARIZATION=false
    EMBEDDING_ENABLE_AUTO_INDEXING=false
    OCR_USE_LLM=false
    CHAT_ENABLED=false
    EVENT_LOGS_ENABLED=false
    OTEL_TRACING_ENABLED=false
    OTEL_EVENT_LOGS_EXPORT_ENABLED=false
  '';
  tagging = pkgs.writeText "karakeep-worker-tagging.env" ''
    OLLAMA_BASE_URL=${tunnel.baseURL}
    INFERENCE_TEXT_MODEL=${model.name}
    INFERENCE_CONTEXT_LENGTH=${toString model.contextLength}
    INFERENCE_MAX_OUTPUT_TOKENS=96
    INFERENCE_NUM_WORKERS=1
    INFERENCE_JOB_TIMEOUT_SEC=180
    INFERENCE_FETCH_TIMEOUT_SEC=150
    INFERENCE_OUTPUT_SCHEMA=structured
  '';
in {
  services.karakeep.package =
    if tunnel.enable
    then
      upstream.overrideAttrs (old: {
        patches = (old.patches or []) ++ [./karakeep/existing-tags.patch ./karakeep/ollama-unix.patch ./karakeep/settings-nav.patch];
        preBuild =
          (old.preBuild or "")
          + ''
            (cd apps/web && DATA_DIR="$TMPDIR" node ../../node_modules/vitest/vitest.mjs run --maxWorkers=1 components/settings/settingsNav.test.ts)
          '';
        postPatch =
          old.postPatch
          + ''
            cp ${./karakeep/tagging.strict.test.ts} apps/workers/workers/inference/tagging.strict.test.ts
            cp ${./karakeep/ollama-unix.test.ts} apps/workers/workers/inference/ollama-unix.test.ts
            cp ${./karakeep/settingsNav.test.ts} apps/web/components/settings/settingsNav.test.ts
            substituteInPlace apps/workers/package.json \
              --replace-fail '"build": "tsdown"' '"build": "DATA_DIR=$TMPDIR vitest run --maxWorkers=1 workers/inference/tagging.strict.test.ts workers/inference/ollama-unix.test.ts && tsdown"'
          '';
      })
    else upstream;

  systemd.services = {
    karakeep-workers.serviceConfig = {
      # Apply the provider policy after Karakeep's mutable settings.env.
      EnvironmentFile = lib.mkAfter ([policy] ++ lib.optional tunnel.enable tagging);
      UnsetEnvironment =
        if tunnel.enable
        then cloudProviders ++ ["INFERENCE_SUPPORTS_STRUCTURED_OUTPUT"]
        else allProviders;
    };
    karakeep-web.serviceConfig = {
      EnvironmentFile = lib.mkAfter [policy];
      UnsetEnvironment = allProviders;
    };
  };
}
