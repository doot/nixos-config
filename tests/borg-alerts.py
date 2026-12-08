"""Pipe the evaluated Grafana alerting.rules.settings JSON to this test; requires promtool."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

settings = json.load(sys.stdin)
groups = [g for g in (settings or {}).get("groups", []) if g["name"] == "Borg"]
assert len(groups) == 1, "expected the provisioned Borg evaluation group"
rules = {r["uid"]: r for r in groups[0]["rules"]}
assert rules.keys() == {"borg-unit-failed", "borg-timer-overdue"}
for rule in rules.values():
    a, b = rule["data"]
    assert a["refId"] == "A" and a["model"]["instant"]
    assert a["datasourceUid"] == "zfMLV6SGz"
    assert b["refId"] == rule["condition"] and b["model"]["expression"] == "A"
    assert b["model"]["type"] == "threshold"
    assert b["model"]["conditions"][0]["evaluator"] == {"type": "gt", "params": [0]}
    assert rule["execErrState"] != "OK" and rule["noDataState"] != "OK"
    assert not rule.get("isPaused") and not rule.get("notification_settings")
    assert not rule.get("notificationSettings")


def labels(host, op, suffix):
    return f'instance="{host}.jhauschildt.com:9558",name="borgbackup-{op}-borg-{host}.{suffix}"'


def series(metric, label, values):
    return {"series": f'{metric}{{job="systemd",{label}}}', "values": values}


def case(uid, interval, inputs, checks):
    # The Grafana threshold fires only on nonzero samples; compare *all* output
    # samples so a missing normal series cannot accidentally prove recovery.
    expr = rules[uid]["data"][0]["model"]["expr"]
    return {
        "interval": interval,
        "input_series": inputs,
        "promql_expr_test": [
            {
                "expr": expr,
                "eval_time": time,
                "exp_samples": [
                    {"labels": "{" + label + "}", "value": value}
                    for label, value in expected.items()
                ],
            }
            for time, expected in checks
        ],
    }


hours = 3600
now = 40 * 24 * hours
# A 35-day gap between first weekends is valid. An old positive timestamp must
# not be hidden by restarts; a timer with zero history gets one full interval.
timers = {
    ("nmd", "job"): (now - 37 * hours, 1),
    ("nsf", "job"): (now - 24 * hours, 0),
    ("nmd", "check"): (now - 7 * 24 * hours, 0),
    ("nsf", "check"): (None, 1),
    ("nmd", "verify"): (now - 35 * 24 * hours, 0),
    ("nsf", "verify"): (now - 37 * 24 * hours, 1),
}
metric = "systemd_timer_last_trigger_seconds"
inputs, expected = [], {}
for (host, op), (stamp, value) in timers.items():
    label = labels(host, op, "timer")
    expected[label] = value
    if stamp is not None:
        inputs.append(series(metric, label, f"{stamp}+0x40"))
cases = [case("borg-timer-overdue", "1d", inputs, [("40d", expected)])]
zero = {labels(host, op, "timer"): 0 for host, op in timers}
cases += [
    case(
        "borg-timer-overdue",
        "1h",
        [series(metric, l, "0+0x865") for l in zero],
        [
            ("1h", zero),
            ("865h", dict.fromkeys(zero, 1)),
        ],
    ),
    case("borg-timer-overdue", "1m", [], [("1m", dict.fromkeys(zero, 1))]),
]

normal, failed = labels("nsf", "job", "service"), labels("nmd", "verify", "service")
unit = "systemd_unit_state"
inputs = [
    series(unit, l + ',type="service",state="failed"', values)
    for l, values in [
        (normal, "0+0x31"),
        (failed, "0 1 0+0x29"),
        (labels("nmd", "irrelevant", "service"), "1+0x31"),
    ]
]
cases.append(
    case(
        "borg-unit-failed",
        "1m",
        inputs,
        [
            ("5m", {failed: 1, normal: 0}),
            ("31m", {failed: 0, normal: 0}),
        ],
    )
)
with tempfile.TemporaryDirectory() as work:
    fixture = Path(work) / "cases.json"
    fixture.write_text(json.dumps({"tests": cases}))
    subprocess.run(["promtool", "test", "rules", str(fixture)], check=True)
