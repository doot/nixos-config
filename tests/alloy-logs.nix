{host}: let
  inherit (host) pkgs;
  inherit (pkgs) lib;
  testHost = host.extendModules {
    modules = [{roles.alloy.extraLogPaths = lib.mkForce ["/srv/fixture/*.out"];}];
  };
  inherit (testHost) config;
  parts = lib.splitString ''loki.write "grafana_loki"'' config.environment.etc."alloy/config.alloy".text;
  pipeline = assert builtins.length parts == 2; builtins.head parts;
  fixture = pkgs.writeText "fixture.alloy" ''
    ${lib.replaceStrings ["loki.write.grafana_loki.receiver"] ["loki.echo.test.receiver"] pipeline}
    loki.echo "test" {}
  '';
in
  pkgs.runCommand "alloy-file-logs" {nativeBuildInputs = [config.services.alloy.package];} ''
    mkdir -p logs/nginx logs/app/sub extra
    request='192.0.2.1 - - [01/Jan/2000:00:00:00 +0000] "POST /Library/Media/Updated?key=PRIVATE_MARKER HTTP/1.1" 204 0 "PRIVATE_MARKER" "Radarr/PRIVATE_MARKER"'
    printf '%s\n' 'malformed PRIVATE_MARKER' "$request" > logs/nginx/access.log
    echo 'unparsed PRIVATE_MARKER' > logs/nginx/error.log
    printf '%s\n' 'Selected sync target /mnt/data' "$request" > logs/app/sub/service.log
    printf '%s\n' EXTRA_EVENT "$request" > extra/worker.out
    echo "proxy: $request" > logs/syslog
    echo 'nginx: request: "GET /?key=PRIVATE_MARKER"' > logs/messages
    echo 'PRIVATE_MARKER' > logs/app/sub/auth.log

    # Replay the fixtures without starting the journal, syslog listener or Loki writer.
    substitute ${fixture} test.alloy \
      --replace-fail /var/log "$PWD/logs" \
      --replace-fail /srv/fixture "$PWD/extra" \
      --replace-fail 'tail_from_end = true' 'tail_from_end = false'
    touch actual
    alloy run --disable-reporting --server.http.listen-addr=127.0.0.1:12345 test.alloy > actual 2>&1 &
    pid=$!
    trap 'kill "$pid" 2>/dev/null || true' EXIT
    for _ in {1..150}; do
      if [[ $(grep -Fc 'msg="received log entry"' actual) -ge 9 ]]; then
        break
      fi
      kill -0 "$pid" || break
      sleep 0.1
    done
    kill "$pid"
    wait "$pid"
    trap - EXIT
    if grep -Eq 'PRIVATE_MARKER|summarize_http=' actual; then
      echo 'Private data or internal labels reached the collector output' >&2
      exit 1
    fi
    grep -F 'msg="received log entry"' actual
    grep -Fq 'entry="Selected sync target /mnt/data"' actual
    grep -Fq 'entry=EXTRA_EVENT' actual
    test "$(grep -Fc 'msg="received log entry"' actual)" -eq 9
    test "$(grep -Fc 'method=POST status=204 bytes=0 route=/Library/Media/Updated client=Radarr' actual)" -eq 4
    test "$(grep -Fc 'method=- status=- bytes=- route=other client=other' actual)" -eq 3
    touch "$out"
  ''
