# Native model behavior gate

This opt-in gate exercises the installed Apple on-device model, the current production
`AgentSystemPrompt.default`, and the shipped Xcode `index-notes` skill. It does not
test other providers, custom prompts/skills, every production session configuration,
or live app UI. It is a behavior check, not a test double or a trace replay.

The synthetic data and expected answers are in
`ApexAgentTests/Fixtures/native-behavior-v1.json`; bump its schema when changing the case
shape. Keep the outcomes meaningful when changing production defaults. The skill case
passes the exact source already registered in the Xcode plugin through ApexAgent's
progressive content loader and invocation, without executing a script. The local
native session receives that content and chooses among three factual options using a
constrained native schema, so differences in prose formatting do not change scoring.
The expected option is never supplied to the model.
There is no view into user skills, production traces, or credential data and no fallback.
Build from and run in the same checkout so the fixture and compiled prompt are from
the same source revision. Use a fresh output path and retain the result bundle and log.

Run this on an Apple Silicon Mac with Xcode 27 and already installed Apple Intelligence
assets, using the same single Mac gate slot as other project test commands. Build the
canonical ApexAgent UnitTests test plan for testing, then supply its `.xctestrun`:

    /bin/bash Tools/scripts/verify-native-behavior.sh /path/to/ApexAgent-UnitTests.xctestrun runs/native-behavior.NEW

The command requires one selected XCTest case verifying both fixture samples, with zero
failed, expected-failed, or skipped tests. It writes machine-readable `result.json`
and returns 0 for pass, 69 for explicitly unavailable native model, and nonzero for
failure, empty/filtered results, or missing evidence. At exit, it atomically publishes
`native-behavior.log.done` with the final exit code on the first line and the UTC
completion timestamp on the second. Successful Xcode execution alone does not pass. The canonical app test plan
reports a named opt-out skip unless the separate lane is explicitly requested.

Re-run after changes to the native model/runtime, `AgentSystemPrompt.default`, the
shipped `index-notes` skill, or progressive skill disclosure. Confirm the exact change
head and do not accept a pass from a different worktree. This lane does not install
assets or replace the full project gate.
