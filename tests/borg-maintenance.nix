{host}: let
  inherit (host) config pkgs;
  inherit (config.roles.borg) jobName;
  check = config.systemd.services."borgbackup-check-${jobName}";
  verify = config.systemd.services."borgbackup-verify-${jobName}";
in
  pkgs.runCommand "borg-maintenance" {} ''
    export HOME="$PWD/home" BORG_REPO="$PWD/repo" PATH=${verify.environment.PATH}:"$PATH"
    mkdir -p "$HOME" var/lib/grafana/data
    sqlite3 var/lib/grafana/data/grafana.db 'CREATE TABLE org(id INTEGER PRIMARY KEY); INSERT INTO org VALUES (1);'
    borg init --encryption=none
    borg create ::unrelated var
    if ${check.serviceConfig.ExecStart}; then
      echo 'Consistency check accepted a repository with no completed job archive' >&2
      exit 1
    fi
    borg create "::${jobName}-$(date +%Y-%m-%dT%H:%M:%S)" var
    ${check.serviceConfig.ExecStart}
    ${verify.serviceConfig.ExecStart}

    printf '!' | dd of="$BORG_REPO/data/0/0" conv=notrunc status=none
    damaged=$(sha256sum "$BORG_REPO/data/0/0")
    if ${check.serviceConfig.ExecStart} > segment.log 2>&1; then
      echo 'Consistency check accepted a damaged repository segment' >&2
      exit 1
    fi
    grep -F 'Invalid segment magic' segment.log
    test "$damaged" = "$(sha256sum "$BORG_REPO/data/0/0")"
    ${pkgs.bash}/bin/bash ${./borg-restore.sh} ${../modules/borg/check-archive.sh}
    touch "$out"
  ''
