{
  lib,
  hosts,
  port,
  prometheusUid,
}: let
  targets = [hosts.nix-media-docker hosts.nix-shitfucker];
  onTargets = f: lib.concatMapStringsSep "\nor\n" f targets;
  target = host: ''job="systemd",instance="${host.fqdn}:${toString port}"'';
  ages = {
    job = "36h";
    check = "8d";
    verify = "36d"; # First weekends can be five weeks apart.
  };
  overdue = host:
    lib.concatStringsSep "\nor\n" (lib.mapAttrsToList (kind: age: let
        trigger = ''systemd_timer_last_trigger_seconds{${target host},name="borgbackup-${kind}-borg-${host.shortname}.timer"}'';
      in ''
        absent(${trigger})
        or (time() - (${trigger} > 0) > bool ${age})
        or present_over_time(${trigger}[1h] offset ${age})
        or (${trigger} * 0)
      '')
      ages);
  rule = uid: title: summary: expr: {
    inherit uid title;
    condition = "B";
    for = "5m";
    noDataState = "NoData";
    execErrState = "Error";
    annotations = {inherit summary;};
    data = [
      {
        refId = "A";
        datasourceUid = prometheusUid;
        relativeTimeRange = {
          from = 600;
          to = 0;
        };
        model = {
          inherit expr;
          datasource = {
            type = "prometheus";
            uid = prometheusUid;
          };
          refId = "A";
          instant = true;
          range = false;
        };
      }
      {
        refId = "B";
        datasourceUid = "__expr__";
        relativeTimeRange = {
          from = 0;
          to = 0;
        };
        model = {
          datasource = {
            type = "__expr__";
            uid = "__expr__";
          };
          refId = "B";
          type = "threshold";
          expression = "A";
          conditions = [
            {
              type = "query";
              evaluator = {
                type = "gt";
                params = [0];
              };
              operator.type = "and";
              query.params = ["B"];
              reducer = {
                type = "last";
                params = [];
              };
            }
          ];
        };
      }
    ];
  };
in {
  groups = [
    {
      orgId = 1;
      folder = "General Dashboards";
      name = "Borg";
      interval = "1m";
      rules = [
        (rule "borg-unit-failed" "Borg service failed" "{{ $labels.name }} on {{ $labels.instance }} failed. Inspect journalctl -u {{ $labels.name }} on that host." ''
          max by (instance, name) (
            ${onTargets (host: ''max_over_time(systemd_unit_state{${target host},name=~"borgbackup-(job|check|verify)-borg-${host.shortname}[.]service",state="failed"}[15m])'')}
          )
        '')
        # An absent timer is missing telemetry. A present, never-triggered timer
        # gets one full interval from its first observation, even across reboots.
        (rule "borg-timer-overdue" "Borg timer overdue or missing" "{{ $labels.name }} on {{ $labels.instance }} has not triggered on schedule or is no longer monitored." ''
          max by (instance, name) (
            ${onTargets overdue}
          )
        '')
      ];
    }
  ];
}
