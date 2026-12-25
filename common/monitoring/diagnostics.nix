{config, ...}: let
  tempo = config.services.tempo.settings;
  lokiPort = config.services.loki.configuration.server.http_listen_port;
  loopback = "127.0.0.1";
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
        metadata = [
          ''keep_keys(resource.attributes, ["service.name", "service.instance.id", "telemetry.scope"])''
          ''set(resource.schema_url, "")''
          ''keep_keys(scope.attributes, [])''
          ''set(scope.schema_url, "")''
          ''set(scope.name, "")''
          ''set(scope.version, "")''
        ];
        keep = context: keys: ''keep_keys(${context}.attributes, ${builtins.toJSON (map (k: "hermes.${k}") keys)})'';
      in {
        error_mode = "propagate";
        log_statements =
          metadata
          ++ [
            ''set(log.severity_text, "")''
            ''set(log.event_name, "")''
            (keep "log" ["name" "subsystem" "error_class" "error_code" "platform" "old_state" "new_state" "version"])
          ];
        trace_statements =
          metadata
          ++ [
            ''set(span.trace_state, "")''
            (keep "span" [
              "event"
              "name"
              "gateway_state"
              "old_state"
              "new_state"
              "exit_reason"
              "restart_requested"
              "active_agents"
              "gateway_busy"
              "gateway_drainable"
              "platform_count"
              "fatal_platform_count"
              "version"
              "supervision_mode"
              "status"
              "job_key"
              "source"
              "duration_ms"
              "delivery_outcome"
              "error_class"
            ])
          ];
      };
      exporters."otlp_grpc/tempo" = {
        endpoint = tempo.distributor.receivers.otlp.protocols.grpc.endpoint;
        tls.insecure = true;
      };
      exporters."otlp_http/loki".endpoint = "http://${loopback}:${toString lokiPort}/otlp";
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
