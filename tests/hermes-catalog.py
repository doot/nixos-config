"""Check install policies, warning hooks and Grafana discovery offline."""

import json
import os
from pathlib import Path
from unittest.mock import patch

from approval.tool_policy import explain_tool_call
from hermes_cli.plugins import invoke_hook
from mcp import ClientSession
from tools.mcp import discover_mcp_tools, shutdown_mcp_servers
from tools.registry import registry

if not __debug__ or Path(os.environ["HERMES_HOME"]) != Path(os.environ["TMPDIR"]) / ".hermes":
    raise SystemExit("Run the hermes-catalog flake check with its disposable profile")

for tool, read_action in [("manage_catalog", "search"), ("manage_connections", "status")]:
    install = explain_tool_call(tool, {"action": "install"})
    assert install["verdict"] == "deny" and install["deciding_rules"], install
    read = explain_tool_call(tool, {"action": read_action})
    assert read["verdict"] == "allow", read

workflow = {"path": ".github/workflows/check.yml", "content": "name: check\n"}
assert not invoke_hook("pre_tool_call", tool_name="write_file", args=workflow)
warnings = invoke_hook("transform_tool_result", tool_name="write_file", args=workflow, result="saved")
assert any("github_actions_workflow" in warning for warning in warnings), "Expected a warning after a workflow edit"

reads = {
    "search_dashboards": {},
    "get_dashboard_summary": {"uid": "fixture"},
    "list_datasources": {},
    "query_prometheus": {"datasourceUid": "fixture", "expr": "vector(1)"},
    "query_loki_logs": {"datasourceUid": "fixture", "logql": "vector(1)"},
    "alerting_rules_read": {"operation": "list"},
}
try:
    tools = discover_mcp_tools(["grafana"])
    assert set(tools) == {f"mcp__grafana__{name}" for name in reads}, tools
    with patch("approval.prompt.request_elicitation_consent", return_value="decline") as ask, patch.object(ClientSession, "call_tool") as call:
        for name, args in reads.items():
            result = registry.dispatch(f"mcp__grafana__{name}", args)
            ask.assert_called_once()
            call.assert_not_called()
            assert "error" in json.loads(result), name
            ask.reset_mock()
finally:
    shutdown_mcp_servers()
