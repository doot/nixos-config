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

    platforms = [f"connector{i}" for i in range(32)]
    transitions = [
        ("connected", 1, "0.1", "manual"),
        ("fatal", 0, "0.2", "systemd"),
        ("connected", 1, "0.2", "systemd"),
        ("retrying", 0, "0.2", "systemd"),
        ("disconnected", 0, "0.2", "systemd"),
        ("failed", 0, "0.2", "systemd"),
    ]
    for agents, (state, up, version, supervision) in enumerate(transitions, start=1):
        metrics = []
        base = {"service.instance.id": "gateway", "service.version": version, "hermes.supervision_mode": supervision}
        for name, value in [("gateway.active_agents", agents), ("platform.up", up), ("platform.degraded", 1 - up)]:
            points = []
            for platform in platforms if name.startswith("platform.") else [None]:
                attributes = base.copy()
                if platform is not None:
                    attributes.update({"hermes.platform": platform, "hermes.platform.state": state})
                if name == "platform.degraded":
                    attributes["hermes.error_code"] = "unknown" if up else "timeout"
                points.append(
                    {
                        "timeUnixNano": str(time.time_ns()),
                        "asInt": str(value),
                        "attributes": [{"key": k, "value": {"stringValue": v}} for k, v in attributes.items()],
                    }
                )
            metrics.append({"name": f"hermes.{name}", "gauge": {"dataPoints": points}})
        payload = json.dumps({"resourceMetrics": [{"scopeMetrics": [{"metrics": metrics}]}]})
        receiver.request("POST", "/v1/metrics", payload, {"Content-Type": "application/json"})
        response = receiver.getresponse()
        assert response.status == 200, response.read()
        response.read()

    exporter.request("GET", "/metrics")
    lines = exporter.getresponse().read().decode().splitlines()
    samples = [line for line in lines if line.startswith("hermes_")]
    assert len(samples) <= int(os.environ["SAMPLE_LIMIT"]), len(samples)
    workload = [line for line in samples if line.startswith("hermes_gateway_active_agents{")]
    assert len(workload) == 1 and float(workload[0].split()[-1]) == len(transitions), workload
    for platform in platforms:
        subset = [line for line in samples if f'hermes_platform="{platform}"' in line]
        for metric, expected in [("up", 0), ("degraded", 1)]:
            current = [line for line in subset if line.startswith(f"hermes_platform_{metric}{{")]
            assert len(current) == 1 and float(current[0].split()[-1]) == expected, current
        states = [line for line in subset if line.startswith("hermes_platform_state_last_seen_seconds{")]
        assert len(states) == len(transitions), states
        latest = max(states, key=lambda line: float(line.split()[-1]))
        assert 'hermes_platform_state="failed"' in latest and 'service_version="0.2"' in latest and 'hermes_supervision_mode="systemd"' in latest, latest
finally:
    process.terminate()
    process.wait(timeout=5)
