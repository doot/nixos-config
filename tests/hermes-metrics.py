"""Require one current connector value even while the collector retains old states."""

import http.client
import json
import os
import subprocess
import time

receiver = http.client.HTTPConnection(os.environ["OTLP_RECEIVER"], timeout=3)
exporter = http.client.HTTPConnection(os.environ["PROM_EXPORTER"], timeout=3)
process = subprocess.Popen(["otelcol", "--config=file:" + os.environ["COLLECTOR_CONFIG"]])
try:
    for _ in range(100):
        assert process.poll() is None, "Collector exited before receiving metrics"
        try:
            receiver.connect()
            break
        except OSError:
            time.sleep(0.05)
    else:
        raise AssertionError("OTLP receiver did not start")

    for state, up in [("connected", 1), ("fatal", 0)]:
        metrics = []
        for name, value in [("up", up), ("degraded", 1 - up)]:
            attributes = {"hermes.platform": "matrix", "hermes.platform.state": state}
            if name == "degraded":
                attributes["hermes.error_code"] = "unknown" if up else "timeout"
            point = {
                "timeUnixNano": str(time.time_ns()),
                "asInt": str(value),
                "attributes": [{"key": k, "value": {"stringValue": v}} for k, v in attributes.items()],
            }
            metrics.append({"name": f"hermes.platform.{name}", "gauge": {"dataPoints": [point]}})
        payload = json.dumps({"resourceMetrics": [{"scopeMetrics": [{"metrics": metrics}]}]})
        receiver.request("POST", "/v1/metrics", payload, {"Content-Type": "application/json"})
        response = receiver.getresponse()
        assert response.status == 200, response.read()
        response.read()

    exporter.request("GET", "/metrics")
    lines = exporter.getresponse().read().decode().splitlines()
    for metric, expected in [("up", 0), ("degraded", 1)]:
        samples = [line for line in lines if line.startswith(f"hermes_platform_{metric}{{")]
        assert len(samples) == 1 and 'hermes_platform="matrix"' in samples[0] and float(samples[0].split()[-1]) == expected, samples
    states = [line for line in lines if line.startswith("hermes_platform_state_last_seen_seconds{")]
    assert len(states) == 2 and 'hermes_platform_state="fatal"' in max(states, key=lambda line: float(line.split()[-1])), states
finally:
    process.terminate()
    process.wait(timeout=5)
