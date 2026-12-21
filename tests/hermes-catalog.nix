{inputs}: let
  inherit (inputs.nixpkgs-unstable) lib;
  pkgs = inputs.nixpkgs-unstable.legacyPackages.x86_64-linux;
  cfg = inputs.self.nixosConfigurations.nix-slopfucker.config.containers.hermes.config.services.hermes-agent;
  common = import "${inputs.hermes-agent}/nix/moduleCommon.nix" {inherit lib;};
  settings = builtins.fromJSON (builtins.unsafeDiscardStringContext cfg.configFile.text);
  grafana = settings.mcp_servers.grafana;
  testConfig = lib.recursiveUpdate (removeAttrs settings ["dashboard" "terminal"]) {
    mcp_servers.grafana.env.GRAFANA_URL = "http://127.0.0.1:1";
  };
in
  assert lib.assertMsg (grafana.enabled && (grafana.trust or null) == "untrusted")
  "Grafana reads must require Hermes approval";
  assert lib.assertMsg (grafana.command == lib.getExe pkgs.mcp-grafana && lib.all (arg: lib.elem arg grafana.args) ["--transport=stdio" "--disable-write" "--usage-stats=disabled"])
  "Use read-only Grafana over stdio without usage reporting";
  assert lib.assertMsg (grafana.env
    == {
      inherit (cfg.environment) GRAFANA_URL;
      GRAFANA_SERVICE_ACCOUNT_TOKEN = "\${GRAFANA_TOKEN}";
    })
  "Use only the configured Grafana endpoint and the runtime credential";
  assert lib.assertMsg (!grafana.sampling.enabled && !grafana.tools.resources && !grafana.tools.prompts)
  "Disable Grafana MCP sampling, resources and prompts";
  assert lib.assertMsg (settings.mcp_servers.nixos.enabled && lib.elem "kanban" settings.toolsets)
  "Keep the NixOS MCP and enable native Kanban tools";
  assert lib.assertMsg (lib.elem "security-guidance" settings.plugins.enabled && !(cfg.environment ? SECURITY_GUIDANCE_BLOCK) && !(cfg.environment ? SECURITY_GUIDANCE_DISABLE))
  "Use bundled Security Guidance in its default warning mode";
  assert lib.assertMsg (!(lib.elem "disk-cleanup" settings.plugins.enabled))
  "Automatic cleanup must remain opt-in";
    pkgs.runCommand "hermes-catalog-test" {
      nativeBuildInputs = [
        pkgs.mcp-grafana
        (pkgs.python3.withPackages (ps: [ps.mcp ps.packaging ps.psutil ps.python-dotenv ps.ruamel-yaml]))
      ];
      PYTHONPATH = inputs.hermes-agent.outPath;
      TEST_CONFIG = builtins.toJSON testConfig;
      # Evaluate the gateway package without building its full closure in CI.
      packageDrv = builtins.unsafeDiscardStringContext (common.effectivePackage cfg).drvPath;
    } ''
      export HOME="$TMPDIR" HERMES_HOME="$TMPDIR/.hermes"
      mkdir "$HERMES_HOME"
      printf '%s' "$TEST_CONFIG" > "$HERMES_HOME/config.yaml"
      python ${./hermes-catalog.py}
      printf '%s\n' "$packageDrv" > "$out"
    ''
