{config, ...}: let
  tempo = config.services.tempo.settings;
  lokiPort = config.services.loki.configuration.server.http_listen_port;
  loopback = "127.0.0.1";
  httpPort = 3200;
  # Loki uses the default gRPC port on the same host.
  grpcPort = 9096;
  memberlistPort = 7947;
  otlpGrpcPort = 4317;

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
          http_listen_port = httpPort;
          grpc_listen_address = loopback;
          grpc_listen_port = grpcPort;
        };
        distributor = {
          receivers.otlp.protocols.grpc.endpoint = "${loopback}:${toString otlpGrpcPort}";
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
          bind_port = memberlistPort;
        };
        storage.trace = {
          backend = "local";
          wal.path = "wal";
          local.path = "blocks";
        };
      };
    };

    opentelemetry-collector.settings = {
      # Matches are dropped. Require the gateway's redacted streams because the IP rule also admits other SDKs.
      processors."filter/hermes" = {
        error_mode = "propagate";
        trace_conditions = [
          ''not (resource.attributes["service.name"] == "hermes-gateway" and resource.attributes["telemetry.scope"] == "gateway_monitoring")''
          # Drop all nested events, not the parent span: events can embed messages and stack traces.
          "spanevent.name != nil"
          # Linked spans can carry unsanitized attributes on each link. The filter cannot remove links individually.
          "Len(span.links) > 0"
        ];
        log_conditions = [
          ''not (resource.attributes["service.name"] == "hermes-gateway" and resource.attributes["telemetry.scope"] == "gateway_diagnostics")''
          # Rendered warnings can quote messages or paths. Native diagnostics use a constant body.
          ''log.body != "gateway diagnostic"''
        ];
      };
      processors."transform/hermes" = let
        # Raw install and job identifiers can tie telemetry back to a specific operator.
        opaqueId = "^sha256:[0-9a-f]{24}$";
        connector = "[a-z0-9][a-z0-9_-]{0,63}";
        # SDK metadata can include hostnames, private schema URLs and application-defined logger names.
        metadata = [
          ''keep_keys(resource.attributes, ["service.name", "service.instance.id", "telemetry.scope"])''
          ''delete_key(resource.attributes, "service.instance.id") where not IsMatch(resource.attributes["service.instance.id"], "${opaqueId}")''
          "clear(resource.schema_url)"
          "clear(scope.attributes)"
          "clear(scope.schema_url)"
          "clear(scope.name)"
          "clear(scope.version)"
        ];
      in {
        error_mode = "propagate";
        # Trust Hermes for field values. Extra SDK attributes can carry prompts, responses and tool payloads.
        log_statements =
          metadata
          ++ [
            ''
              keep_keys(log.attributes, [
                "hermes.name", "hermes.subsystem", "hermes.platform", "hermes.error_class",
                "hermes.error_code", "hermes.old_state", "hermes.new_state", "hermes.version"
              ])
            ''
            # Multiplexed gateways use profile:connector. Keep the connector, not the profile or arbitrary runtime text.
            ''replace_pattern(log.attributes["hermes.platform"], "^[^:]+:", "")''
            ''replace_pattern(log.attributes["hermes.subsystem"], "^platform[.][^:]+:", "platform.")''
            ''delete_key(log.attributes, "hermes.platform") where not IsString(log.attributes["hermes.platform"]) or not IsMatch(log.attributes["hermes.platform"], "^${connector}$")''
            ''delete_key(log.attributes, "hermes.subsystem") where not IsString(log.attributes["hermes.subsystem"]) or not IsMatch(log.attributes["hermes.subsystem"], "^(platform[.])?${connector}$")''
            # Text labels can repeat a warning; severityNumber preserves its level.
            "clear(log.severity_text)"
            "clear(log.event_name)"
          ];
        trace_statements =
          metadata
          ++ [
            ''
              keep_keys(span.attributes, [
                "hermes.event", "hermes.name", "hermes.gateway_state", "hermes.old_state", "hermes.new_state",
                "hermes.exit_reason", "hermes.restart_requested", "hermes.active_agents", "hermes.gateway_busy",
                "hermes.gateway_drainable", "hermes.platform_count", "hermes.fatal_platform_count", "hermes.version",
                "hermes.supervision_mode", "hermes.pid", "hermes.status", "hermes.job_key", "hermes.source",
                "hermes.duration_ms", "hermes.delivery_outcome", "hermes.error_class",
                "gen_ai.usage.input_tokens", "gen_ai.usage.output_tokens"
              ])
            ''
            ''delete_key(span.attributes, "hermes.job_key") where not IsMatch(span.attributes["hermes.job_key"], "${opaqueId}")''
            # Dynamic names, error descriptions and vendor context can contain request text. Keep timing and status codes.
            ''set(span.name, "redacted") where not IsMatch(span.name, "^[A-Za-z][A-Za-z0-9_.-]*$")''
            "clear(span.status.message)"
            "clear(span.trace_state)"
          ];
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
