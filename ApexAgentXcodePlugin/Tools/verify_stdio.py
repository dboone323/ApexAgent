"""Drive the actual compiled Xcode plugin through MCP stdio.

Run with: python3 Tools/verify_stdio.py /path/to/ApexAgentMCPServer
"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


BINARY = Path(sys.argv.pop(1)).resolve(strict=True)
PLUGIN = Path(__file__).resolve().parents[1]


def request(request_id, method, params=None):
    message = {"id": request_id, "jsonrpc": "2.0", "method": method}
    if params is not None:
        message["params"] = params
    return message


class MCPStdioTests(unittest.TestCase):
    def test_manifest_only_registers_supported_skill(self):
        manifest = json.loads((PLUGIN / "plugin.json").read_text())
        self.assertEqual(
            manifest["mcpServers"]["apexagent"]["args"][-1], BINARY.name
        )
        self.assertEqual(
            manifest["skills"],
            [{"name": "index-notes", "path": "skills/index-notes.md"}],
        )
        self.assertTrue((PLUGIN / manifest["skills"][0]["path"]).is_file())

    def test_handshake_catalog_unavailable_calls_and_real_spotlight(self):
        with tempfile.TemporaryDirectory(prefix="apex-mcp-stdio-") as folder:
            # An isolated, empty directory makes index population irrelevant.
            query = "kMDItemFSName == 'ApexAgentMCPStdioVerification.txt'"
            system = subprocess.run(
                ["/usr/bin/mdfind", "-onlyin", folder, query],
                capture_output=True, text=True, timeout=15, check=True,
            )
            self.assertEqual(system.stdout, "")
            messages = [
                request(1, "initialize", {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {},
                    "clientInfo": {"name": "stdio-verification", "version": "1"},
                }),
                {"jsonrpc": "2.0", "method": "notifications/initialized"},
                request(2, "tools/list"),
                request(3, "tools/call", {
                    "name": "run_agent_task", "arguments": {"task": "No execution"},
                }),
                request(4, "tools/call", {
                    "name": "ask_apex_agent", "arguments": {"question": "No execution?"},
                }),
                request(5, "tools/call", {
                    "name": "search_spotlight", "arguments": {"query": " "},
                }),
                request(6, "tools/call", {
                    "name": "search_spotlight",
                    "arguments": {"query": query, "directory": folder},
                }),
            ]
            result = subprocess.run(
                [BINARY], input="".join(json.dumps(m) + "\n" for m in messages),
                capture_output=True, text=True, timeout=20, check=True,
            )
        responses = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual([msg["id"] for msg in responses], list(range(1, 7)))
        self.assertTrue(all(msg["jsonrpc"] == "2.0" for msg in responses))
        init, catalog, task, question, blank, spotlight = responses
        self.assertEqual(init["result"]["protocolVersion"], "2024-11-05")
        self.assertIn("tools", init["result"]["capabilities"])
        self.assertEqual(
            [tool["name"] for tool in catalog["result"]["tools"]],
            ["search_spotlight"],
        )
        for rejected, name in [(task, "run_agent_task"), (question, "ask_apex_agent")]:
            self.assertNotIn("result", rejected)
            self.assertEqual(rejected["error"]["code"], -32602)
            self.assertIn(name, rejected["error"]["message"])
        self.assertIs(blank["result"]["isError"], True)
        self.assertIs(spotlight["result"]["isError"], False)
        self.assertEqual(
            spotlight["result"]["content"],
            [{"type": "text", "text": f"No Spotlight matches found for query '{query}'."}],
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
