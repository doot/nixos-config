{host}: let
  inherit (host) pkgs;
  inherit (pkgs) lib;
  testHost = host.extendModules {
    modules = [
      {
        roles.alloy = {
          extraLogPaths = lib.mkForce ["/srv/fixture/*"];
          lokiHost = lib.mkForce "127.0.0.1";
        };
      }
    ];
  };
  inherit (testHost) config;
  inherit (config.roles.alloy) lokiHost lokiPort syslogPort;
  fixture = pkgs.writeText "fixture.alloy" ''
    ${config.environment.etc."alloy/config.alloy".text}
    loki.source.api "test" {
      http {
        listen_address = "${lokiHost}"
        listen_port = ${toString lokiPort}
      }
      grpc { listen_address = "${lokiHost}" }
      forward_to = [loki.echo.test.receiver]
    }
    loki.echo "test" {}
  '';
  inherit (config.services.nginx) virtualHosts;
  redirect = virtualHosts.hermes-http;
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
      server {
        listen unix:@root@/http.sock;
        server_name redirect.invalid;
        ${redirect.extraConfig}
        return ${redirect.locations."/".return};
      }
      server {
        listen unix:@root@/http.sock;
        server_name app.invalid;
        ${virtualHosts.${redirect.serverName}.extraConfig}
        return 204;
      }
    }
  '';
in
  assert lib.hasInfix "\nRateLimitIntervalSec=0\n" config.environment.etc."systemd/journald@nginx-access.conf".text;
  assert config.systemd.services.alloy.environment.NGINX_ACCESS_JOURNAL == "/var/log/journal/%m.nginx-access";
    pkgs.runCommand "alloy-file-logs" {
      nativeBuildInputs = [config.services.alloy.package config.services.nginx.package pkgs.curl pkgs.jq];
    } ''
      mkdir -p logs/{nginx,app/sub,audit,journal,private} extra
      for excluded in logs/{audit,journal,private,nginx}/app.log \
        logs/app/sub/{auth,secure,access,access-2026,proxy.access_2026}.log \
        extra/{auth,secure,access,secure.log,auth.log.1,secure-20261222,access.log.1,ssl_access_log}; do
        echo PRIVATE_MARKER > "$excluded"
      done
      echo NESTED_EVENT > logs/app/sub/accessibility.log
      echo EXTRA_EVENT > extra/worker.out
      echo MESSAGES_EVENT > logs/messages
      echo SYSLOG_EVENT > logs/syslog
      # Alloy's synthetic generic-api-key fixture.
      sample=Aa1Bb2Cc3Dd4Ee5Ff6Gg7Hh8Ii9Jj0Kk
      printf 'file token:%s !\n' "$sample" > logs/root.log

      # Use the real HTTP log format without writing to the host journal.
      substitute ${nginx} nginx.conf \
        --replace-fail '@root@' "$PWD" \
        --replace-fail /var/log/nginx/ "$PWD/logs/nginx/" \
        --replace-fail syslog:server=unix:/run/systemd/journal.nginx-access/dev-log,nohostname,tag=nginx_access "$PWD/access.json"
      nginx -p "$PWD/" -e stderr -c nginx.conf
      trap 'nginx -p "$PWD/" -e stderr -c nginx.conf -s quit' EXIT
      curl -fsS --unix-socket http.sock -A PRIVATE_MARKER -e 'http://localhost/PRIVATE_MARKER' \
        -X POST 'http://localhost/api/refresh?key=PRIVATE_MARKER'
      curl -fsS --unix-socket http.sock -X PROPFIND 'http://localhost/dav/a%20%22file%22?key=PRIVATE_MARKER'
      for host in redirect.invalid app.invalid; do
        curl -fsS --unix-socket http.sock -H "Host: $host" -o /dev/null 'http://localhost/api/ws?ticket=PRIVATE_MARKER'
      done
      nginx -p "$PWD/" -e stderr -c nginx.conf -s quit
      trap - EXIT
      grep -Fq PRIVATE_MARKER logs/nginx/access.log
      test "$(grep -Fc 'GET /api/ws ' logs/nginx/hermes-webapp.access.log)" -eq 2
      jq -se 'all(.[]; .event == "nginx_access" and keys == ["bytes","event","method","path","seconds","status","vhost"])
      and map([.vhost, .method, .path, .status]) == [
        ["fixture.invalid", "POST", "/api/refresh", "204"],
        ["fixture.invalid", "PROPFIND", "/dav/a \"file\"", "204"],
        ["redirect.invalid", "GET", "/api/ws", "308"],
        ["app.invalid", "GET", "/api/ws", "204"]
      ]' access.json

      export TEST_JOURNAL="$PWD/system" NGINX_ACCESS_JOURNAL="$PWD/access"
      for stream in system access; do
        mkdir "$stream"
        {
          echo "__REALTIME_TIMESTAMP=$(date +%s%6N)"
          echo _BOOT_ID=12345678123456781234567812345678
          if [ "$stream" = access ]; then echo _NAMESPACE=nginx-access; fi
          printf 'MESSAGE=%s token:%s !\n\n' "$stream" "$sample"
        } | ${config.systemd.package}/lib/systemd/systemd-journal-remote --split-mode=none --output="$PWD/$stream/system.journal" -
      done
      substitute ${fixture} test.alloy \
        --replace-fail 'loki.source.journal "journal" {' 'loki.source.journal "journal" {
          path = sys.env("TEST_JOURNAL")' \
        --replace-fail /var/log "$PWD/logs" \
        --replace-fail /srv/fixture "$PWD/extra" \
        --replace-fail 'tail_from_end = true' 'tail_from_end = false'
      alloy run --disable-reporting --server.http.listen-addr=127.0.0.1:12345 test.alloy > actual 2>&1 &
      pid=$!
      trap 'kill "$pid" 2>/dev/null || true' EXIT
      curl -fs --max-time 2 --retry 60 --retry-connrefused --retry-delay 1 http://127.0.0.1:12345/-/ready
      ${lib.getExe' pkgs.util-linux "logger"} --tcp --server ${lokiHost} --port ${toString syslogPort} --tag fixture "network token:$sample !"
      # Excluded files can be discovered after all expected records arrive.
      sleep 15
      kill "$pid"
      wait "$pid"
      trap - EXIT
      if grep -Fq -e PRIVATE_MARKER -e "$sample" access.json actual logs/nginx/hermes-webapp.access.log; then
        echo 'Restricted file, request or test secret reached the output' >&2
        exit 1
      fi
      for event in NESTED_EVENT EXTRA_EVENT MESSAGES_EVENT SYSLOG_EVENT {file,system,access,network}' token:REDACTED !'; do
        grep -Fq "$event" actual
      done
      grep -F 'access token:REDACTED !' actual | grep -Fq 'namespace=\"nginx-access\"'
      test "$(grep -Fc 'msg="received log entry"' actual)" -eq 8
      touch "$out"
    ''
