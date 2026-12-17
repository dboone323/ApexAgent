# Local lifecycle hooks
Open **Settings → Lifecycle Hooks**. The completion hook can record all executed tool completions, only failures, or nothing. It starts off each app session and records only a count and the latest outcome. It does not store prompts, arguments, results, file paths, or credentials and never starts another tool. Calls refused before their body starts are not counted. Only execution paths using the existing tool logging lifecycle are covered in this slice.

The independent **Before tool execution** rule counts actual tool body entries. Calls rejected before the body do not count; body entries count even if the body later fails. Toggling the rule clears its count. It records no input and never changes whether a tool runs.

Changing the completion mode clears completion receipts and drops pending receipts from the old mode. Closing Settings does not turn it off, and relaunch clears it. There is no run-complete hook; custom script hooks cover after_tool and after_file_edit only (below).

**After local file edits** independently counts successful atomic writes and patches made by the native file tools after content readback. It is off by default, records only a session count, and does not include append, guest/VM operations, or manual edits. Toggling clears the count; an edit from a previous enabled period cannot update it.

## Custom script hooks (first slice)

`hooks.json` in Application Support (default: `~/Library/Application Support/ApexAgent/hooks.json`) can run user scripts after tool completion and after local file edits. Each hook has an `event` (`after_tool` or `after_file_edit`), an executable `scriptPath`, a `timeoutSeconds`, a `failurePolicy` (`warn` or `fail_run`), and an `enabled` flag.

The script receives exactly two argv values: the event name and the tool name. It does not receive paths, file contents, prompts, or secrets, and there is no shell interpolation. A script is killed when it exceeds its timeout and is reported as a timeout. `warn` logs the failure and continues the operation; `fail_run` returns a failure for the operation.

```json
{
  "version": 1,
  "hooks": [
    {
      "id": "8F3A1C2E-4B5D-4E6F-8A9B-0C1D2E3F4A5B",
      "event": "after_file_edit",
      "scriptPath": "/Users/you/bin/notify-edit.sh",
      "timeoutSeconds": 5,
      "failurePolicy": "warn",
      "enabled": true
    }
  ]
}
```

There is no run-complete hook yet, and custom hooks do not change the built-in observation counters.
