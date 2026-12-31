"""Check shared OTLP diagnostics and Hermes gauge transitions before cache expiry."""

import http.client
import json
import os
import subprocess
import time
from pathlib import Path

from prometheus_client.parser import text_string_to_metric_families

config = json.loads(os.environ["COLLECTOR_CONFIG"])
receiver = config["receivers"]["otlp"]["protocols"]["http"]["endpoint"]
prometheus = config["exporters"]["prometheus"]
assert receiver.startswith("127.0.0.1:") and prometheus["endpoint"].startswith("127.0.0.1:")
config["exporters"] = {"prometheus": prometheus}
pipelines = config["service"]["pipelines"]
for signal in ("logs", "traces"):
    config["exporters"][f"file/{signal}"] = {"path": str(Path(signal).absolute())}
    pipelines[signal]["exporters"] = [f"file/{signal}"]
Path("collector.json").write_text(json.dumps(config))


def _attribute(key: str, value: str) -> dict:
    return {"key": key, "value": {"stringValue": value}}


def _post(client: http.client.HTTPConnection, signal: str, payload: dict) -> None:
    client.request("POST", f"/v1/{signal}", json.dumps(payload), {"Content-Type": "application/json"})
    response = client.getresponse()
    assert response.status == 200, response.read()
    response.read()


def _check_metrics(client: http.client.HTTPConnection) -> None:
    now = int(time.time())
    for observed, version, mode, agents, state, up, gateway, pressure, previous in [
        (now - 60, "0.1", "manual", 5, "connected", 1, "running", "ok", "none"),
        (now, "0.2", "systemd", 2, "fatal", 0, "draining", "critical", "watchdog"),
    ]:
        base = {"service.instance.id": "gateway", "service.version": version, "hermes.supervision_mode": mode}
        platform = {"hermes.platform": "ntfy", "hermes.platform.state": state}
        metrics = []
        for name, value, labels in [
            ("gateway.active_agents", agents, {}),
            ("gateway.state", 1, {"hermes.gateway.state": gateway}),
            ("gateway.memory_pressure", 1, {"hermes.memory_pressure": pressure}),
            ("gateway.previous_exit", 1, {"hermes.previous_exit": previous}),
            ("platform.up", up, platform),
            ("platform.degraded", 1 - up, {**platform, "hermes.error_code": "unknown" if up else "timeout"}),
        ]:
            point = {
                "timeUnixNano": str(observed * 1_000_000_000),
                "asInt": str(value),
                "attributes": [_attribute(k, v) for k, v in (base | labels).items()],
            }
            metrics.append({"name": f"hermes.{name}", "gauge": {"dataPoints": [point]}})
        scoped = {"scope": {"name": "hermes.gateway.health"}, "metrics": metrics}
        batches = []
        for service in ("hermes-gateway", "worker"):
            resource = {"attributes": [_attribute("service.name", service), _attribute("service.instance.id", "gateway")]}
            batches.append({"resource": resource, "scopeMetrics": [scoped]})
        _post(client, "metrics", {"resourceMetrics": batches})

    exporter = http.client.HTTPConnection(prometheus["endpoint"], timeout=4)
    exporter.request("GET", "/metrics")
    response = exporter.getresponse()
    assert response.status == 200, response.read()
    samples = [sample for family in text_string_to_metric_families(response.read().decode()) for sample in family.samples]
    hermes = [s for s in samples if s.labels.get("job") == "hermes-gateway"]
    for name, expected in [("gateway_active_agents", 2), ("platform_up", 0), ("platform_degraded", 1)]:
        current = [s for s in hermes if s.name == f"hermes_{name}"]
        assert [s.value for s in current] == [expected], current
        assert current[0].labels["instance"] == "gateway"
        if name.startswith("platform_"):
            assert current[0].labels["hermes_platform"] == "ntfy"
    for name, label, expected in [
        ("platform_state", "hermes_platform_state", "fatal"),
        ("gateway_state", "hermes_gateway_state", "draining"),
        ("gateway_memory_pressure", "hermes_memory_pressure", "critical"),
        ("gateway_previous_exit", "hermes_previous_exit", "watchdog"),
    ]:
        states = [s for s in hermes if s.name == f"hermes_{name}_last_seen_seconds"]
        assert sorted(s.value for s in states) == [now - 60, now], states
        latest = max(states, key=lambda s: s.value).labels
        assert latest[label] == expected and latest["service_version"] == "0.2" and latest["hermes_supervision_mode"] == "systemd", latest
        if name == "platform_state":
            assert latest["hermes_platform"] == "ntfy" and latest["hermes_error_code"] == "timeout"
    worker = [s for s in samples if s.labels.get("job") == "worker" and s.name == "hermes_platform_up"]
    assert sorted((s.labels["hermes_platform_state"], s.value) for s in worker) == [("connected", 1), ("fatal", 0)], worker


scope = {"name": "worker.loader", "version": "1.2"}
log = {"body": {"stringValue": "Cannot read /srv/data/file"}, "severityText": "WARN"}
span = {
    "traceId": "a" * 32,
    "spanId": "b" * 16,
    "name": "GET /items/{id}",
    "attributes": [_attribute("request.id", "request-42"), _attribute("gen_ai.input.messages", "test message")],
    "status": {"code": 2, "message": "File not found"},
    "events": [{"name": "exception", "attributes": [_attribute("exception.stacktrace", "loader.py:42")]}],
    "links": [{"traceId": "c" * 32, "spanId": "d" * 16, "attributes": [_attribute("queue", "jobs")]}],
}
process = subprocess.Popen(["otelcol", "--config=file:collector.json"])
try:
    client = http.client.HTTPConnection(receiver, timeout=4)
    for _ in range(100):
        assert process.poll() is None, "Collector exited before receiving diagnostics"
        try:
            client.connect()
            break
        except OSError:
            time.sleep(0.05)
    else:
        raise AssertionError("Collector did not start")

    expected = {}
    for signal, kind, key, record in [("traces", "Spans", "spans", span), ("logs", "Logs", "logRecords", log)]:
        scoped = {"scope": scope, key: [record]}
        batches = []
        for name in ("hermes-gateway", "worker"):
            resource = {"attributes": [_attribute("service.name", name), _attribute("host.name", "node-1")]}
            batches.append({"resource": resource, f"scope{kind}": [scoped]})
        expected[signal] = {f"resource{kind}": batches}
        _post(client, signal, expected[signal])
    _check_metrics(client)
finally:
    process.terminate()
    assert process.wait(timeout=10) == 0

for signal, payload in expected.items():
    exported = [json.loads(line) for line in Path(signal).read_text().splitlines()]
    assert exported == [payload], (signal, exported)
