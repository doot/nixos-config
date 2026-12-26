{config, ...}: let
  tempo = config.services.tempo.settings;
  lokiPort = config.services.loki.configuration.server.http_listen_port;
  loopback = "127.0.0.1";
  # Limit each backlog to two full SDK batches so outages don't crowd out the Prometheus scrape.
  diagnosticQueue = {
    sizer = "items";
    queue_size = 1024;
    num_consumers = 1;
  };
in {
  services = {
    tempo = {
      enable = true;
      settings = {
        usage_report.reporting_enabled = false;
        server = {
          http_listen_address = loopback;
          http_listen_port = 3200;
          grpc_listen_address = loopback;
          # Loki uses the default gRPC port on the same host.
          grpc_listen_port = 9096;
        };
        distributor = {
          receivers.otlp.protocols.grpc.endpoint = "${loopback}:4317";
          ring.instance_addr = loopback;
        };
        live_store = {
          ring.instance_addr = loopback;
          wal.path = "live-store/traces";
          shutdown_marker_dir = "live-store/shutdown-marker";
        };
        backend_scheduler.local_work_path = "scheduler";
        block_builder.wal.path = "block-builder";
        backend_worker = {
          ring.instance_addr = loopback;
          compaction.block_retention = "168h";
        };
        memberlist = {
          bind_addr = [loopback];
          bind_port = 7947;
        };
        storage.trace = {
          backend = "local";
          wal.path = "wal";
          local.path = "blocks";
        };
      };
    };

    opentelemetry-collector.settings = {
      processors."filter/hermes" = {
        error_mode = "propagate";
        trace_conditions = [
          ''resource.attributes["service.name"] != "hermes-gateway" or resource.attributes["telemetry.scope"] != "gateway_monitoring"''
          ''span.name != "hermes.gateway_health" and span.name != "hermes.cron_execution"''
          ''Len(span.events) > 0 or Len(span.links) > 0 or span.status.message != ""''
        ];
        log_conditions = [
          ''resource.attributes["service.name"] != "hermes-gateway" or resource.attributes["telemetry.scope"] != "gateway_diagnostics"''
          ''log.body != "gateway diagnostic"''
        ];
      };
      processors."transform/hermes" = let
        matches = pattern: value: ''IsString(${value}) and IsMatch(${value}, "^(${pattern})$")'';
        count = value: ''IsInt(${value}) and ${value} >= 0'';
        flag = value: ''IsBool(${value})'';
        opaqueId = matches "sha256:[0-9a-f]{24}";
        version = matches "unknown|[0-9]{1,6}([.][0-9]{1,6}){2}";
        commonStates = "running|connected|ok|ready|fatal|degraded|error|failed|unknown";
        gatewayState = matches "${commonStates}|starting|draining|stopping|stopped|startup_failed";
        platformState = matches "${commonStates}|connecting|disconnected|disabled|paused|retrying";
        platforms = "local|telegram|discord|whatsapp|whatsapp_cloud|slack|signal|mattermost|matrix|email|sms|api_server|webhook|msgraph_webhook|bluebubbles|relay|ntfy";
        commonErrors = "auth_failed|rate_limited|timeout|network_error|invalid_config|unknown";
        gatewayErrors = "${commonErrors}|startup_failed|platform_fatal";
        validate = context: key: accepts: let
          value = ''${context}.attributes["${key}"]'';
        in ''delete_key(${context}.attributes, "${key}") where ${value} != nil and not (${accepts value})'';
        keep = context: rules: let
          keys = builtins.attrNames rules;
          names = map (key: "hermes.${key}") keys;
        in
          [''keep_keys(${context}.attributes, ${builtins.toJSON names})'']
          ++ map (key: validate context "hermes.${key}" rules.${key}) keys;
        metadata = [
          ''keep_keys(resource.attributes, ["service.name", "service.instance.id", "telemetry.scope"])''
          (validate "resource" "service.instance.id" opaqueId)
          ''set(resource.schema_url, "")''
          ''keep_keys(scope.attributes, [])''
          ''set(scope.schema_url, "")''
          ''set(scope.name, "")''
          ''set(scope.version, "")''
        ];
      in {
        error_mode = "propagate";
        log_statements =
          metadata
          ++ [
            ''set(log.severity_text, "")''
            ''set(log.event_name, "")''
          ]
          ++ keep "log" {
            inherit version;
            name = matches "gateway[.](startup_failed|log[.](warning|error|critical))|platform[.](fatal|state_change)";
            subsystem = matches "gateway|platform|platform[.](${platforms})";
            platform = matches platforms;
            error_class = matches gatewayErrors;
            error_code = matches gatewayErrors;
            old_state = platformState;
            new_state = platformState;
          };
        trace_statements =
          metadata
          ++ [''set(span.trace_state, "")'']
          ++ keep "span" {
            inherit version;
            event = matches "gateway_health|cron_execution";
            name = matches "gateway[.](health_snapshot|lifecycle|exit)";
            gateway_state = gatewayState;
            old_state = gatewayState;
            new_state = gatewayState;
            exit_reason = matches "${gatewayErrors}|restart_requested|signal|planned_stop";
            restart_requested = flag;
            active_agents = count;
            gateway_busy = flag;
            gateway_drainable = flag;
            platform_count = count;
            fatal_platform_count = count;
            supervision_mode = matches "systemd|s6|container|launchd|manual|unknown";
            status = matches "claimed|running|completed|failed|unknown|cancelled|missed";
            job_key = opaqueId;
            source = matches "builtin|direct|external|unknown";
            duration_ms = count;
            delivery_outcome = matches "queued|delivered|failed|suppressed|suppressed_acked|not_configured";
            error_class = matches "${commonErrors}|dispatch_failed|interrupted|empty_response";
          };
      };
      exporters."otlp_grpc/tempo" = {
        endpoint = tempo.distributor.receivers.otlp.protocols.grpc.endpoint;
        tls.insecure = true;
        sending_queue = diagnosticQueue;
      };
      exporters."otlp_http/loki" = {
        endpoint = "http://${loopback}:${toString lokiPort}/otlp";
        sending_queue = diagnosticQueue;
      };
      service = {
        pipelines.traces = {
          receivers = ["otlp"];
          processors = ["filter/hermes" "transform/hermes"];
          exporters = ["otlp_grpc/tempo"];
        };
        pipelines.logs = {
          receivers = ["otlp"];
          processors = ["filter/hermes" "transform/hermes"];
          exporters = ["otlp_http/loki"];
        };
      };
    };
  };
}
