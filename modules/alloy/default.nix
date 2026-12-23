{
  pkgs,
  hostname,
  config,
  lib,
  ...
}: let
  cfg = config.roles.alloy;
  inherit (config.services) nginx;
  net = import ../../common/network.nix;
  logPaths = ["/var/log/{**/*.log,messages,syslog}"] ++ cfg.extraLogPaths;
  sensitiveLogs = "*{access,auth,secure}{,.*,-*,_*}";
  exclusions = "/**/{audit/**,journal/**,private/**,nginx/**,${sensitiveLogs}}";
  fileTarget = path: ''{ __path__ = ${builtins.toJSON path}, __path_exclude__ = "${exclusions}" }'';
in {
  options.roles.alloy = {
    enable =
      lib.mkEnableOption "alloy role"
      // {
        default = true;
      };
    withSyslogListener = lib.mkEnableOption "Whether to enable the alloy syslog listener (opens port) ";
    extraLogPaths = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "/.+");
      default = [];
      description = "Absolute globs for additional readable text logs. Gitleaks does not anonymize paths or addresses.";
    };
    alloyPort = lib.mkOption {
      type = lib.types.port;
      default = 3030;
      description = "Port for the Alloy HTTP server.";
    };
    syslogPort = lib.mkOption {
      type = lib.types.port;
      default = 1514;
      description = "Port for the syslog listener.";
    };
    lokiHost = lib.mkOption {
      type = lib.types.str;
      default = net.hosts.nix-media-docker.fqdn;
      description = "Hostname of the Loki instance.";
    };
    lokiPort = lib.mkOption {
      type = lib.types.port;
      default = 3100;
      description = "Port of the Loki instance.";
    };
  };
  config = lib.mkIf cfg.enable {
    services.alloy = {
      enable = true;
      package = pkgs.unstable-small.grafana-alloy;
      extraFlags = [
        "--server.http.listen-addr=0.0.0.0:${toString cfg.alloyPort}"
        "--disable-reporting"
      ];
    };

    networking.firewall.allowedTCPPorts =
      [
        cfg.alloyPort # Alloy web ui
      ]
      ++ lib.optionals cfg.withSyslogListener [
        cfg.syslogPort # syslog listen port
      ];

    systemd.services.nginx = lib.mkIf nginx.enable {
      serviceConfig = {
        LogRateLimitIntervalSec = "1s";
        LogRateLimitBurst = 10000;
      };
    };

    lib.alloy.nginxJournalLog = "access_log syslog:server=unix:/run/systemd/journal/dev-log,nohostname,tag=nginx_access journal_access;";
    services.nginx.commonHttpConfig = lib.mkIf nginx.enable ''
      log_format journal_access escape=json
        '{"event":"nginx_access","vhost":"$server_name","method":"$request_method",'
        '"path":"$uri","status":"$status","bytes":$body_bytes_sent,"seconds":$request_time}';
      # An explicit destination replaces nginx's implicit local access log.
      access_log /var/log/nginx/access.log combined;
      ${config.lib.alloy.nginxJournalLog}
    '';

    environment.etc."alloy/config.alloy".text = ''
      loki.source.file "log_scrape" {
        targets = [${lib.concatMapStringsSep ", " fileTarget (lib.unique logPaths)}]
        file_match {
          enabled = true
          sync_period = "5s"
        }
        forward_to = [loki.process.filter_logs.receiver]
        tail_from_end = true
      }
      loki.process "filter_logs" {
        stage.static_labels {
          values = { host = "${hostname}", job = "file" }
        }
        stage.drop { source = ""
          expression  = ".*Connection closed by authenticating user root"
          drop_counter_reason = "noisy"
        }
        forward_to = [loki.secretfilter.logs.receiver]
      }
      loki.secretfilter "logs" {
        rate = 1.0
        redact_percent = 100
        forward_to = [loki.write.grafana_loki.receiver]
      }
      loki.write "grafana_loki" {
        endpoint {
          url = "http://${cfg.lokiHost}:${toString cfg.lokiPort}/loki/api/v1/push"
        }
      }

      // journald
      discovery.relabel "journal" {
        targets = []

        rule {
          source_labels = ["__journal__systemd_unit"]
          target_label  = "unit"
        }
      }

      loki.source.journal "journal" {
        max_age       = "12h0m0s"
        relabel_rules = discovery.relabel.journal.rules
        forward_to    = [loki.secretfilter.logs.receiver]
        labels        = {
          host = "${hostname}",
          job  = "systemd-journal",
        }
      }

      ${lib.optionalString cfg.withSyslogListener ''
        // rsyslog
        loki.relabel "syslog" {
          forward_to = []
          rule {
            source_labels = ["__syslog_message_hostname"]
            target_label  = "host"
          }
        }

        loki.source.syslog "syslog" {
          listener {
            address = "${cfg.lokiHost}:${toString cfg.syslogPort}"
            label_structured_data = true
            labels = {
              job  = "syslog",
            }
          }

          forward_to = [loki.secretfilter.logs.receiver]
          relabel_rules = loki.relabel.syslog.rules
        }
      ''}
    '';
  };
}
