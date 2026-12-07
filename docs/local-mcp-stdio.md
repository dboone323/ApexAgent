# Local ApexAgent MCP server
Open **Settings → Local MCP Server** to verify the installed app’s stdio connection. The check launches its native executable, performs the MCP handshake, lists the public capability resource, reads it, and exits.

For a local client, set the executable to the path shown in Settings and the argument to `--mcp-stdio` (no shell wrapper, token, or port). The server speaks the newline-delimited MCP `2024-11-05` handshake and advertises just `apexagent://public/capabilities`. It has no tools; it never opens user data or loads the GUI, and closing stdin ends it. Stateless-only clients are not supported by this first slice.

This is a local, static public resource, not the signed LAN A2A Agent Card. It does not expose Spaces, agents, tasks, files, or chats, and does not start a listener or install anything in another app.
