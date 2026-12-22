{
  pkgs,
  hostname,
  config,
  lib,
  ...
}: let
  cfg = config.roles.alloy;
  net = import ../../common/network.nix;
  nginx = config.services.nginx;
  logReaders = "alloy-nginx-logs";
  logPaths = ["/var/log/{**/*.log,messages,syslog}"] ++ cfg.extraLogPaths;
  exclusions = "/var/log/{audit/**,journal/**,private/**,**/auth.log,**/secure.log}";
  fileTarget = path: ''{ __path__ = ${builtins.toJSON path}, __path_exclude__ = "${exclusions}" }'';
  httpMethods = "GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS|TRACE|CONNECT";
  httpField = name: ''(?i:(?:\b|_)(?:${name})["']?\s*[:=]\s*["']?)'';
  methodField = httpField "(?:http|request)?(?:method|verb)";
  httpRecord = lib.concatStringsSep "|" [
    ''\] "[^"]*" [0-9]{3} ''
    ''\b(${httpMethods})\s+(?:/|\*|https?://|\S+:\d)''
    ''\b\S+\s+/\S*\s+HTTP/[0-9]''
    ''${methodField}(?i:${httpMethods})\b''
    (httpField "request(?:[._-]?(?:uri|url|path|target))?|referrer|referer|authorization|cookie")
  ];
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
      description = "Absolute globs for additional text logs readable by Alloy and safe to send to Loki.";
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

    # Default ACLs cover rotation without granting Alloy membership in the nginx group.
    users.groups.${logReaders} = lib.mkIf nginx.enable {};
    systemd.services.alloy.serviceConfig.SupplementaryGroups = lib.optional nginx.enable logReaders;
    systemd.tmpfiles.rules = lib.optionals nginx.enable [
      "d /var/log/nginx ${config.systemd.services.nginx.serviceConfig.LogsDirectoryMode} ${nginx.user} ${nginx.group} -"
      "a+ /var/log/nginx - - - - g:${logReaders}:rx,d:g:${logReaders}:rx,d:o::---"
      "a+ /var/log/nginx/*.log - - - - g:${logReaders}:r--"
    ];

    environment.etc."alloy/config.alloy".text = ''
      local.file_match "local_files" {
        path_targets = [${lib.concatMapStringsSep ", " fileTarget (lib.unique logPaths)}]
        sync_period = "5s"
      }
      loki.source.file "log_scrape" {
        targets    = local.file_match.local_files.targets
        forward_to = [loki.process.filter_logs.receiver]
        tail_from_end = true
      }
      loki.process "filter_logs" {
        stage.static_labels {
          values = { host = "${hostname}", job = "file" }
        }
        // Syslog and application logs can contain copies of HTTP requests.
        stage.match {
          selector = `{filename=~"(?i).*/(nginx/.*|[^/]*access[.]log)"}`
          stage.static_labels { values = { summarize_http = "true" } }
        }
        stage.match {
          selector = `{job="file"} |~ ${builtins.toJSON httpRecord}`
          stage.static_labels { values = { summarize_http = "true" } }
        }
        stage.match {
          selector = `{summarize_http="true"}`
          stage.regex {
            expression = `(?:^|${methodField})(?P<method>${httpMethods})\b`
          }
          stage.regex {
            expression = `${httpField "status(?:[._-]?code)?"}(?P<status>[0-9]{3})\b`
          }
          stage.regex {
            expression = `\] "(?:(?P<method>${httpMethods}) )?[^"]*" (?P<status>[0-9]{3}) (?P<bytes>[0-9]+)( |$)`
          }
          stage.regex {
            expression = `(?i)\] "POST (?:/emby)?(?P<route>/Library/(?:Refresh|Media/Updated|(?:Movies|Series)/(?:Added|Updated)))/?[? ]`
          }
          stage.regex {
            expression = `(?i)" "(?P<client>Radarr|Sonarr|Lidarr|Seerr|Jellyfin)(?:/[^"]*)?"$`
          }
          stage.replace {
            expression = `(?s)^(.+)$`
            replace = `method={{ or .method "-" }} status={{ or .status "-" }} bytes={{ or .bytes "-" }} route={{ or .route "other" }} client={{ or .client "other" }}`
          }
        }
        stage.label_drop { values = ["summarize_http"] }
        stage.replace {
          expression = `(?i)(https?://[^\s"<>]+|[^\s"<>?=]*\?[^\s"<>]+)`
          replace = "[url]"
        }
        stage.drop { source = ""
          expression  = ".*Connection closed by authenticating user root"
          drop_counter_reason = "noisy"
        }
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
        forward_to    = [loki.write.grafana_loki.receiver]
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

          forward_to = [loki.write.grafana_loki.receiver]
          relabel_rules = loki.relabel.syslog.rules
        }
      ''}
    '';
  };
}
