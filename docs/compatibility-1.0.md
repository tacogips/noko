# JSON output compatibility for 1.0

Commands that previously printed bare JSON lists now use named objects. In particular, `noko workflow versions --output json` returns `{"snapshots": [...]}`; scripts consuming the former bare array should read `snapshots` instead.

Other list outputs use their command-specific keys: workflow list uses `workflows`, instance list uses `instances`, session and loop list use `sessions`, package list uses `packages`, board list uses `items`, sandbox container list uses `containers`, mesh peer list uses `peers`, and plugin search uses `plugins`. Workflow definition history uses an object containing `versions` and `current`. Consumers should select the named field instead of assuming the top-level value is an array.

Event list uses `{"events": [...]}`, event replies uses `{"replies": [...]}`, and event schedules list uses `{"schedules": [...]}`. Session run includes `session.sessionId` alongside the top-level `sessionId`.

`noko session resume` and `noko session continue` on a completed session execute nothing and report it: `--output json` returns `type: "resume_result"` with `status: "completed"` and `exitCode: 0`. `continue` with `--message-json` or `--message-file` on a completed session does not store the input; it returns `accepted: false` with a diagnostic and exits 1.

`noko session resume` on a cancelled session executes nothing: it returns `status: "cancelled"` with `accepted: false` and exits 1.

A local fanout branch step that was running when its process stopped is not repeated automatically (Riela re-runs it). Resume refuses with `INTERRUPTED_STEP_UNKNOWN_EFFECT`; pass `--acknowledge-interrupted <execution-id>` (repeatable) to run the named step again, or `--cancel-interrupted` to end the run as cancelled. GraphQL offers the same through `resumeSession` `options.acknowledgeInterruptedExecutions` and `stopSession`, which also cancels a claimed run that no process is driving.

An empty `noko package list`, including a scope that never installed anything, returns `{"command":"list","dryRun":false,"message":"no packages found","packages":[],"scope":"package"}` (`scope` is `workflow package` for `noko workflow package list`).

In `noko plugin exec` and `noko plugin action`, every argument after the first `--`, including `--help` and `-h`, goes to the plugin.
