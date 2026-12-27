#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
check_dir=$(mktemp -d /tmp/palvia-mcp-check.XXXXXX)
trap 'rm -rf "$check_dir"' EXIT
# Compile the actual production declarations, excluding their SwiftData containers.
python3 - "$check_dir/Models.swift" <<'PY'
from pathlib import Path
import sys
chat = Path('Palvia/Services/LLM/ChatMessage.swift').read_text()
server = Path('Palvia/Models/MCPServer.swift').read_text()
Path(sys.argv[1]).write_text('import Foundation\n' + chat[chat.index('struct JSONSchema:'):chat.index('// MARK: - Response types')] + server[server.index('struct MCPTool:'):])
PY
swiftc -parse-as-library -module-cache-path /tmp/palvia-auth-module-cache \
  Palvia/Services/MCP/MCPClient.swift \
  "$check_dir/Models.swift" scripts/check_mcp_discovery.swift -o "$check_dir/check"
"$check_dir/check"
