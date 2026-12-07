# Portable zero-spend macOS gate

Run on an idle Apple-silicon Mac with Xcode selected, Python 3, the project's
clean, pinned SwiftPM checkouts, and a previously populated offline npm cache
for the real MCP filesystem server. No setup or download is performed.
Choose a new run name, an absolute **shared** lock path (all gate invocations
must use the same lock), and an existing warm Xcode Derived Data directory.

Provide a JSON manifest containing `tree` (the Git index tree ID) and
`case_ids` (the complete, independently enumerated XCTest case IDs, as
`test://` URLs, for the unchanged canonical unit plan). Keep it with the
enumeration evidence. Do not make the expected roster from this run's
partitions or change the roster to make a run pass. The checkout must match
the admitted index, with no unstaged or untracked source changes.

```sh
Tools/scripts/run-zero-spend-macos-gate.sh unique-run-name \
  /absolute/shared/gate.lock.d /absolute/warm-derived-data \
  /absolute/npx-cache "$(git write-tree)" /absolute/canonical-roster.json
```

Add `--preflight-only` to check real pinned caches, the admitted tree, disk,
the shared gate lock and the ordinary sandbox without building or testing.
Preflight success is not a gate result.

The full runner lints and builds the unchanged canonical unit plan. Ordinary
cases use the Apple on-device override, a credential-scrubbed process
environment and a loopback-only sandbox blocking pre-existing TCP listeners.
The native Seatbelt tests run in a separate unconfined parent so the actual
child profiles can be applied. Only two unkeyed, read-only public tests run
outside the ordinary sandbox, in an isolated test home: DuckDuckGo search
and the MCP Registry page probe. No credentials, paid inference fallback, or
host network-setting changes are part of the runner. This is not a
host-wide offline boundary or proof about arbitrary future tests.

The runner verifies all three partitions against the independent roster and
merges them into the canonical unit result, retaining coverage and the
original partition bundles. It then runs the native GitHub settings UI check
in a synthetic Space without signing into GitHub or calling a model. It uses
Xcode’s native launcher with a scrubbed environment: the outer unit sandbox
prevents that runner from loading the platform XCTest framework. If macOS
does not authorize UI automation, the gate fails rather than silently
dropping the check. Logs, diagnostics, and bundles stay under
`runs/<run-name>/`. A final `full.log.done` contains the process exit and UTC
completion time; verify the actual logs and result bundles before publishing.
