#!/bin/bash
# mcp.sh <port> <tool> <json-args>
curl -s -X POST "http://localhost:$1/tidewave/mcp" -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"$2\",\"arguments\":$3}}" | python3 -c 'import sys,json; r=json.load(sys.stdin); print("\n".join(c.get("text","") for c in r.get("result",{}).get("content",[])) or r)'
