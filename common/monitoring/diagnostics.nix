{
  config,
  lib,
  ...
}: let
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
        category = matches "[a-z][a-z0-9_.-]{0,63}";
        fields = check: keys: lib.genAttrs keys (_: check);
        logFields = fields category ["name" "subsystem" "platform" "error_class" "error_code" "old_state" "new_state"] // {inherit version;};
        spanFields =
          fields category ["event" "name" "gateway_state" "old_state" "new_state" "exit_reason" "supervision_mode" "status" "source" "delivery_outcome" "error_class"]
          // fields count ["active_agents" "platform_count" "fatal_platform_count" "duration_ms"]
          // fields flag ["restart_requested" "gateway_busy" "gateway_drainable"]
          // {
            inherit version;
            job_key = opaqueId;
          };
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
          ++ keep "log" logFields;
        trace_statements = metadata ++ [''set(span.trace_state, "")''] ++ keep "span" spanFields;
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
