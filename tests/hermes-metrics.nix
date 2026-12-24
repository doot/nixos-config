{host}: let
  inherit (host) pkgs config;
  collector = config.services.opentelemetry-collector;
in
  pkgs.runCommand "hermes-metrics" {
    nativeBuildInputs = [pkgs.python3 collector.package];
    COLLECTOR_CONFIG = config.system.build.opentelemetryCollectorConfig;
    OTLP_RECEIVER = collector.settings.receivers.otlp.protocols.http.endpoint;
    PROM_EXPORTER = collector.settings.exporters.prometheus.endpoint;
  } ''
    python ${./hermes-metrics.py}
    touch "$out"
  ''
