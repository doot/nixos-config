{host}: let
  inherit (host) pkgs;
  inherit (pkgs) lib;
  testHost = host.extendModules {
    modules = [{roles.alloy.extraLogPaths = lib.mkForce ["/srv/fixture/*.{log,out}"];}];
  };
  inherit (testHost) config;
  parts = lib.splitString ''loki.write "grafana_loki"'' config.environment.etc."alloy/config.alloy".text;
  files = assert builtins.length parts == 2; builtins.head parts;
  fixture = pkgs.writeText "fixture.alloy" ''
    ${lib.replaceStrings ["loki.write.grafana_loki.receiver"] ["loki.echo.test.receiver"] files}
    loki.echo "test" {}
  '';
  nginx = pkgs.writeText "nginx.conf" ''
    pid nginx.pid;
    error_log stderr;
    events {}
    http {
      ${config.services.nginx.commonHttpConfig}
      server {
        listen unix:@root@/http.sock;
        server_name fixture.invalid;
        return 204;
      }
    }
  '';
in
  pkgs.runCommand "alloy-file-logs" {
    nativeBuildInputs = [config.services.alloy.package config.services.nginx.package pkgs.curl pkgs.jq];
  } ''
    mkdir -p logs/{nginx,app/sub,audit,journal,private} extra
    for excluded in logs/{audit,journal,private,nginx}/app.log logs/app/sub/{auth,secure,access}.log extra/secure.log; do
      echo PRIVATE_MARKER > "$excluded"
    done
    echo NESTED_EVENT > logs/app/sub/service.log
    echo EXTRA_EVENT > extra/worker.out
    echo MESSAGES_EVENT > logs/messages
    echo SYSLOG_EVENT > logs/syslog
    # Alloy's synthetic generic-api-key fixture.
    printf 'fixture token:%s !\n' Aa1Bb2Cc3Dd4Ee5Ff6Gg7Hh8Ii9Jj0Kk > logs/root.log

    # Use the real HTTP log format without writing to the host journal.
    substitute ${nginx} nginx.conf \
      --replace-fail '@root@' "$PWD" \
      --replace-fail /var/log/nginx/access.log "$PWD/logs/nginx/access.log" \
      --replace-fail syslog:server=unix:/run/systemd/journal/dev-log,nohostname,tag=nginx_access "$PWD/access.json"
    nginx -p "$PWD/" -e stderr -c nginx.conf
    trap 'nginx -p "$PWD/" -e stderr -c nginx.conf -s quit' EXIT
    curl -fsS --unix-socket http.sock -A PRIVATE_MARKER -X POST 'http://localhost/Library/Media/Updated?key=PRIVATE_MARKER'
    curl -fsS --unix-socket http.sock -X PROPFIND 'http://localhost/users/PRIVATE_MARKER'
    nginx -p "$PWD/" -e stderr -c nginx.conf -s quit
    trap - EXIT
    grep -Fq PRIVATE_MARKER logs/nginx/access.log
    jq -se 'length == 2 and all(.[]; .event == "nginx_access" and .vhost == "fixture.invalid" and .status == "204") and
      .[0].method == "POST" and .[0].route == "/Library/Media/Updated" and .[1].method == "-" and .[1].route == "-"' access.json

    substitute ${fixture} test.alloy \
      --replace-fail /var/log "$PWD/logs" \
      --replace-fail /srv/fixture "$PWD/extra" \
      --replace-fail 'tail_from_end = true' 'tail_from_end = false'
    alloy run --disable-reporting --server.http.listen-addr=127.0.0.1:12345 test.alloy > actual 2>&1 &
    pid=$!
    trap 'kill "$pid" 2>/dev/null || true' EXIT
    # Excluded files can be discovered after all expected records arrive.
    sleep 15
    kill "$pid"
    wait "$pid"
    trap - EXIT
    if grep -Fq -e PRIVATE_MARKER -e Aa1Bb2Cc3Dd4 access.json actual; then
      echo 'Restricted file, request or test secret reached the output' >&2
      exit 1
    fi
    for event in NESTED_EVENT EXTRA_EVENT MESSAGES_EVENT SYSLOG_EVENT 'fixture token:REDACTED !'; do
      grep -Fq "$event" actual
    done
    test "$(grep -Fc 'msg="received log entry"' actual)" -eq 5
    touch "$out"
  ''
