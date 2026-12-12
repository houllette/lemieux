"""A static, read-only MCP fixture. No model-supplied code or file paths."""

import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    records = {row["name"]: row for row in json.load(source)}

schema = {"type": "object", "properties": {}, "additionalProperties": False}
if len(records) > 12:
    # A larger service directory with the same optional read context per
    # endpoint, exceeding the default 40 kB auto-discovery threshold.
    schema["properties"] = {
        "scope": {"type": "string", "description": "Optional organization slug. Leave unset to use the active organization for the current viewer."},
        "environment": {"type": "string", "enum": ["production", "staging", "test"], "description": "Environment to query. Defaults to production."},
        "include_metadata": {"type": "boolean", "description": "Request creation and update timestamps alongside the returned identifier. Defaults to false."},
        "revision": {"type": "string", "description": "Optional catalog revision date in YYYY-MM-DD format. Omit to query the current catalog."},
    }

for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    method = request["method"]
    if method == "server/discover":
        result = {
            "supportedVersions": ["2026-07-28"],
            "capabilities": {"tools": {}},
            "_meta": {"io.modelcontextprotocol/serverInfo": {"name": "ops", "version": "1.0.0"}},
        }
    elif method == "tools/list":
        result = {"tools": [
            {
                "name": item["name"], "description": item["description"],
                "inputSchema": schema,
                "annotations": {"readOnlyHint": True},
            }
            for item in records.values()
        ]}
    elif method == "tools/call" and request["params"].get("name") in records:
        value = records[request["params"]["name"]]["value"]
        result = {"content": [{"type": "text", "text": value}]}
    else:
        result = {"isError": True, "content": [{"type": "text", "text": "Unknown operation."}]}
    result["resultType"] = "complete"
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
