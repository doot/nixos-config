{host}: let
  inherit (host) pkgs config;
  collector = config.services.opentelemetry-collector;
  scrape = pkgs.lib.findSingle (job: job.job_name == "hermes") null null config.services.prometheus.scrapeConfigs;
in
  pkgs.runCommand "hermes-metrics" {
    nativeBuildInputs = [pkgs.python3 collector.package];
    COLLECTOR_CONFIG = config.system.build.opentelemetryCollectorConfig;
    SAMPLE_LIMIT = toString scrape.sample_limit;
    OTLP_RECEIVER = collector.settings.receivers.otlp.protocols.http.endpoint;
    PROM_EXPORTER = collector.settings.exporters.prometheus.endpoint;
  } ''
    python ${./hermes-metrics.py}
    touch "$out"
  ''
