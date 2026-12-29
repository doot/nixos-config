{config, ...}: let
  tempo = config.services.tempo.settings;
  lokiPort = config.services.loki.configuration.server.http_listen_port;
  loopback = "127.0.0.1";
  httpPort = 3200;
  # Loki uses the default gRPC port on the same host.
  grpcPort = 9096;
  memberlistPort = 7947;
  otlpGrpcPort = 4317;

  # Bound the backlog during backend outages so the Collector can still serve Prometheus.
  diagnosticQueue = {
    sizer = "bytes";
    queue_size = 4 * 1024 * 1024;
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
      exporters."otlp_grpc/tempo" = {
        endpoint = tempo.distributor.receivers.otlp.protocols.grpc.endpoint;
        tls.insecure = true;
        sending_queue = diagnosticQueue;
      };
      exporters."otlp_http/loki" = {
        endpoint = "http://${loopback}:${toString lokiPort}/otlp";
        sending_queue = diagnosticQueue;
      };
      service.pipelines = {
        traces = {
          receivers = ["otlp"];
          processors = ["memory_limiter"];
          exporters = ["otlp_grpc/tempo"];
        };
        logs = {
          receivers = ["otlp"];
          processors = ["memory_limiter"];
          exporters = ["otlp_http/loki"];
        };
      };
    };
  };
}
