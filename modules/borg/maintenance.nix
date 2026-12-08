{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.roles.borg;
  inherit (cfg) maintenance;
  job = config.services.borgbackup.jobs.${cfg.jobName};
  backup = "borgbackup-job-${cfg.jobName}";
  check = "borgbackup-check-${cfg.jobName}";
  verify = "borgbackup-verify-${cfg.jobName}";
  home = config.users.users.${job.user}.home;
  borg = pkgs.writeShellScriptBin "borg" ''
    exec ${lib.getExe config.services.borgbackup.package} ${job.extraArgs} "$@"
  '';
  checkArchive = "${pkgs.bash}/bin/bash ${./check-archive.sh} ${lib.escapeShellArg job.archiveBaseName}";
  runs = {
    ${check} = {
      description = "Check the ${cfg.jobName} Borg repository and archives";
      calendar = maintenance.checkAt;
      script = ''
        borg check --info
        ${checkArchive}
      '';
    };
    ${verify} = {
      description = "Verify ${cfg.jobName} archive data and restore its application database";
      calendar = maintenance.verifyAt;
      script = ''
        borg check --info --verify-data
        ${checkArchive} ${lib.escapeShellArgs [(lib.removePrefix "/" maintenance.sqlite.path) maintenance.sqlite.table]}
      '';
    };
  };
in {
  options.roles.borg.maintenance = {
    checkAt = lib.mkOption {
      type = lib.types.str;
      description = "Systemd calendar for the repository and archive consistency check.";
    };
    verifyAt = lib.mkOption {
      type = lib.types.str;
      description = "Systemd calendar for full data verification and the SQLite restore drill.";
    };
    sqlite = {
      path = lib.mkOption {
        type = lib.types.strMatching "/.+";
        description = "Absolute path of the archived application database to restore.";
      };
      table = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z_][A-Za-z0-9_]*";
        description = "Application table that must contain a row in the restored database.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    systemd = {
      services =
        lib.mapAttrs (name: run: {
          inherit (run) description script;
          wants = ["network-online.target"];
          after = ["network-online.target" "${backup}.service"] ++ lib.optional (name == verify) "${check}.service";
          environment = removeAttrs config.systemd.services.${backup}.environment ["PATH"];
          path = [borg pkgs.openssh pkgs.jq pkgs.sqlite];
          serviceConfig = {
            Type = "oneshot";
            User = job.user;
            Group = job.group;
            TimeoutStartSec = "16h";
            UMask = "0077";
            PrivateTmp = true;
            ProtectSystem = "strict";
            ProtectHome = "read-only";
            ReadWritePaths = ["${home}/.config/borg" "${home}/.cache/borg"];
            NoNewPrivileges = true;
            CapabilityBoundingSet = "";
            CPUSchedulingPolicy = "idle";
            IOSchedulingClass = "idle";
          };
        })
        runs;
      timers =
        lib.mapAttrs (_: run: {
          wantedBy = ["timers.target"];
          timerConfig = {
            OnCalendar = run.calendar;
            Persistent = true;
          };
        })
        runs;
    };
  };
}
