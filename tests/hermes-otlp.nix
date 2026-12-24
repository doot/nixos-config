{inputs}: let
  pkgs = inputs.nixpkgs-unstable.legacyPackages.x86_64-linux;
  cfg = inputs.self.nixosConfigurations.nix-slopfucker.config.containers.hermes.config.services.hermes-agent;
  common = import "${inputs.hermes-agent}/nix/moduleCommon.nix" {inherit (pkgs) lib;};
  inherit (cfg.settings.monitoring) gateway_health_export;
in
  assert gateway_health_export.enabled && gateway_health_export.diagnostic_events_enabled && gateway_health_export.warning_error_events_enabled;
  assert cfg.settings.monitoring.export.otlp.enabled;
    pkgs.runCommand "hermes-otlp" {
      OTLP_ENDPOINT = cfg.settings.monitoring.export.otlp.endpoint;
    } ''
      export HOME="$TMPDIR" HERMES_HOME="$TMPDIR/.hermes"
      ${(common.effectivePackage cfg).hermesVenv}/bin/python3 -I -B ${./hermes-otlp.py}
      touch "$out"
    ''
