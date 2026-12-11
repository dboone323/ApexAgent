# Local lifecycle hooks
Open **Settings → Lifecycle Hooks**. The completion hook can record all executed tool completions, only failures, or nothing. It starts off each app session and records only a count and the latest outcome. It does not store prompts, arguments, results, file paths, or credentials and never starts another tool. Calls refused before their body starts are not counted. Only execution paths using the existing tool logging lifecycle are covered in this slice.

The independent **Before tool execution** rule counts actual tool body entries. Calls rejected before the body do not count; body entries count even if the body later fails. Toggling the rule clears its count. It records no input and never changes whether a tool runs.

Changing the completion mode clears completion receipts and drops pending receipts from the old mode. Closing Settings does not turn it off, and relaunch clears it. There is no custom code execution or run-complete hook.

**After local file edits** independently counts successful atomic writes and patches made by the native file tools after content readback. It is off by default, records only a session count, and does not include append, guest/VM operations, or manual edits. Toggling clears the count; an edit from a previous enabled period cannot update it.
