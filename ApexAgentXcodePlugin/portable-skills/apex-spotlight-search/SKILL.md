---
name: apex-spotlight-search
description: Find indexed files in a user-selected local directory using ApexAgent's Spotlight MCP tool. Use when the user asks to find local files by name or indexed metadata.
---

# Apex Spotlight search

Use the ApexAgent MCP tool `search_spotlight` for a read-only lookup. It searches the local Spotlight index; it does not open files, delegate tasks, or run a model on file contents.

1. Use the directory explicitly selected by the user. If no directory is clear, ask for it rather than searching the whole Mac.
2. Call `search_spotlight` with the search term in `query` and the selected directory in `directory`. Keep the scope on that directory even if no results are returned.
3. Report matching paths relevant to the request. Distinguish a successful empty result from a tool error; an empty result does not establish that the file is absent from the file system.
4. If the ApexAgent tool is not available, say so. Do not switch to another provider, upload files, or substitute an unscoped search.

Satisfy only the lookup the user requested. Do not open, move, edit, delete, or share matching files as part of this skill.
