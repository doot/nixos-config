{host}: let
  inherit (host) config pkgs;
  inherit (config.services.grafana.provision.alerting.rules) settings;
in
  pkgs.runCommand "borg-alerts" {
    nativeBuildInputs = [pkgs.python3 config.services.prometheus.package.cli];
  } ''
    python3 ${./borg-alerts.py} < ${pkgs.writeText "borg-alerts.json" (builtins.toJSON settings)}
    touch "$out"
  ''
