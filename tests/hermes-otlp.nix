{
  host,
  hermes-agent,
}: let
  inherit (host) pkgs lib;
  cfg = host.config.containers.hermes.config.services.hermes-agent;
  common = import "${hermes-agent}/nix/moduleCommon.nix" {inherit lib;};
  inherit (cfg.settings.monitoring) gateway_health_export export;
in
  assert gateway_health_export.enabled && gateway_health_export.diagnostic_events_enabled && gateway_health_export.warning_error_events_enabled;
  assert export.otlp.enabled;
    pkgs.runCommand "hermes-otlp" {
      OTLP_ENDPOINT = export.otlp.endpoint;
    } ''
      export HOME="$TMPDIR" HERMES_HOME="$TMPDIR/.hermes"
      ${(common.effectivePackage cfg).hermesVenv}/bin/python3 -I -B ${./hermes-otlp.py}
      touch "$out"
    ''
