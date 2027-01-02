# Project command stdout before settlement

## Decision and evidence

Claim 3 on `48738602d5a56bf45b636e5bc152a8b6ea83f1d0`. Add optional
`command.stdoutSchema` to the existing `noko-plan-2` stdout form. Preserve
the operator outcome and authority boundary per [migration authority](README.md#noko-migration-program),
lines 3–8. This closes only the stdout schema deferral in
[noko-command-steps](noko-command-steps.md#result-text) line 767.
No prerequisite slice, submodule change, new grant, workflow kind or store version.

Rust references below are at `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.

* `crates/services/noko-adapter/src/command_result.rs:134–151,194–210,239–268`
  checks the object schema before constructing the request, rejects incomplete
  or non-UTF-8 output, and selects completed text or invalid_summary.
  Its plugin outcome is data. In Odin the command step itself owns success
  and failure. Returning a successful error string would enable successors.
* Its sibling `command_result/projection.rs:5–53,59–68` selects recursively,
  checks each selected value through a required wrapper and sorts all objects.
  `crates/core/noko-workflow/src/validate/schema.rs:6–245` defines structural
  admission. `crates/core/noko-session/src/outputschema/schema.rs:7–29,58–179,180–204,270–438`
  defines validation. These are distinct checks.

Focused foreground reproduction, private HOME, release variable unset, one
temporary external Odin consumer importing flowplan and commandrun.
Full source, command lines, output and exits in
`.raven/projection-probe.log` relative to this checkout. First harness
attempt exited 1 on a loop syntax error. Corrected `odin test` with
`-o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` exited **1** on the
three expectations below. No CLI or acceptance gate ran in design.

| Failure and cause on this base | Regression and required result |
| --- | --- |
| `odin/flowplan/command.odin:149–167` rejects the ninth field as Unsupported in Schema at byte 177. Removing it compiled. Lines 17–40,172–201,222–226 have no retained schema. | Compile a literal feeding an echo command with `{"type":"object","properties":{"x":{"type":"integer"}},"required":["x"]}`. Admit with the existing grants and recover the schema after overwriting the caller buffer. |
| `odin/commandrun/command.odin:200–231` checks text only. `odin/runhost/command_host_darwin.odin:181–233,264–273` passes no schema. Exit zero and `{"extra":1}` produced failed=false, ok=true with all bytes. | With the above schema, the same capture must give failed=true, ok=true, invalid_summary, no child text. A valid x survives alone. |
| `odin/commandrun/change_evidence.odin:233–266` calls that renderer and embeds the result as legacy. `odin/runhost/change_evidence_darwin.odin:779–802` publishes it. The probe saw failed=false and the same extra key inside legacy. | Repeat with tracking. Require the same disposition and selected legacy or fixed failure, with real observation evidence. |

These are missing product operations. The renderer probes isolate today's
only API, which cannot receive the schema. They do **not** show a successful
schema-bearing run on this base. The no-schema results are correct controls.
`tests/command_steps/check.py:513–530,893–924,1351–1366` exercises failures
and tracking without this contract. Add coverage, retain every old oracle.

## Invariants and implementation

For an admitted schema-bearing command, an ordinary success implies an
accepted exit, complete valid capture, successful projection and validation,
and a complete safe result fitting its publication form. Failure evidence
cannot become input or a sink. The change envelope must preserve the
disposition of its settled legacy payload. This uses the reviewed command
result and ownership rules in noko-command-steps sections 4, 6 and 8,
`odin/runstate/transition.odin:107–141` and
`odin/commandrun/proofs/ChangeEvidence.lean:157–185` (especially
`project_preserves_disposition`). The theorem preserves a supplied Boolean.
It does not prove JSON selection, secret handling or native persistence.
Keep the proof and command-step model, replay and mutation controls intact.

### Review P1 addressed in the design — literal schema keys

The grammar change alone exposes a product defect in
`odin/flowplan/prepare.odin:96–122`. After schema checking and layer
merge (lines 147–155), bind_parameters scans every layer, including
replaced declarations. It skips bases and config, then assumes every
decoded key named `param` introduces a binding reference. A property
definition has an object value, so the scan looks up an empty name.
A const object can instead trigger lookup of an arbitrary literal.
With no parameters either produces Resolution/Missing_Parameter
(`diagnostic.odin:172–173`). This is a source finding. On the unmodified
base the earlier Unsupported refusal prevents reaching this scan.

Only plan reference positions may populate `p.references`. Schema keys
and values are literal even when they spell a declared parameter name.
In `odin/flowplan/prepare.odin:104–105` extend the literal-config comment
and use `if key == "config" || key == "stdoutSchema" {i = s.tape[i+1].next; continue}`.
Jump over exactly the validated value subtree in every layer. Keep
schema validation, sibling reference checks, layer order and hashing
of the original source unchanged. This is the sole additional file
needed beyond the slice's `odin/flowplan/command*.odin` glob. Include
`odin/flowplan/prepare.odin` in implementation scope for this binder
change only. The design revision leaves the workflow manifest untouched.

### Admission and ownership

1. In `odin/flowplan/command.odin` append stdoutSchema after changeTracking
   in fields, still two mandatory members. Check tracking as today. Accept
   the option only with output stdout and default or explicit success.
   Status has no stdout payload and report permits a truncated preview.
   Refuse those combinations explicitly, including any. Retain all earlier
   refusals, including old formats and unknown or duplicate fields. No
   interpolation or parameter expansion inside schema.
2. Add `odin/stdoutprojection` as a headless core-only package shared by
   flowplan and commandrun. Neither imports the other. Keep the bounded
   JSON reader, schema checks and selection in separate files there.
   The existing datastep validator is package-private and its evaluator
   renders configuration. Do not route command data through it. Use the
   same reviewed dialect and refusals as noko-data-steps.md:340–357.
   Expose a preflight over borrowed schema bytes and a projection into
   caller storage with distinct invalid, resource failure and success
   results. Zero must never mean successful projection.
3. Check the raw object span from the tape, not a decoded string span.
   Bound compact JSON encoding at 65,536 bytes inclusive as in Rust.
   Whitespace outside strings does not count. Keep existing source, depth
   and token limits. Require literal root type "object". Use the Rust
   check_node rules recursively through depth 128 subject to plan limits.
   Reject duplicate decoded keys, unknown keywords, ill-typed annotations
   ($schema, title, description), bad types or empty type lists, malformed
   properties, items, additionalProperties (bool or schema), required
   (array of nonempty strings), empty enum, invalid numeric ranges,
   negative or nonintegral length/item limits, nonboolean uniqueItems
   and empty or malformed anyOf/oneOf/allOf. Check permits_object including
   const, enum, combinators and undeclared required keys on closed roots.
   Refuse pattern at preflight as in the reviewed Odin dialect. Rust uses
   two bounded regex engines and Odin has no equivalent here. Never ignore
   a constraint. Distinguish a legal schema without properties from a
   projectable object, as the pin does. The former cannot select a root
   and yields invalid_summary at settlement.
4. Use a bounded cursor over source in schema_command (no allocator on
   Schema), with fixed depth storage and bounded rescans or indexed spans.
   Report errors at the offending token via reject, without payload text.
   Store start/end offsets in Command_Record before the env early return.
   Provide a checked command_stdout_schema accessor like the data view
   in `flowplan/data.odin:59–77`. A valid absent field returns empty
   and success, a bad handle or span fails preparation. The immutable
   backing owns source through release (`plan.odin:186–208`). Reuse its
   exact bytes and existing source identity on reopen.
5. In `odin/runhost/command_host_darwin.odin` assign that borrow every
   command_prepare, including empty on slot reuse. Document lifetime
   through worker join like argv. No schema in guard wire, child arguments,
   stdin, env, inspection or new journal fields. Both workers use the same
   settlement helper in `odin/commandrun/command.odin` or a sibling
   projection file. Keep existing entry points for absent schemas and
   non-command consumers. Leave launch, grants, snapshots, cancellation,
   stop, lost and nonlaunch branches unchanged.

### Selection and publication

* For schema stdout require a complete capture (n equals total, at most
  KEEP_BYTES, at most RESULT_BYTES after removing one optional final LF).
  The secret overlap tail is never extra input capacity. Check original
  UTF-8 and parse exactly one strict JSON value including all discarded
  fields. Reject trailing documents, malformed escapes, unmatched
  surrogates, invalid numbers and truncated prefixes even if the retained
  prefix parses. Use bounded recursion for parsing (serde_json default
  recursion guard), decoded key lookup with last value winning for repeated
  child keys as in serde_json. Do not relax plan duplicate checks.
* Start projection at depth zero. Above 16 return no selection. Objects
  require an object and a properties map. Visit only declared keys present
  in the input. Omit children that return no selection, then validate the
  selected object, including required. Arrays need items, at most 10,000
  elements, original order and every element selected or the array returns
  no selection. Scalars string, integer, number, boolean and null retain
  their JSON types. Missing or nonsingular type gives no selection.
  At **each** node validate the selected subtree against its schema as
  Rust does. Thus a wrong optional integer disappears, a wrong required
  integer fails, and invalid optional arrays disappear whole. A parser,
  storage or work limit error aborts the operation even in optional fields.
* Apply type, required, properties, additionalProperties, items, inclusive
  min/maxItems, uniqueItems, min/maxLength in grapheme clusters, minimum,
  maximum, const, enum and combinators to the selected values. Use structural
  equality with numeric comparison, integer acceptance for integral floats,
  exact integer comparisons including above 2^53, no boolean coercion.
  anyOf requires at least one match, oneOf exactly one, allOf every match.
  Validate alternatives without reprojecting. Encode compact UTF-8 as
  serde_json does, recursively sorting decoded object keys by UTF-8 bytes,
  escaping strings once and retaining array order. Never splice raw tokens.
* Preserve masking on both workers. For schema calls check the original
  bytes privately before any replacement can turn malformed JSON into a
  valid value. Apply the existing overlapping-secret mask to capture
  before rendering, project the masked input and cover decoded string
  content too (including escaped secrets). Fail closed on secret-bearing
  keys or unsafe non-string substitutions. Revalidate after masking and
  check final serialized bytes for newly exposed matches. No raw fallback
  on any branch. Keep original no-schema masking exactly once. Use caller
  buffers or bounded checked scratch owned by the call, with explicit
  work charging across recursive comparisons and alternatives. Wipe
  capture, decoded scratch and intermediate output on every exit. Check
  allocation before use, release once with the original allocator, publish
  only complete bytes. Infrastructure failure follows existing !ok/lost
  handling, never optional omission or fabricated child failure.
* Only exit zero can yield projected stdout. For any other end preserve
  the existing failure classifier and exit metadata, suppress child text
  in schema evidence (render metadata from capture and replace only its
  final stdout string with empty). For invalid exit-zero summaries write
  `{"status":"invalid_summary","stdout":""}` with failed=true and ok=true.
  This fits report_metadata and `runhost/step_host_darwin.odin:95–103`,
  so the view shows the status alone. It classifies as Other under
  `flowcore/command_evidence.odin:10–43`, never a retryable nonzero exit
  (`runstate/dependency_wave.odin:94–103`).
* In `odin/commandrun/change_evidence.odin` factor the existing envelope
  writer to consume settled legacy bytes, failure bit and safe metadata.
  Use invalid_summary metadata also on the outer failure. Preserve
  origin, selection, attempt, counts, digest, incomplete reasons, hidden
  paths and prefix fitting. Check the zero-record envelope first. If
  double escaping makes a projected success too large, settle it as
  invalid_summary and wrap that intact, without dropping observation
  evidence or truncating JSON. Keep true writer failures distinct.
  Call job_command_done once, before coordinator.odin:822,389–397,300–318
  chooses and stages the result. Never rewrite published blobs.

## Regression and verification plan

Add `odin/flowplan/command_projection_test.odin`, renderer vectors in
`odin/commandrun/command_test.odin` and slot reuse tests in
`odin/runhost/command_projection_test.odin`. Exercise through public imports.
Cover schema exact/over bounds, nested invalid definitions and constraints,
required versus optional, depth 16/17, Unicode sorting and escaping,
numeric boundaries, output and double-escape overflow, tiny destinations,
secret overlap and escape decoding. Inject allocation failure at each new
acquisition. Verify no output on internal error and no cross-slot borrowing.

For P1, in `odin/flowplan/command_projection_test.odin` compile and admit
with no parameters or bindings and this literal stdoutSchema

```json
{"type":"object","properties":{"param":{"type":"string"}},"required":["param"],"const":{"param":"x"}}
```

Assert the accessor returns the original schema bytes. Also test the
property alone and the const alone so the first lookup cannot hide the
second. These cases fail after grammar admission without the binder fix
and must pass with it under `test:flowplan`. Place argv after stdoutSchema
and add `{"param":"x"}` as its second argument in a negative control.
Require Missing_Parameter at the argv reference, then declare and bind x
to a different string and verify only argv changes. This catches skipping
the rest of the command or substituting inside the schema.

Extend `tests/command_steps/check.py` process cases for both driver and
noko. Use Home, existing grants, isolated stores, and a synthetic executable
under tests/command_steps that records starts and stdin separately and emits
fixture bytes with controlled exit. No provider, window or real secret.

* Validate then run with and without grants. Invalid schemas and wrong
  combinations must refuse before even the marker process, with no new
  result. Denied valid plans must also launch nothing.
* Emit unsorted nested arrays with extra canaries. Require exactly
  `{"a":[{"b":3,"y":2}],"z":1}` after selection, including in downstream
  stdin and independently computed result size/hash. Require optional bad
  fields absent. Compare identical no-schema inputs retaining raw text.
* For missing required, bad required type, bad array element, malformed
  JSON, invalid UTF-8, second document and oversized valid prefix plus
  whitespace, exit zero. Require failed receipt, no sink, invalid_summary
  evidence and no successor marker. Check nonzero, timeout, existing any
  controls and synthetic secret cases separately. Inspect actual result
  files, never infer success from CLI status alone.
* Repeat success and failures via change_plan with real pinned scratch
  workspace and observation_reports. Decode both layers and compare legacy,
  digest, attempt and disposition. Exercise explicit dependency failure
  routing like `tests/dynamic_fanout/check.py:446–471`. With retryFailed
  and repeatable, invalid b starts once, dependent x never starts.
  collect-all fails without join, collect-partial routes failed b and
  skipped x with blockedBy b to the join alongside independent successful
  c. Assert exact join bytes and no leaked failure text. Do not enable
  command advisory policy (`flowplan/graph.odin:362–365`).
* Reopen through fresh status and terminal resume, compare views, receipts,
  stored bytes and hashes and unchanged start counts. Keep existing crash
  cuts and legacy fixtures. Exercise a driver recovery after persistence
  with the same schema source to exclude re-execution or re-projection.

After adding regressions, use the focused foreground probe only as needed
with ODIN_CHECK_RELEASE unset and inherited recovery roots.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:command-steps
```

The workflow verify step runs the complete sealed slice once in one batch.

```sh
mise exec -- python -B scripts/migration/run_checks.py test:flowplan test:runhost verify:step-combinations verify:workflow-http verify:safety verify:check-modes verify:command-steps verify:container-steps verify:rerun-evidence verify:durable-plan test:flowrun
```

Record each final exit and complete runner log path. Timeouts, incomplete
logs and unrun checks remain open. Preserve package, proof, safety and
mutation gates. Only the integration coordinator runs `--all`.
