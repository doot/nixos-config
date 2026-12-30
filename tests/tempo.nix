{host}: let
  inherit (host) pkgs config;
  inherit (config.services) grafana tempo;
  collector = config.services.opentelemetry-collector.settings;
  datasource = pkgs.lib.findSingle (ds: ds.type == "tempo") null null grafana.provision.datasources.settings.datasources;
  server = tempo.settings.server;
  receiver = tempo.settings.distributor.receivers.otlp.protocols.grpc.endpoint;
in
  assert tempo.enable && !tempo.settings.usage_report.reporting_enabled;
  assert config.systemd.services.tempo.serviceConfig.WorkingDirectory == "/var/lib/tempo";
  assert server.http_listen_address == "127.0.0.1" && server.grpc_listen_address == "127.0.0.1";
  assert datasource.url == "http://${server.http_listen_address}:${toString server.http_listen_port}" && datasource.access == "proxy";
  assert pkgs.lib.hasPrefix "127.0.0.1:" receiver && collector.exporters."otlp_grpc/tempo".endpoint == receiver;
    pkgs.runCommand "tempo-config" {
      nativeBuildInputs = [
        (pkgs.python3.withPackages (ps: [ps.prometheus-client]))
        config.services.opentelemetry-collector.package
      ];
      COLLECTOR_CONFIG = builtins.toJSON collector;
    } ''
      ${config.systemd.services.tempo.serviceConfig.ExecStart} -config.verify=true
      python ${./otlp.py}
      touch "$out"
    ''
