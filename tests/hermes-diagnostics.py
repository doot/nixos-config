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
pid = {"key": "hermes.pid", "value": {"intValue": "321"}}
tokens = {"key": "gen_ai.usage.input_tokens", "value": {"intValue": "42"}}
log = {
    "body": {"stringValue": "gateway diagnostic"},
    "severityNumber": 13,
    "severityText": "PRIVATE_MARKER",
    "eventName": "PRIVATE_MARKER",
    "attributes": [warning, error, platform, marker, dict(marker, key="hermes.message"), dict(marker, key="hermes.severity")],
}
span = {"traceId": "a" * 32, "spanId": "b" * 16, "traceState": "vendor=PRIVATE_MARKER"}
expected_spans = {
    "hermes.gateway_health": [agents, busy, pid, state],
    "hermes.cron_execution": [job],
    "gen_ai.chat": [tokens],
}
content = [marker, dict(marker, key="gen_ai.output.messages"), dict(marker, key="hermes.prompt")]
content.extend(dict(marker, key=key) for key in ("gen_ai.tool.call.arguments", "gen_ai.tool.call.result"))
spans = [dict(span, name=name, attributes=[*fields, *content]) for name, fields in expected_spans.items()]
chat = next(item for item in spans if item["name"] == "gen_ai.chat")
chat.update(
    status={"code": 2, "message": "PRIVATE_MARKER"},
    events=[{"name": "exception", "attributes": [marker]}],
    startTimeUnixNano="1000000",
    endTimeUnixNano="2000000",
)
spans.extend([
    dict(span, name="a private message"),
    dict(span, name="hermes.cron_execution", links=[{"traceId": "c" * 32, "spanId": "d" * 16, "attributes": [marker]}]),
])
expected_spans["redacted"] = []
profiled = dict(log, attributes=[
    warning,
    dict(platform, value={"stringValue": "example-profile:matrix"}),
    {"key": "hermes.subsystem", "value": {"stringValue": "platform.example-profile:matrix"}},
])
logs = [log, profiled, {"body": {"stringValue": "PRIVATE_MARKER"}}]
malformed_logs = [dict(log, attributes=[warning])]
for value in [{"stringValue": "private message"}, {"boolValue": True}, {"stringValue": "x" * 65}]:
    malformed_logs.append(dict(log, attributes=[warning, dict(platform, value=value), {"key": "hermes.subsystem", "value": value}]))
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
            invalid = [dict(span, name="hermes.cron_execution", attributes=[dict(marker, key="hermes.job_key")])]
        else:
            invalid = malformed_logs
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
            expected_records = expected_spans if valid else {"hermes.cron_execution": []}
            assert sorted(item["name"] for item in retained) == sorted(expected_records), retained
            for item in retained:
                assert not item.get("traceState"), item
                assert sorted(item.get("attributes", []), key=by_key) == sorted(expected_records[item["name"]], key=by_key), item
                if item["name"] == "gen_ai.chat":
                    assert item["status"] == {"code": 2} and not item.get("events"), item
                    assert item["startTimeUnixNano"] == "1000000" and item["endTimeUnixNano"] == "2000000", item
        else:
            if valid:
                diagnostic, secondary = retained
                assert sorted(diagnostic["attributes"], key=by_key) == [error, warning, platform], diagnostic
                assert sorted(secondary["attributes"], key=by_key) == [
                    warning,
                    dict(platform, value={"stringValue": "matrix"}),
                    {"key": "hermes.subsystem", "value": {"stringValue": "platform.matrix"}},
                ], secondary
            else:
                assert [item["attributes"] for item in retained] == [[warning]] * len(malformed_logs), retained
            for item in retained:
                assert item["severityNumber"] == log["severityNumber"] and item["body"] == log["body"], item
                assert not item.get("severityText") and not item.get("eventName"), item
