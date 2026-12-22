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
    printf '%s\n' 'Selected sync target /mnt/data' "$request" \
      'method=GET path=/reset/PRIVATE_MARKER status=200' \
      '{"method":"GET","path":"/profile/PRIVATE_MARKER","status":200}' \
      'TRACE /reset/PRIVATE_MARKER' 'CONNECT PRIVATE_MARKER:443' \
      'aUtHoRiZaTiOn: PRIVATE_MARKER' 'cOoKiE: PRIVATE_MARKER' \
      'failed to delete /var/lib/foo/bar' \
      'Started listener at https://localhost:8080' \
      'Timeout for /store?key=PRIVATE_MARKER after 2s' > logs/app/sub/service.log
    printf '%s\n' EXTRA_EVENT "$request" > extra/worker.out
    echo "proxy: $request" > logs/syslog
    echo 'nginx: request: "GET /?key=PRIVATE_MARKER"' > logs/messages
    echo 'PRIVATE_MARKER' > logs/app/sub/auth.log

    # Replay the fixtures without starting the journal, syslog listener or Loki writer.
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
    if grep -Eq 'PRIVATE_MARKER|summarize_http=|localhost:8080' actual; then
      echo 'Private data or internal labels reached the collector output' >&2
      exit 1
    fi
    grep -F 'msg="received log entry"' actual
    grep -Fq 'entry="Selected sync target /mnt/data"' actual
    grep -Fq 'entry="failed to delete /var/lib/foo/bar"' actual
    grep -Fq 'entry="Started listener at [url]"' actual
    grep -Fq 'entry="Timeout for [url] after 2s"' actual
    grep -Fq 'entry=EXTRA_EVENT' actual
    test "$(grep -Fc 'msg="received log entry"' actual)" -eq 18
    test "$(grep -Fc 'method=POST status=204 bytes=0 route=/Library/Media/Updated client=Radarr' actual)" -eq 4
    test "$(grep -Fc 'method=GET status=200 bytes=- route=other client=other' actual)" -eq 2
    grep -Fq 'method=TRACE status=- bytes=- route=other client=other' actual
    grep -Fq 'method=CONNECT status=- bytes=- route=other client=other' actual
    test "$(grep -Fc 'method=- status=- bytes=- route=other client=other' actual)" -eq 5
    touch "$out"
  ''
