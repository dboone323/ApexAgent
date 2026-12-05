# Private Spotlight package verification

The MCPB manifest requests one directory with no default and passes it as
`--packaged-spotlight-root`. The legacy Xcode plugin invocation is unchanged.
In packaged mode a lookup defaults to the selected root; the optional
`directory` argument may only narrow the scope. Paths must be existing absolute
directories, and symlinks are resolved before containment checks. The server
filters returned paths to canonical locations inside the effective directory.
This is a search-scope check, not an operating-system sandbox.

From `ApexAgentXcodePlugin`, build the actual native executable and run the
private assembly and clean-unpack verifier:

```sh
swift build -c release -Xswiftc -warnings-as-errors
python3 Tools/verify_packaged_spotlight.py .build/release/ApexAgentMCPServer /path/to/new-local-output-directory
```

The verifier runs the clean-unpacked binary over MCP stdio, using only local
synthetic directories and actual Spotlight queries. No client installation,
publication, or registry submission occurs. The manifest contains no local
folder values.
