"""Exercise the configured Collector policies with local file exporters."""

import http.client
import json
import os
import subprocess
import time
from operator import itemgetter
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

marker = {"key": "gen_ai.input.messages", "value": {"stringValue": "PRIVATE_MARKER"}}
schema_url = "https://example.invalid/PRIVATE_MARKER"
service = {"key": "service.name", "value": {"stringValue": "hermes-gateway"}}
instance = {"key": "service.instance.id", "value": {"stringValue": "sha256:" + "a" * 24}}
warning = {"key": "hermes.name", "value": {"stringValue": "gateway.log.warning"}}
error = {"key": "hermes.error_code", "value": {"stringValue": "upstream_busy"}}
platform = {"key": "hermes.platform", "value": {"stringValue": "new_connector"}}
state = {"key": "hermes.gateway_state", "value": {"stringValue": "resuming"}}
job = {"key": "hermes.job_key", "value": {"stringValue": "sha256:" + "b" * 24}}
agents = {"key": "hermes.active_agents", "value": {"intValue": "2"}}
busy = {"key": "hermes.gateway_busy", "value": {"boolValue": True}}
log = {
    "body": {"stringValue": "gateway diagnostic"},
    "severityNumber": 13,
    "severityText": "PRIVATE_MARKER",
    "eventName": "PRIVATE_MARKER",
    "attributes": [warning, error, platform, marker, dict(marker, key="hermes.severity")],
}
span = {"traceId": "a" * 32, "spanId": "b" * 16, "traceState": "vendor=PRIVATE_MARKER", "attributes": [marker]}
spans = []
expected_spans = {}
for event, fields in [("gateway_health", [agents, busy, state]), ("cron_execution", [job])]:
    kind_attr = {"key": "hermes.event", "value": {"stringValue": event}}
    name = f"hermes.{event}"
    expected_spans[name] = [kind_attr, *fields]
    spans.append(dict(span, name=name, attributes=[marker, *expected_spans[name]]))
spans.extend([
    dict(span, name="gen_ai.chat"),
    dict(spans[0], status={"message": "PRIVATE_MARKER"}),
    dict(spans[1], events=[{"name": "PRIVATE_MARKER"}]),
    dict(spans[0], links=[{"traceId": "c" * 32, "spanId": "d" * 16, "attributes": [marker]}]),
])
logs = [log, {"body": {"stringValue": "PRIVATE_MARKER"}}]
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

    for signal, kind, scope, key, records in [
        ("traces", "Spans", "gateway_monitoring", "spans", spans),
        ("logs", "Logs", "gateway_diagnostics", "logRecords", logs),
    ]:
        instrumentation = {"name": "PRIVATE_MARKER", "version": "PRIVATE_MARKER", "attributes": [marker]}
        scoped = {key: records, "scope": instrumentation, "schemaUrl": schema_url}
        tag = {"key": "telemetry.scope", "value": {"stringValue": scope}}
        wrong_service = {"key": "service.name", "value": {"stringValue": "unrelated"}}
        wrong_scope = {"key": "telemetry.scope", "value": {"stringValue": "unrelated"}}
        cases = ([service, tag, marker, instance], [service], [tag], [wrong_service, tag], [service, wrong_scope])
        resources = [{"resource": {"attributes": attrs}, f"scope{kind}": [scoped], "schemaUrl": schema_url} for attrs in cases]
        if signal == "traces":
            invalid = [
                dict(spans[0], attributes=[dict(agents, value={"intValue": "-1"}), dict(busy, value={"stringValue": "true"})]),
                dict(spans[1], attributes=[dict(marker, key="hermes.job_key"), dict(marker, key="hermes.status")]),
            ]
        else:
            invalid_fields = [
                dict(marker, key="hermes.error_code"),
                dict(platform, value={"stringValue": "private message"}),
                {"key": "hermes.subsystem", "value": {"stringValue": "a" * 256}},
            ]
            invalid = [dict(log, attributes=[warning, *invalid_fields])]
        resources.append({"resource": {"attributes": [service, tag, dict(marker, key="service.instance.id")]}, f"scope{kind}": [{key: invalid}]})
        client.request("POST", f"/v1/{signal}", json.dumps({f"resource{kind}": resources}), {"Content-Type": "application/json"})
        response = client.getresponse()
        assert response.status == 200, response.read()
        response.read()
finally:
    process.terminate()
    assert process.wait(timeout=10) == 0

by_key = itemgetter("key")
for signal, kind, key in [("traces", "Spans", "spans"), ("logs", "Logs", "logRecords")]:
    text = Path(signal).read_text()
    assert "PRIVATE_MARKER" not in text, signal
    batches = [batch for line in text.splitlines() for batch in json.loads(line)[f"resource{kind}"]]
    assert sorted(instance in batch["resource"]["attributes"] for batch in batches) == [False, True], batches
    for batch in batches:
        attributes = batch["resource"]["attributes"]
        valid = instance in attributes
        expected = {"service.name", "telemetry.scope"}
        if valid:
            expected.add("service.instance.id")
        assert {entry["key"] for entry in attributes} == expected, attributes
        assert not batch.get("schemaUrl")
        assert all(not group.get("scope") and not group.get("schemaUrl") for group in batch[f"scope{kind}"])
        retained = [item for group in batch[f"scope{kind}"] for item in group[key]]
        if signal == "traces":
            assert sorted(item["name"] for item in retained) == sorted(expected_spans), retained
            for item in retained:
                assert not item.get("traceState"), item
                expected_fields = expected_spans[item["name"]] if valid else []
                assert sorted(item.get("attributes", []), key=by_key) == sorted(expected_fields, key=by_key), item
        else:
            (diagnostic,) = retained
            assert diagnostic["severityNumber"] == log["severityNumber"], diagnostic
            assert not diagnostic.get("severityText") and not diagnostic.get("eventName"), diagnostic
            assert diagnostic["body"] == log["body"]
            assert sorted(diagnostic["attributes"], key=by_key) == ([error, warning, platform] if valid else [warning]), diagnostic
