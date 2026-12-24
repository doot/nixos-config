{
  config,
  pkgs,
  lib,
  fqdn,
  ...
}: let
  network = import ../network.nix;
  collector = config.services.opentelemetry-collector.settings;
  loki_port = 3100;

  # OTLP/HTTP standard port; nginx needs the explicit endpoint.
  otlp_http_port = 4318;
  # OpenTelemetry SDK convention; the collector requires an endpoint.
  otel_prometheus_exporter_port = 9464;

  nsf_fqdn = network.hosts.nix-shitfucker.fqdn;
  sh_fqdn = network.hosts.synology.fqdn;
  pve_fqdn = network.hosts.proxmox.fqdn;
in {
  # This is necessary since the NixOS Prometheus services does not have an easy way to set the data directory
  fileSystems."/var/lib/prometheus2/data" = {
    depends = [
      "/docker-nfs/monitoring/prometheus_data"
      "/var/lib/prometheus2/data"
    ];
    device = "/docker-nfs/monitoring/prometheus_data";
    fsType = "none";
    options = ["bind"];
  };

  # # This isn't necessary at all, but I'm fucking lazy
  # fileSystems."/var/lib/grafana/data" = {
  #   depends = [
  #     "/docker-nfs/monitoring/graphana"
  #     "/var/lib/grafana/data"
  #   ];
  #   device = "/docker-nfs/monitoring/graphana";
  #   fsType = "none";
  #   options = [ "bind" ];
  # };

  systemd = {
    services = {
      # Override the user of the Grafana systemd unit to docker-media, as this the way the mounted NFS directory is set up.
      # systemd.services.grafana.serviceConfig.User = lib.mkForce "docker-media"; # this doesn't actually work well...
      prometheus.serviceConfig.User = lib.mkForce "docker-media";

      opentelemetry-collector.serviceConfig = {
        SupplementaryGroups = lib.mkForce [];
        MemoryMax = "192M";
      };

      # Explicitly add an EnvironmentFile to the pihole-exporter systemd unit as the module does not provide a way to do this natively
      prometheus-pihole-exporter.serviceConfig.EnvironmentFile = lib.mkForce "/home/doot/secret_test/pihole-exporter/primary.env";
    };
  };

  services = {
    grafana = {
      package = pkgs.unstable-small.grafana;
      enable = true;
      # TODO Temorarily disable declarative plugins to try out a few plugins which are not available in nixpkgs
      # declarativePlugins = with pkgs.grafanaPlugins; [
      #   grafana-piechart-panel
      #   grafana-clock-panel
      #   grafana-worldmap-panel
      #   # natel-discrete-panel
      # ];
      settings = {
        # Real value comes from nixos-config-priv; this only satisfies the
        # module's assertion when priv is the public stub.
        security.secret_key = lib.mkDefault "set-by-nixos-config-priv";
        # TODO: for now database exists in default of /var/lib/grafana/data/grafana.db and is not backed up, except for snapshots. Get a proper set up working. Fucking permissions.
        # database.path = "/docker-nfs/monitoring/grafana/grafana.db";
        analytics.reporting_enabled = false;
        server = {
          # Listening Address
          http_addr = "127.0.0.1";
          # and Port
          http_port = 3000;
          # Grafana needs to know on which domain and URL it's running
          domain = "grafana.${fqdn}";
          root_url = "https://grafana.${fqdn}/";
          serve_from_sub_path = true;
        };
        feature_toggles = {
          # Toggles for enabling experimental GitSync
          provisioning = true;
          kubernetesClientDashboardsFolders = true;
          kubernetesDashboards = true;
          grafanaAPIServerEnsureKubectlAccess = true;

          # Toggles experimental dynamic dashboards
          dashboardNewLayouts = true;
        };

        # TODO: Needed for 12.4 migration
        "unified_storage.folders.folder.grafana.app" = {
          enableMigration = true;
        };
        "unified_storage.dashboards.dashboard.grafana.app" = {
          enableMigration = true;
        };
      };
      # provision.datasources.settings.deleteDatasources = [{name="Prometheus2"; orgId = 1;}];
      provision.datasources.settings.datasources = [
        {
          name = "Prometheus";
          uid = "zfMLV6SGz";
          type = "prometheus";
          access = "proxy";
          url = "https://prom.${fqdn}";
        }
        {
          name = "Loki";
          type = "loki";
          access = "proxy";
          url = "http://127.0.0.1:${toString loki_port}";
        }
      ];
    };

    # Keep Prometheus pull-only. Alloy's Prometheus exporter requires a write endpoint.
    opentelemetry-collector = {
      enable = true;
      settings = {
        receivers.otlp.protocols.http.endpoint = "127.0.0.1:${toString otlp_http_port}";
        exporters.prometheus = {
          endpoint = "127.0.0.1:${toString otel_prometheus_exporter_port}";
          # Drop stale gauges even when the collector itself remains reachable.
          metric_expiration = "3m";
        };
        # The exporter caches each label set. Keep current values per connector and timestamp state observations.
        processors.transform.metric_statements = [
          {
            context = "metric";
            statements = [
              ''copy_metric(name="hermes.platform.state.last_seen_seconds") where metric.name == "hermes.platform.degraded"''
              ''set(metric.name, Concat([metric.name, "last_seen_seconds"], ".")) where IsMatch(metric.name, "^hermes[.]gateway[.](state|memory_pressure|previous_exit)$")''
            ];
          }
          {
            context = "datapoint";
            statements = [
              ''keep_keys(datapoint.attributes, ["service.instance.id"]) where IsMatch(metric.name, "^hermes[.]gateway[.]") and not IsMatch(metric.name, "[.]last_seen_seconds$")''
              ''keep_keys(datapoint.attributes, ["service.instance.id", "hermes.platform"]) where IsMatch(metric.name, "^hermes[.]platform[.](up|degraded)$")''
              ''set(datapoint.value_double, Double(datapoint.time_unix_nano) / 1000000000.0) where IsMatch(metric.name, "^hermes[.].*[.]last_seen_seconds$")''
            ];
          }
        ];
        service = {
          telemetry.metrics.level = "none";
          pipelines.metrics = {
            receivers = ["otlp"];
            processors = ["transform"];
            exporters = ["prometheus"];
          };
        };
      };
    };

    prometheus = {
      enable = true;
      port = 9001;
      retentionTime = "1y";

      package = pkgs.unstable-small.prometheus;

      exporters = {
        pve = {
          enable = true;
          port = 9221;
          configFile = "/docker-nfs/monitoring/pve-exporter/pve.yml";
        };

        smokeping = {
          enable = true;
          pingInterval = "15s";
          hosts = [
            network.ips.nix-media-docker
            network.ips.shitholder
            network.ips.gateway
            "pihole.nmd.jhauschildt.com"
            "google.com"
            "1.1.1.1"
          ];
        };

        unpoller = {
          enable = true;
          loki = {
            # url = "http://127.0.0.1:${toString loki_port}/loki/api/v1/push";
            url = "http://127.0.0.1:${toString loki_port}";
          };
          controllers = [
            {
              user = "unifipoller";
              pass = "/etc/nixos/shared_secret_test/unpoller/pass";
              url = "https://${network.ips.gateway}:443";
              verify_ssl = false;
              save_dpi = true; # May be resource intensive, disable if it causes problems
              # enable loki and then try out the following:
              save_events = true;
              save_anomalies = true;
            }
          ];
        };

        nginx = {
          enable = true;
        };

        pihole = {
          enable = true;
          protocol = "https";
          piholePort = 443;
          piholeHostname = "pihole.nmd.jhauschildt.com";
          # TODO: password is provided via overriden systemd EnvironmentFile (secret_test/pihole-exporter/primary.env) above until module has a better option
        };
      };

      scrapeConfigs = [
        {
          # The node exporter is enabled by default in common/default.nix for all NixOS hosts
          job_name = "node";
          static_configs = [
            {
              targets = [
                "${fqdn}:${toString config.services.prometheus.exporters.node.port}"
                "${nsf_fqdn}:${toString config.services.prometheus.exporters.node.port}"
                # "192.168.1.80:9100"
                "${pve_fqdn}:9100"
              ];
            }
          ];
        }
        {
          # The systemd exporter is enabled by default in common/default.nix for all NixOS hosts
          job_name = "systemd";
          static_configs = [
            {
              targets = [
                "${fqdn}:${toString config.services.prometheus.exporters.systemd.port}"
                "${nsf_fqdn}:${toString config.services.prometheus.exporters.systemd.port}"
              ];
            }
          ];
        }
        {
          job_name = "cadvisor";
          scrape_interval = "30s";
          static_configs = [
            {
              targets = ["${fqdn}:8080"];
            }
          ];
        }
        {
          job_name = "docker";
          static_configs = [
            {
              targets = ["${fqdn}:${toString (lib.last (lib.splitString ":" config.virtualisation.docker.daemon.settings.metrics-addr))}"];
            }
          ];
        }
        {
          job_name = "unifipoller";
          static_configs = [
            {
              targets = ["${fqdn}:${toString config.services.prometheus.exporters.unpoller.port}"];
            }
          ];
        }
        {
          job_name = "pve";
          static_configs = [
            {
              targets = [pve_fqdn];
            }
          ];
          metrics_path = "/pve";
          params.module = ["default"];
          relabel_configs = [
            {
              source_labels = ["__address__"];
              target_label = "__param_target";
            }
            {
              source_labels = ["__param_target"];
              target_label = "instance";
            }
            {
              target_label = "__address__";
              replacement = "${fqdn}:${toString config.services.prometheus.exporters.pve.port}"; # PVE exporter.
            }
          ];
        }
        {
          job_name = "nut-exporter";
          honor_timestamps = true;
          scrape_interval = "30s";
          scrape_timeout = "10s";
          metrics_path = "/metrics";
          scheme = "http";
          # follow_redirects = true;
          # enable_http2 = true;
          static_configs = [
            {
              # NUT server address
              targets = ["${sh_fqdn}:3493"];
            }
          ];
          relabel_configs = [
            {
              source_labels = ["__address__"];
              target_label = "__param_target";
            }
            {
              source_labels = ["__param_target"];
              target_label = "instance";
            }
            {
              target_label = "__address__";
              replacement = "${fqdn}:9995";
            }
          ];
        }
        {
          job_name = "nginx";
          static_configs = [
            {
              targets = [
                "${fqdn}:${toString config.services.prometheus.exporters.nginx.port}"
              ];
            }
          ];
        }
        {
          job_name = "smokeping";
          static_configs = [
            {
              targets = ["${fqdn}:${toString config.services.prometheus.exporters.smokeping.port}"];
            }
          ];
        }
        {
          job_name = "hermes";
          static_configs = [{targets = [collector.exporters.prometheus.endpoint];}];
          sample_limit = 256;
          metric_relabel_configs = [
            {
              source_labels = ["__name__"];
              action = "keep";
              regex = "hermes_(gateway|platform|cron)_.*";
            }
            {
              action = "labelkeep";
              regex = "__name__|job|instance|exported_instance|service_version|hermes_(supervision_mode|gateway_state|platform|platform_state|error_code|previous_exit|memory_pressure)";
            }
          ];
        }
        # TODO: re-enable once fix to command line args is released and in nixpkgs (see pihole exporter above)
        # {
        #   job_name = "pihole";
        #   static_configs = [
        #     {
        #       targets = [
        #         "${fqdn}:${toString config.services.prometheus.exporters.pihole.port}"
        #       ];
        #     }
        #   ];
        # }
      ];
    };

    loki = {
      enable = true;
      package = pkgs.unstable-small.grafana-loki;
      configuration = {
        auth_enabled = false;
        analytics.reporting_enabled = false;
        server = {http_listen_port = loki_port;};
        common = {
          ring = {
            instance_addr = "0.0.0.0";
            kvstore = {store = "inmemory";};
          };
          replication_factor = 1;
          path_prefix = "/var/lib/loki";
        };
        schema_config = {
          configs = [
            {
              from = "2020-05-15";
              store = "tsdb";
              object_store = "filesystem";
              schema = "v13";
              index = {
                prefix = "index_";
                period = "24h";
              };
            }
          ];
        };
        storage_config = {
          filesystem = {
            directory = "/var/lib/loki/chunks";
          };
        };
        limits_config = {volume_enabled = true;};
      };
      extraFlags = [
        "--pattern-ingester.enabled=true"
        "--server.http-listen-port=${toString loki_port}"
        "--log.level=warn"
      ];
    };

    uptime-kuma = {
      enable = true;
      settings = {
        PORT = "8023";
      };
    };
  };

  roles.nginx-proxy = {
    enable = true;
    proxies = [
      {
        name = "grafana";
        port = config.services.grafana.settings.server.http_port;
        default = true;
      }
      {
        name = "prom";
        inherit (config.services.prometheus) port;
      }
      {
        name = "otlp";
        onlySSL = true;
        proxyRoot = false;
        allowAddresses = [network.hosts.nix-slopfucker.ip];
        extraLocations."= /v1/metrics" = {
          proxyPass = "http://${collector.receivers.otlp.protocols.http.endpoint}/v1/metrics";
          extraConfig = ''
            limit_except POST { deny all; }
            client_max_body_size 256k;
          '';
        };
      }
      {
        name = "uptime-kuma";
        port = config.services.uptime-kuma.settings.PORT;
      }
    ];
  };

  networking.firewall.allowedTCPPorts = [
    loki_port # loki push
  ];
}
