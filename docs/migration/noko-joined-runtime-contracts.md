# Joined command and session report contract

Design for `8560d038`. Independent Neon approval precedes implementation.

## Command ownership

Each accepted spelling retains its owner, argument slice, priority and refusal behavior. A claimed malformed request stops with that owner. Preserve the ordered 149 operations and 37 groups, including topic policy syntax. Add no registry ordinal for GC.

In `odin/cmd/noko/main.odin` retain both `graphql` and `gql` checks for `session-health` and `session-progress` before general GraphQL. Keep session routing and both loop branches. For `loop`, `loopcli.routed(args[2:])` selects `loop_main` for status, evidence, gates, list, history, stats and standalone family help. Only baseline, findings and regress select `loopbaselinecli.process_main(args[2:])`. Preserve all remaining routes, serve refusals and final `aicli.process_main(args)` fallback. Include the separate read-only branch before worker dispatch.

```odin
if len(args) >= 2 && args[1] == "gc" {
    os.exit(gc_main(args[2:]))
}
```

In `service_serve.odin`, keep `SERVICE_RESERVED` strictly sorted within `sm.MAX_LIST`. The indexed admission list is a subset of the central list. Keep the latter including quota and loop, inserting gc between events and gmail. Cover every direct and registered word.

## Admission checks

Add Darwin cases in `odin/cmd/noko/merged_admission_test.odin` using public package APIs and private fixtures. Keep every existing test name and assertion.

* The fixture and case helpers in `registration_join_test.odin` are file-private and that file stays unchanged. Declare file-local fixture and case helpers in `merged_admission_test.odin` over a private on-disk service root with a resolved temporary base and full cleanup. Each case calls `local.open_root` and `sm.load`. A loadable set takes its package pin from `sm.source_digest_of`, then calls `sm.close_loaded`. Compare `sm.open_service(local.fs(&opened), .Darwin, SERVICE_RESERVED[:])` with `service_serve_load`. Release successful results with `sm.close_service` and the root with `local.close_root`. For gc and loop as commands or aliases require `.Compile`, `.Reserved_Alias` and `"compile"`. As workflow names require `.Duplicate`, `.None` and `"source"`. A pinned collect/gather/tidy control must load and close.
* Check linked CLI family help and fallback separately from direct calls. Require `gc_main` on `--scope project --working-dir DIR --output yaml` to return usage exit 2 before storage access, with empty stdout and unchanged fixture contents. Check `loopcli.routed` accepts `status --root DIR --run 1 --output yaml` and declines baseline and unknown verbs. Pass that status tail to `loopcli.dispatch` with production host checks and a counting source. Require code 2, `DIAG_USAGE`, zero output bytes and zero callbacks. A valid request with injected open failure must reach open once and return code 1. Do not reproduce the router in tests.

## Confirmed session reads

In `odin/runhost/session_report_darwin_test.odin` retain both indexed sequences in full. Share only identical declarations. Check committed prefixes through `seq_commit` and `seq_rows`. Only Dispatch adds an execution, in dispatch order. Complete settles its own attempt. Prompt_Reject leaves a failed row through cancellation. Prompt_Retry supersedes the parent without adding a row until fresh dispatch. Preserve the forged-key refusal and successful retry. On unmonitored v2 runs Loss then Reconcile changes the session from running to failed while the attempt remains running, neither completed nor replaced.

For monitored logs, `report_observe` must feed `observe_progress` every revision and `events_join_observe` every record before status handling. Check actual `session logs` output through `report_collect`, `report_events_read`, `report_project` and `report_confirm`. Join only validated stored companions by ticket and attempt, retaining bounded ordered event classes. Check replacement, prompt repair and ordinary progress for cross-attempt leakage. In particular `events_join_entry` closes on Complete and Replace_Reserve only. Verify prompt evidence binding before assuming equivalent closure. Plain or time-only entries supply no events. Missing or corrupt required companions and same-revision chain drift must prevent publication. Keep stale, damage, allocation and descriptor checks and release every owner with `session_report_release`.

## Handoff

Only a demonstrated compile or behavior issue permits edits to `session_report_darwin.odin` or `service_serve_test.odin`. Report other defects separately. Preserve all 2008 input paths, pins, tasks and independent controls. After implementation run `mise exec -- odin check odin/cmd/noko -thread-count:1 -vet -no-entry-point` before handoff.

Verification owns inventory and source comparisons, Lean proofs, Quint checks, production replay, offline CLI and stored-reader fixtures, failure controls, memory checks and both none and speed builds. Confirm the new tests actually ran beyond the named reservation filter. Record final exits and complete log paths. Neon reviews the whole candidate for omissions, correctness, unexplained constants and readability. These checks establish bounded integration evidence only.
