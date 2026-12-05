"""Assemble a private MCPB and exercise its actual native stdio server.

Usage: python3 Tools/verify_packaged_spotlight.py BUILT_BINARY NEW_OUTPUT_DIRECTORY
This does not install, upload, or register the package.
"""

import hashlib
import json
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


MANIFEST = Path(__file__).resolve().parents[1] / "packaging/spotlight/manifest.json"
ENTRY = "server/ApexAgentMCPServer"
SCOPE_FLAG = "--packaged-spotlight-root"


def archive_bytes(archive, name, contents, mode):
    info = ZipInfo(name)
    info.create_system = 3
    info.external_attr = (stat.S_IFREG | mode) << 16
    archive.writestr(info, contents, compress_type=ZIP_DEFLATED)


def request(request_id, method, params=None):
    message = {"jsonrpc": "2.0", "id": request_id, "method": method}
    if params is not None:
        message["params"] = params
    return message


def search(request_id, **arguments):
    return request(request_id, "tools/call", {
        "name": "search_spotlight",
        "arguments": {"query": "kMDItemFSName == 'Apex115SyntheticSearchReceipt.txt'", **arguments},
    })


def main(binary, output):
    output.mkdir(mode=0o700)
    archive = output / "apex-spotlight-local.mcpb"
    with ZipFile(archive, "x") as package:
        archive_bytes(package, "manifest.json", MANIFEST.read_bytes(), 0o644)
        archive_bytes(package, ENTRY, binary.read_bytes(), 0o755)
    checksum = hashlib.sha256(archive.read_bytes()).hexdigest()
    receipt = output / "archive.sha256"
    receipt.write_text(f"{checksum}  {archive.name}\n")

    with tempfile.TemporaryDirectory(prefix="apex115-mcpb-") as scratch:
        scratch = Path(scratch).resolve()
        install = scratch / "clean-unpack"
        install.mkdir(mode=0o700)
        assert hashlib.sha256(archive.read_bytes()).hexdigest() == receipt.read_text().split()[0]
        with ZipFile(archive) as package:
            assert package.namelist() == ["manifest.json", ENTRY]
            assert package.testzip() is None
            package.extractall(install)
            binary_mode = package.getinfo(ENTRY).external_attr >> 16
            assert stat.S_IMODE(binary_mode) == 0o755
            (install / ENTRY).chmod(stat.S_IMODE(binary_mode))
        manifest = json.loads((install / "manifest.json").read_text())
        root_config = manifest["user_config"]["search_root"]
        assert root_config["type"] == "directory" and root_config["required"] is True
        assert root_config["multiple"] is False and "default" not in root_config
        assert str(scratch) not in json.dumps(manifest)
        assert manifest["server"]["entry_point"] == ENTRY
        config = manifest["server"]["mcp_config"]
        assert config["command"] == "${__dirname}/" + ENTRY
        assert config["args"] == [SCOPE_FLAG, "${user_config.search_root}"]
        assert [tool["name"] for tool in manifest["tools"]] == ["search_spotlight"]

        root = scratch / "selected folder"
        inside = root / "valid subdirectory"
        sibling = scratch / "selected folder extra"
        outside = scratch / "other synthetic folder"
        for directory in (root, inside, sibling, outside):
            directory.mkdir(mode=0o700)
        inside_link = root / "local alias"
        inside_link.symlink_to(inside, target_is_directory=True)
        outside_link = root / "other alias"
        outside_link.symlink_to(outside, target_is_directory=True)
        nondirectory = root / "a synthetic file"
        nondirectory.write_text("not a directory")

        executable = config["command"].replace("${__dirname}", str(install), 1)
        args = [argument.replace("${user_config.search_root}", str(root), 1) for argument in config["args"]]
        sandbox = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)", executable]
        profile = {"HOME": str(scratch), "PATH": "/usr/bin:/bin", "TMPDIR": str(scratch)}

        def invoke(arguments, messages):
            return subprocess.run(
                [*sandbox, *arguments], input="".join(json.dumps(message) + "\n" for message in messages),
                text=True, cwd=install, env=profile, capture_output=True, timeout=30,
            )

        for invalid in ([SCOPE_FLAG], [SCOPE_FLAG, ""], [SCOPE_FLAG, "/"],
                        [SCOPE_FLAG, "relative"], [SCOPE_FLAG, str(nondirectory)],
                        [SCOPE_FLAG, str(root / "not present")]):
            rejected = invoke(invalid, [request(1, "ping")])
            assert rejected.returncode == 78 and not rejected.stdout, rejected.returncode
            assert "requires one existing absolute directory" in rejected.stderr
            assert str(scratch) not in rejected.stderr
        print("PASS: six missing, invalid, or too-broad startup scopes fail closed.")

        messages = [
            request(1, "initialize", {
                "protocolVersion": "2024-11-05", "capabilities": {},
                "clientInfo": {"name": "private-package-verifier", "version": "1"},
            }),
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            request(2, "tools/list"),
            search(3),
            search(4, directory=str(inside)),
            search(5, directory=str(inside_link)),
            search(6, directory=str(sibling)),
            search(7, directory=str(outside)),
            search(8, directory=str(outside_link)),
            search(9, directory=""),
            search(10, directory=None),
            search(11, directory=str(nondirectory)),
            search(12, directory="relative"),
        ]
        run = invoke(args, messages)
        run.check_returncode()
        assert not run.stderr
        replies = [json.loads(line) for line in run.stdout.splitlines()]
        assert [reply["id"] for reply in replies] == list(range(1, 13))
        assert all(reply["jsonrpc"] == "2.0" for reply in replies)
        assert replies[0]["result"]["protocolVersion"] == "2024-11-05"
        tools = replies[1]["result"]["tools"]
        assert [tool["name"] for tool in tools] == ["search_spotlight"]
        assert tools[0]["inputSchema"]["properties"]["directory"]["type"] == "string"
        for reply in replies[2:5]:
            assert reply["result"]["isError"] is False, reply
            assert reply["result"]["content"] == [{"type": "text", "text": "No Spotlight matches found."}]
        for reply in replies[5:]:
            assert reply["result"]["isError"] is True, reply
            assert reply["result"]["content"] == [{
                "type": "text", "text": "Search directory is invalid or outside the configured directory.",
            }]
        assert str(scratch) not in run.stdout
        print("PASS: clean-unpacked MCP handshake/catalog and three successful real scoped Spotlight lookups.")
        print("PASS: seven disallowed scopes rejected, including sibling, outside, and an outside alias.")
    print("PASS: archive checksum, archive permissions, and manifest directory picker; no install or upload.")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    main(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve())
