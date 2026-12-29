"""Verify that the Collector preserves diagnostic context from different services."""

import http.client
import json
import os
import subprocess
import time
from pathlib import Path

config = json.loads(os.environ["COLLECTOR_CONFIG"])
receiver = config["receivers"]["otlp"]["protocols"]["http"]["endpoint"]
assert receiver.startswith("127.0.0.1:")
config["exporters"] = {}
pipelines = config["service"]["pipelines"]
del pipelines["metrics"]
for signal in ("logs", "traces"):
    config["exporters"][f"file/{signal}"] = {"path": str(Path(signal).absolute())}
    pipelines[signal]["exporters"] = [f"file/{signal}"]
Path("collector.json").write_text(json.dumps(config))


def _attribute(key: str, value: str) -> dict:
    return {"key": key, "value": {"stringValue": value}}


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
        client.request("POST", f"/v1/{signal}", json.dumps(expected[signal]), {"Content-Type": "application/json"})
        response = client.getresponse()
        assert response.status == 200, response.read()
        response.read()
finally:
    process.terminate()
    assert process.wait(timeout=10) == 0

for signal, payload in expected.items():
    exported = [json.loads(line) for line in Path(signal).read_text().splitlines()]
    assert exported == [payload], (signal, exported)
