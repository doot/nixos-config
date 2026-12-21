{
  fqdn,
  lib,
  pkgs,
  ...
}: let
  slop = (import ../../common/network.nix).hosts.nix-slopfucker;
  receiver = "127.0.0.1:4318";
  scrape = "127.0.0.1:9464";
in {
  systemd.services.opentelemetry-collector.serviceConfig = {
    SupplementaryGroups = lib.mkForce [];
    MemoryMax = "192M";
  };

  services = {
    nginx.virtualHosts."otlp.${fqdn}" = {
      onlySSL = true;
      useACMEHost = fqdn;
      locations = {
        "= /v1/metrics" = {
          proxyPass = "http://${receiver}/v1/metrics";
          extraConfig = ''
            allow ${slop.ip};
            deny all;
            limit_except POST { deny all; }
            client_max_body_size 256k;
          '';
        };
        "/".return = "404";
      };
    };

    # Keep Prometheus pull-only. Alloy's Prometheus exporter requires a write endpoint.
    opentelemetry-collector = {
      enable = true;
      package = pkgs.unstable-small.opentelemetry-collector-contrib;
      settings = {
        receivers.otlp.protocols.http.endpoint = receiver;
        exporters.prometheus = {
          endpoint = scrape;
          # Expire the last sample even when the collector itself remains reachable.
          metric_expiration = "3m";
        };
        service = {
          telemetry.metrics.level = "none";
          pipelines.metrics = {
            receivers = ["otlp"];
            exporters = ["prometheus"];
          };
        };
      };
    };
    prometheus.scrapeConfigs = [
      {
        job_name = "hermes";
        static_configs = [{targets = [scrape];}];
        sample_limit = 64;
        metric_relabel_configs = [
          {
            source_labels = ["__name__"];
            action = "keep";
            regex = "hermes_gateway_up|hermes_cron_.*";
          }
          {
            action = "labelkeep";
            regex = "__name__|job|instance|exported_instance|service_version|hermes_supervision_mode";
          }
        ];
      }
    ];
  };
}
