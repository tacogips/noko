# Explicit JSON for a local named run

Design for increment 1 of gap-native-integration142 against
`2b5d3cf7f1a4265728275dfdfcf21478683d9f41`. Source comparison only.
The separate user grant preflight defect remains open. No change to reservation,
execution, storage formats, grant policy, or the authority of existing readers.

**Invariant.** One parsed request can start at most one named run. Only the
process that made that start may deliver its explicit reply, once, after
confirmation and cleanup. Both IDs identify that run. Both output fields
represent the same approved terminal value. A delivery failure cannot change
the committed outcome, request another start or spend another number.

## Comparison and compatibility decisions

Read with `git show a5e62e1aa6e2420f1a24de437dcba95ebf516340:<path>`.

* `src/commands/workflow.rs:24–26` delegates to run. In
  `src/commands/run/execute.rs`, `output` scans executions backwards for
  accepted output, defaulting to null. Lines 660–739 distinguish rejection
  or missing snapshot from a returned snapshot, sort all objects and print
  the envelope before final exit. Host grants are conditional. Remote execution
  branches earlier. `final_status` and `src/cli/exit.rs` distinguish success 0,
  failure 1, usage 2, loop gate 3 and suspended handover 5. Timeout prints
  timed_out and fails with 1. A classified rejection can print error_class
  on stderr. Never derive such a class by scanning local private error text.
* `tests/integration/cli_canonical_plugin.rs:7–34` requires completed and
  an object containing numeric 42. `tests/integration/cli_run_fanout_change_tracking.rs:128–153`
  appends mock options after JSON. These establish spelling, ordering and type.
  They confer no plugin, scenario, fanout, provider or host grant rights.
* Today `odin/directrun/args.odin:119–149,308–340,433–548` treats output
  as remote-only. `odin/cmd/noko/main.odin:571–614,769–770` sends the
  ordinary workflow spelling to planhost, where `odin/flowrun/decide.odin:112–152`
  requires the file last. The successful default named report has id and
  references, as in `tests/run_defaults/cli_check.py:154–161,811–836`.
  Neither parsing that report nor printing a sink hash implements this contract.

The native equivalent of accepted output is the **verified final sink only**,
following [single-node execution](noko-single-node-execution.md). There is
no general typed accepted-output history here. Keep intermediate successes
private even on later failure. Keep native exits, local start notices on stderr
and the existing summary vocabulary. Do not add hostGrants, raw reports,
progress frames, journal fields or Rust-only states. This restores the named
projection for the supported local results below. It does not establish
general Rust execution parity.

## 1. Admit exactly one presentation choice

Keep the pure directrun scanner and existing signatures. Add
`Run_Reply :: enum u8 {Default, Named_JSON}` and `reply: Run_Reply` to
`Run_Options`. Default has no disclosure authority. For the workflow branch
add `parse_named_alias :: proc(args: []string) -> (Run_Options, Refusal, bool)`.
The bool means claimed, including malformed output requests. All strings
borrow argv for the call. Share the scan and finish logic with `parse_run`.

1. Keep sole help, option arities, attached values, duplicate detection,
   conflict precedence and the submit path intact. Record a real option
   named exactly `--output` (including `--output=...`) at an option boundary.
   Do not substring-match argv, rescan an attached value or strip words before
   parsing. Keep the existing remote-only missing-value handling during scan.
   Track a **separate** first unsupported label for local named admission
   excluding only Output, including refused prefixes. Do not erase later
   unsupported options or alter legacy_unsupported used by submit_admission.
   Keep the current SUBMIT_ROUTE branch first on top-level run, including
   incomplete selectors, stdin, profile/endpoint conflicts and its exact JSON
   validation. Output alone never selects submit.
2. After route selection allow one explicit value exactly `json` only on
   .Named. Require the existing single names_workflow operand (valid ID,
   no slash or .json suffix). Accept split and attached forms in option
   positions before or after the ID. Missing, empty, duplicate even identical,
   jsonl, text, wrong case, extra positional, unknown and mixed invalid options
   exit 2 before input IO. Preserve file, durable, explicit snapshot and
   workflow-call refusals, including the old unsupported label. Set Named_JSON
   only on full success. Never add Output to delegated_tail, launch values,
   grant fingerprints, request identity or MAX_DELEGATED.
3. In main after leading --store including media and snapshot, and after
   workflowhttp.claims, immediately before standalone phcli.run_main, select
   the alias only for explicit output. A scan error before reaching output
   must either reject directly or stay with the unchanged standalone syntax
   refusal, never start. Without output leave the original tail untouched,
   including help, flags before FILE and extensionless FILE equal to an ID.
   A claimed alias accepts only a successful .Named Named_JSON parse. Refuse
   .Submit and every other route with 2 before reading stdin or opening a
   profile. No new remote alias. Share a parsed named helper in
   direct_run_darwin.odin that builds the bounded delegated tail and calls
   named_run_main once. Keep run_retention_exit once at the outer dispatch.
   No probing for files, retry on lookup failure or fallthrough to an agent.
   Keep platform refusals. Document the two forms and supported sinks in
   RUN_HELP_TEXT and named usage documentation. Preserve standalone help bytes.

Both spellings retain --variables JSON or @FILE, --variables-file, repeatable
--var and --allow-dependency with existing precedence and limits, --max-steps,
--timeout-ms or --deadline-ms and exactly the existing --authorize-launch
--claude PATH --workdir DIR --home DIR [--model NAME] rules. Keep standalone
provider/profile options, effective-only controls, removed options and
unported families outside named execution. Keep all other routes' options.
Do not introduce another parser for grants, infer authorization from JSON,
or repair the user provisional request here.

## 2. Define which value may leave the process

Use [catalog durability](noko-catalog-durable.md),
[package visibility](package-visible-workflows.md) and
[the literal export boundary](catalogoutput.md). In default_run_darwin.odin
keep variable loading, .Auto visibility, unique visible owner before active
filter, tombstones, dependency and input checks, exact user selection or
verified package observation, model and launch checks. Reuse the same
preflight plan while it is alive. In package_named_run_darwin.odin keep
root separation, catalog then package guards then runstore, collision and
absence checks, full reacquisition, revalidation immediately before create
and release before receipt or dispatch. Keep final named_request, grant
preflight in execute_run, adapter policy and all stale/crash paths. A package
coordinate never authorizes export or explicit catalog launch.

The new permission is limited to returning a public computation result to
the local initiating caller on explicit request. A string can be sensitive.
In `odin/flowplan/graph.odin:394–400` retain one private boolean on Graph_Node
for a literal whose merged text token itself is .Text, set before resolved_text.
A parameter reference, even with a default or equal bytes, is false. Expose
only `authored_literal :: proc(p: ^Plan, i: Node_Index) -> bool` with checked
backing, index and kind. No changes to tags, hashes, limits, source syntax,
inspection data, scheduler projection or plan ownership. Test inherited and
overridden nodes. Use the existing summary, step, edge, node and literal
accessors. Never infer provenance from byte equality alone.

Define the following closed result shapes for this increment.

* A successful ordinary Finish literal with authored text returns that exact
  UTF-8 string, including JSON-looking text. Preserve valid_text in
  flowplan/bindings.odin:63–66 (1–4096 bytes, nonblank, no NUL). Earlier work, including
  a granted agent before a static final literal, cannot supply its bytes.
* Use the built-in pass convention in `odin/noderun/plan.odin:249–270` and
  `render.odin:43–65`. Exactly two ordinary steps, one unconditional Local
  edge from authored entry literal to incoming Finish pass, no wave, branch,
  question, recovery substitution or other producer. This shape declares an
  object result for this presentation. Require a single strict JSON object,
  including non-string members, decoded from the **committed pass bytes**.
  No JSON guessing on arbitrary text. Arrays, numbers, booleans and null
  inside objects remain typed. A bare scalar, array or malformed object in
  this pass contract refuses, with no retry as text. General pass and
  arbitrary top-level JSON values need a separate typed producer contract.
* A fail step can settle without a value. For explicit mode refuse a plan
  with any other potential successful Finish before reserve, including agent
  sinks, parameter literals, forwarded private data and joins. Apply the same
  rule to both owners. Validate the pass shape and object syntax on the
  admitted seed too, solely for early refusal. Perform this after existing
  admission checks and before spending a number, caching only a verdict while
  finishing selections and checking close. No new execution capability.
  Preserve missing-grant refusal before reporting an unsupported sink.
  Keep local_caps and admit_catalog_source unchanged. No run_caps expansion,
  Data, native, plugin, command, service, profile or workflow-call workaround.

Share the shape check between preflight and confirmation in runhost as
`named_sink :: proc(p: ^fpl.Plan, i: fpl.Step_Index) -> (Named_Value, bool)`.
Visit every non-worker Finish with checked indices. Return Text or Object
for the two shapes above, Absent for Fail only, Invalid and false otherwise.
An accessor failure always refuses. For Object, summary.entry identifies
the seed. Never cache its text across release. On success require the
decisive step to pass this check again with Text or Object. On a confirmed
failure use Absent regardless of the step that stopped. As in
`runstate/transition.odin:67–90,144–172`, literal and pass are reconstructed
by replay and checked against closure references. Neither requires a loose
result file. Keep all trace checks for any earlier recorded steps.

## 3. Confirm one fresh image and deliver one line

Use these new synchronous Darwin boundaries. Keep other catalog_main callers
and public root_result_export, root_result_export_confirmed and session result
unchanged. No generic catalog read switch or public receipt-to-content API.

```odin
// runhost
Named_Value :: enum u8 {Invalid, Absent, Text, Object}
Named_Status :: enum u8 {Invalid, Completed, Failed, Cancelled, Timed_Out}
Named_Write :: #type proc(ctx: rawptr, id: u64, status: Named_Status,
                          kind: Named_Value, value: []u8) -> bool
named_json_main :: proc(req: Request, host: ^Catalog_Host, write: Named_Write,
                        ctx: rawptr, completed: ^bool) -> int

// noderun, alongside the existing private JSON codec
Reply_Value :: enum u8 {Invalid, Absent, Text, Object}
encode_reply_value :: proc(kind: Reply_Value, src, dst: []u8,
                           a: mem.Allocator) -> (int, Failure)
```

* Pass reply through named_combined_start as a trailing defaulted
  `reply: directrun.Run_Reply = .Default`. Only Named_JSON chooses
  named_json_main. Validate nonnil writer, complete host and ordinary named
  snapshot start, no other execution modes. Share catalog_main's platform,
  SIGPIPE handling, trace, execute_catalog, trace close and publish_completion.
  Add a trailing private optional `capture: ^Named_Commit = nil` through
  execute_catalog and execute_with_host. Use a caller-owned zeroed record
  `Named_Commit :: struct {valid: bool, expected: Receipt_Data}`.
  Before cleanup_session copy the exact acknowledged receipt tuple from
  binding_bytes, stamp, receipt_view and run ID as in receipt_darwin.odin.
  Require definite create, released catalog, live owner, acknowledged final
  receipt and matching head, view and stamp, no unknown or structural result.
  Invalidate on cleanup failure. Use the same report for completion and trace.
  fresh_terminal is a retention signal limited by completion.odin, unsuitable
  as authorization or as a test for cancellation and timeout.
* After joins and successful releases perform a private read-only confirmation
  within this call. Factor the descriptor and replay checks of
  root_result_darwin.odin:183–346 without changing its existing opt-ins.
  Require exactly NOKOCAT1 or the matching model NOKOCAT2 from this request.
  Reject native even though catalog_binding_kind also returns Ordinary there.
  Pin private root, host, binding, receipt, snapshot, source and instance.
  Use session_pair_verified with catalog enabled only inside this guarded
  path, read_catalog_binding and exact expected receipt equality including
  binding, chain, revision and terminal. Match request number, snapshot bytes
  and coordinate, policy, definition, instance and report identity. Re-admit
  the frozen source with the still-live input_view, actual grant presence,
  native false, catalog_admission_matches, check_admitted_pin and issue bound.
  No current catalog lookup, summary shortcut, repair, resume or launch.
* Require both committed_replay passes under the pinned normal V1 contract,
  trace_reader identity/order/count checks, exact summary and terminal,
  session_read_final_check and final name, content and descriptor checks as
  for root export. Recheck the selected shape on the admitted plan. For
  success use rs.terminal_result, decisive identity, run, wave zero, step,
  attempt, successful closure, revision and sink reference as in
  root_result_literal. Check size and hash, exact bytes on both reads and
  equality to the executed authored literal. For pass also prove the entry
  closure and its output reference, edge and unchanged incoming bytes.
  Never emit the plan text instead. For non-success verify the same image
  and absent result per `odin/runstate/rebuild.odin:64–67`, without running
  the success-only exporter. Missing evidence is never a null success.
* Only after confirmation and checked resource release call the writer
  once. Keep raw data out of Report, diagnostics, telemetry and global state.
  cmd/noko maps both enums exhaustively and uses encode_reply_value with
  noderun/json.odin's strict reader, depth 64, duplicate decoded key rejection,
  UTF-8 and escape validation, exact EOF, sorted decoded UTF-8 keys at every
  level, original number spelling, stable array order and compact escaping.
  Reuse the same encoder for pass preflight. Keep noderun.render unchanged.
  Use one encoded value twice, with fixed compact key order as below and
  exactly one LF. No reserialization through floating point or maps.
* Borrow argv, inputs, host state and writer context only through return,
  mark lifetimes, keep the observation alive through release. Keep the
  admitted plan until both replays finish. Copy terminal bytes before
  workspace reuse. Borrow staged bytes only during write. Bound these two
  shapes by fr.MAX_TEXT_BYTES (4096), encoded value by 6 times that plus
  two quotes and line by twice that encoded bound plus 256. Check ranges
  before arithmetic, every allocation, insertion and append. Return zero
  length on encoder failure. Wipe partial and complete private pools, staging,
  replay workspaces and output with original extents and allocator on every
  exit. Release descriptor pins and partial owners exactly once. No new
  threads. Keep catalog, package storage, noderun and CLI out of runhost,
  planhost import confined to admit.odin and directrun independent of IO.

### Outcome table

| Confirmed outcome | JSON status and value | Exit | Fresh session show |
| --- | --- | --- | --- |
| Succeeded | completed, approved value | 0 | completed |
| Failed or Step_Limit | failed, null twice | 1 | failed |
| Cancelled | cancelled, null twice | 130 | cancelled |
| Timeout | timed_out, null twice | 124 | failed |

Timeout uses the Rust status and native exit. Check the more precise timeout
cause with workflow status. The coarser summary follows
`default_session_darwin.odin:163–168`. Preserve report.odin:390–438.
Other terminal causes, pending, ambiguous, nonterminal, damaged, unsupported
or unconfirmed results give no envelope and exit 1. No new loop or suspension
exit. Usage stays 2, operational denials 1. Keep existing safe diagnostics,
unknown-commit coordinates, start, resume and model lines on stderr.
Suppress ordinary view and structural stdout entirely in this mode.
For new projection errors print only `noko: run: result unavailable` plus LF.
Cleanup failure suppresses publication and preserves a prior nonzero outcome.
Use one checked stdout transfer with short-write progress and EINTR handling.
On zero progress, closed pipe or other write failure stop at the first error,
exit 1 with best-effort `noko: run: write_failed` plus LF. A prefix may have
escaped. Never restart the line, emit a second report, rewrite a receipt or
retry execution. Preserve retention handling even if delivery fails.

## 4. Public acceptance and review order

Review the parser and route table first without enabling dispatch, then the
provenance and codec with private decision tests, then confirmation and
negative controls, finally wire both spellings together with process tests.
No partial slice earns CLI acceptance.

In `tests/run_defaults/cli_check.py` extend existing cases within the counted
A–P suite. Use a new Box per spelling, empty environment except fixture
settings, private cwd and HOME. Write fixture.json with these exact semantics.

```json
{"format":"noko-plan-1","id":"fixture","entryStepId":"a","nodes":[{"id":"seed","kind":"literal","text":"{\"z\":[false,null,{\"y\":2,\"a\":1}],\"value\":42}"},{"id":"copy","kind":"pass"}],"steps":[{"id":"a","nodeId":"seed"},{"id":"b","nodeId":"copy"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}
```

Run `noko workflow register fixture.json`, expect fixture plus LF. Run
`noko run fixture --output json` in one home and
`noko workflow run fixture --output json` in the other. Each must exit 0,
print Box.started(1, "fixture") on stderr and exactly this stdout plus LF.

```json
{"output":{"value":42,"z":[false,null,{"a":1,"y":2}]},"rootOutput":{"value":42,"z":[false,null,{"a":1,"y":2}]},"session":{"sessionId":"1"},"sessionId":"1","status":"completed"}
```

Require one run folder, one journal and two successful steps, zero child
starts. Reopen in separate processes with `noko session list --output json`,
`noko session show 1 --output json` and
`noko workflow status --store "$HOME/.noko/nokoapp/runs/1" --run-id 1`.
Compare ID, workflow, version, store, completed, succeeded, terminal sink
hash and size against the original unsorted pass bytes. Assert unchanged
private tree and no output content on metadata surfaces. Repeat with a
one-step literal containing the same JSON, now quoted as a string, quotes,
newlines, Unicode and the 4096-byte limit. Refuse empty, blank, NUL and
4097-byte literal definitions at admission. Add fail after private seed, step
limit, controlled cancel and deadline with exact table expectations. Preserve
required-input summary success and full status refusal where inputs are absent.

* Extend `tests/direct_run/acceptance.py` via verify, keep line 322 jsonl
  controls, launch_values and service_submit.cases with a colliding local
  ID. Exercise attached, reordered and repeated options, bad values, unknown
  and conflicting flags, option-looking values, invalid IDs, no activation,
  missing and ambiguous visible IDs, wrong scope, absent/partial grant and
  unsupported capabilities. Compare stderr class, empty stdout, unchanged
  run directories, list, catalog and child counts on pre-admission refusal.
  Preserve bare workflow run fixture with a different extensionless file,
  missing file with matching ID, ./fixture, .json, default run id reply,
  leading --store, media, snapshot, HTTP, workflow-call, help, malformed
  remote selectors and unchanged valid remote submission. No stdin read or
  local effects for rejected alias selectors.
* Repeat package replacement, collision and stale selection barriers,
  real crash rows, resume and model tests. Use the offline granted fixture
  before a static final literal. Check exact model and one child start,
  no private prompt, agent result, variable, grant path or source leakage.
  Deny parameter sinks and private pass chains even with identical bytes.
  Close stdout at the reader before start and inject partial writes separately.
  Require exit 1, one committed run, one child and completed on reopen.
* Exercise mismatched valid receipts, swapped binding, snapshot, source,
  instance, journal and result pins between reads, wrong attempt, changed
  sink, malformed and duplicate-key objects, excessive depth, allocator
  failure at each acquisition and cleanup errors. Require zero writer calls
  before confirmation, no leaked resources and unchanged general reader
  refusals. Keep ordinary, native literal and derived export controls.

Coordinator gates remain open. Require `verify:direct-run`,
`verify:run-defaults`, `verify:cli-matrix`, `verify:catalog-admission`,
`verify:catalog-durable`, `verify:workflow-register`, `verify:package-store-sync`,
`verify:legacy-workflowcli`, `verify:root-result`, `verify:single-node-execution`,
`verify:workflow-http`, `verify:public-workflow`, `verify:gc-sweep`,
`verify:help-guides`, `verify:packages`, `verify:safety`, `verify:check-modes`,
`test:flowplan`, `test:planhost`, `test:runstate`, `test:runstore`,
`test:runhost` and all affected importer checks. Preserve exact counted
tests, private probes, fatal bad memory, sanitizer coverage, existing proofs,
models, replay, mutants, negative controls, shipped executable journeys and
separate drivers. Keep the pinned check modes and separate release evidence.
This adds parsing, an immutable provenance fact and a synchronous projection
over existing decisions. No new machine or exact algorithm is needed. A new
publication lifecycle, recovery decision or exact algorithm would require
separate review and its model or theorem before implementation. Final
integration retains the full suite. Record final exit and complete log path
per gate. No execution, verification log or passing result is claimed here.
