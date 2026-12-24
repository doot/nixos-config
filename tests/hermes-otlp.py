"""Verify diagnostic records against the gateway's OpenTelemetry SDK, without sending data."""

import os
from unittest.mock import Mock

from opentelemetry.sdk.logs.export import InMemoryLogRecordExporter
from opentelemetry.sdk.trace import TracerProvider

from agent.monitoring import gateway_health_export as health
from agent.monitoring import otlp_exporter

endpoint = os.environ["OTLP_ENDPOINT"]
config = {"monitoring": {"install_id": "fixture", "export": {"otlp": {"endpoint": endpoint}}}}
base = endpoint.removesuffix("/v1/traces")
assert endpoint == f"{base}/v1/traces"
assert health._exporter_kwargs(config, "metrics")["endpoint"] == f"{base}/v1/metrics"

sdk = otlp_exporter._require_sdk(health._METRICS_SDK, auto_install=False)
exporter = InMemoryLogRecordExporter()
factory = Mock(return_value=exporter)
stream = health.GatewayDiagnosticLogStreamer(config, dict(sdk, OTLPLogExporter=factory))
assert factory.call_args.kwargs["endpoint"] == f"{base}/v1/logs"
try:
    tracer = TracerProvider().get_tracer("test")
    with tracer.start_as_current_span("unrelated"):
        stream([{"event": "gateway_diagnostic", "name": "gateway.log.warning", "severity": "warning", "message": "omit this text"}])
    stream._provider.force_flush()
    (entry,) = exporter.get_finished_logs()
    record = entry.log_record
    assert record.body == "gateway diagnostic" and record.attributes["hermes.name"] == "gateway.log.warning"
    assert not record.trace_id and not record.span_id
    assert "omit this text" not in str(record.attributes)
finally:
    stream.shutdown()
