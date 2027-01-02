# Legacy loop operations

Design revision. Implementation waits for explicit approval from an independent
read-only design review. The historical Rust reference is commit
`a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Use `crates/core/noko-surface/src/catalog_rows.rs`
for CLI operation names and option surfaces, `src/commands/session.rs` for
`loop start` and `loop recover` dispatch, `src/commands/session/loops.rs` and
`src/commands/session/loops/promote_capture.rs` for `loop promote`,
`crates/core/noko-pkg/src/loop_readiness.rs` and its contract tests for
readiness rules, and `src/commands/session/baseline.rs` for `loop diff`.

The base checkout is `87cbcbecb68fb2b2d8bfdde80cfe48f0178a1534` with the pinned
Hako SQLite archive and `odin-graphql`. Noko uses Hako SQLite only and never
uses Turso or system SQLite.

## Scope and ownership

This slice finishes the four remaining CLI operations in the `loop` family while
preserving their historical command paths and semantics.

* `Cli.loop.diff` spelled `noko loop diff`
* `Cli.loop.promote` spelled `noko loop promote`
* `Cli.loop.recover` spelled `noko loop recover`
* `Cli.loop.start` spelled `noko loop start`

Restrict all edits for this feature to `docs/migration/noko-legacy-loop-ops.md`,
`odin/cmd/noko/main.odin`, `odin/cmd/noko/main_test.odin`,
`odin/cmd/noko/loop_ops_darwin.odin`, `odin/cmd/noko/loop_ops_darwin_test.odin`,
`odin/loopops/`, `tests/loop_ops/`, and the `verify:loop-ops` task and
`tasks.test.depends` entry in `mise.toml`. Do not edit `odin/loopcli`,
`odin/loopbaseline`, `odin/loopbaselinecli`, `odin/loopviews`, `odin/runhost`,
`odin/planhost`, or `tests/loop_cli`.

Append one exact dispatch branch in `odin/cmd/noko/main.odin` immediately after
the `loopbaselinecli` branch without altering or moving any prior line.

```odin
if len(args) >= 3 && args[1] == "loop" && (args[2] == "diff" || args[2] == "promote" || args[2] == "recover" || args[2] == "start") {
	os.exit(loop_ops_main(args[2:]))
}
```

Because `odin/loopcli` is unchanged, `tests/loop_cli/unit/loop_cli_test.odin`
keeps `!lc.routed({"start"})` and its exact count of 6 tests. Unrelated `loop`
subcommands, `aicli` fallback behavior, and all other commands remain unchanged.

## Package boundary and lifetimes

Split pure decisions from host IO across two units.

1. `odin/loopops` is a pure, headless Odin package with no platform, process,
   filesystem, SQLite, provider, or transport imports. It imports only
   `core:mem`, `core:strings`, and `../loopviews`. It owns closed argument
   parsing for `diff`, `promote`, `recover`, and `start`, deterministic loop
   readiness decoding and evaluation over caller-supplied workflow JSON bytes,
   single-source recovery target selection, gate-policy decoding and gate-name
   resolution over caller-supplied workflow JSON bytes, and diff baseline
   selection and JSON rendering.
   Keep internal helpers private with `@(private)` or `@(private = "file")`.
   Never name variables `foreign` or `distinct` in Odin.
2. `odin/cmd/noko/loop_ops_darwin.odin` lives in `package main` and owns the
   Darwin host composition. It wires `odin/loopops` to `odin/loopviews`,
   `odin/loopbaseline`, `odin/loopbaseline/store` (Hako SQLite),
   `odin/runhost` (`loop_reader_*`, `rerun_main`, `process_main`,
   `root_spelling_ok`, `canonical_run_id`), `odin/flowrun` (`MAX_INPUT_BYTES`,
   `native_ignore_sigpipe`, `native_write`), and
   `odin/planhost/cli` (`review_main`, `run_main`).

Parsed command structures borrow slices from `os.args` for the duration of
`loop_ops_main` and never mutate `os.args`. Owned buffers such as workflow JSON
snapshots, diff arenas, and output builders use an explicit allocator and are
released with `defer` on every path, including allocation failure and early
refusal. Sensitive buffers are wiped with `mem.zero_explicit` before free.
Every opened `Loop_Reader`, `loopbaselinestore.Store`, and file descriptor is
closed on every path. Any close failure fails the command without printing
partial stdout.

## Command contracts

All four commands reject unknown flags, duplicate scalar flags, missing option
values, empty attached values, and malformed syntax with exit code `2` before
touching any file, store, lock, or subprocess. Help (`--help` or `-h`) prints
concise usage on stdout and exits `0` without IO. Operational refusals write a
bounded diagnostic on stderr with no partial stdout and exit `1`. Compact JSON
outputs use recursively sorted object keys and a single trailing newline.

### `noko loop diff`

Legacy Rust compares gate decisions between a baseline session and a candidate
session using structural diff and prints a JSON array of `{after, before, path}`
objects.

* Grammar is `noko loop diff CANDIDATE_ID --root PATH --definition HEX --grant ID@REV [--grant ID@REV ...] [--baseline BASELINE_ID]`.
* Require canonical positive decimal `CANDIDATE_ID`, `BASELINE_ID` when given,
  and up to `loopviews.MAX_RUNS` (8) distinct `--grant ID@REV` pairs with
  revision in `1..=4096`, plus 64 lowercase hex digits for `--definition` and a
  valid private `--root`.
* Missing `CANDIDATE_ID` exits `1` with `missing candidate session id`.
* When `--baseline` is supplied, baseline resolution uses that explicit ID and
  does not depend on a stored baseline row.
* When `--baseline` is omitted, the host opens the Hako SQLite baseline store
  read-only under the `runhost.loop_reader_open` shared lock and reads the
  pinned `(--root, --definition)` row. If no row is present, refuse with
  `missing baseline session` and exit `1`. If present, baseline ID comes from
  the stored row and its committed evidence is revalidated against the live
  granted projection via `loopbaseline.evidence_current`.
* Demand exact grants for the resolved `{baseline_id, candidate_id}` set
  (one grant when both IDs are equal, two distinct grants when different).
  Refuse missing, conflicting, or unused grants before publication.
* Load both sessions via `runhost.loop_reader_load`, project both via
  `loopviews.project`, and require identical `loopviews.Contract` across both
  runs (`definition`, `steps`, `verifier`, `max_visits`, `max_equal`).
* Confirm all demanded runs via `runhost.loop_reader_confirm` and settle the
  `loopviews.Batch` fence before closing handles and publishing output.
* Build gate trees via `loopviews.gates_node` and compute changes via
  `loopviews.diff`. Emit each `loopviews.Change` as compact JSON with sorted
  keys `{"after":<canonical JSON or null>,"before":<canonical JSON or null>,"path":<escaped pointer>}`
  in `loopviews.diff` traversal order. Equal gate arrays emit `[]\n` and exit `0`.

### `noko loop promote`

Legacy Rust evaluates a workflow definition's `loop` metadata for promotion
readiness even when `loop.required` is `false` or absent, and emits advisory
portability warnings for `command` notification channels.

* Grammar is `noko loop promote WORKFLOW_FILE [--scope project|user]`.
* Missing positional `WORKFLOW_FILE` exits `1` with `missing workflow`.
* `--scope` accepts only `project` or `user`. Any other value exits `1` with
  `invalid scope`. Missing value or unknown flag exits `2`.
* In this checkout, workflows are explicit local JSON files rather than an
  ambient home SQLite registry. Read `WORKFLOW_FILE` once using `O_NOFOLLOW`
  and `O_CLOEXEC`, verify it is a regular file within `flowrun.MAX_INPUT_BYTES`,
  and refuse symlinks, directories, unreadable files, or oversized files with
  exit `1`. Never fall back to ambient `$HOME` or an unpinned registry.
* Parse and validate the workflow JSON strictly in `odin/loopops`.
  * Root must be a JSON object. Malformed JSON or wrong field types (such as
    `"required": "yes"`) exit `1`.
  * Missing or `null` `"loop"` member exits `1` with `workflow defines no loop`.
  * Evaluate all `LOOP_READINESS` checks in exact legacy order.
    1. `workflow.loop.evidence.required` (must be boolean `true`)
    2. `workflow.loop.evidence.artifactRootPolicy` (must equal `"runtime-owned"`)
    3. `workflow.loop.gates` (must be a non-empty array)
    4. `workflow.loop.implementationPlan.required` (must be boolean `true`)
    5. `workflow.loop.implementationPlan.pathPattern` (must be a non-empty string)
    6. `workflow.loop.policies.mutation` (when absent or null, report this single
       path, and when present as an object, check in order
       `workflow.loop.policies.mutation.allowedWriteRoots` non-empty string array,
       `workflow.loop.policies.mutation.scratchRoot` non-empty string,
       `workflow.loop.policies.mutation.commit` non-empty string,
       `workflow.loop.policies.mutation.push` non-empty string)
    7. `workflow.loop.policies.process` (when absent or null, report this single
       path, and when present as an object, check in order
       `workflow.loop.policies.process.nestedRiela` accepting alias `nestedNoko`
       non-empty string while rejecting duplicate presence of both keys,
       `workflow.loop.policies.process.nestedCodex` non-empty string,
       `workflow.loop.policies.process.allowedBackends` non-empty string array)
  * Collect advisory `LOOP_NOTIFICATION_PORTABILITY` warnings in authored
    channel order for every element of `loop.notifications.channels` whose
    `type` equals `"command"`, using path
    `workflow.loop.notifications.channels[INDEX]`.
* Emit compact JSON with sorted keys
  `{"issues":[...],"ready":true|false,"warnings":[...]}\n` where each issue and
  warning has sorted keys `code`, `message`, `path` matching
  `crates/core/noko-pkg/src/loop_readiness.rs`.
* Exit `0` when `issues` is empty (`ready` is `true`) and exit `1` when
  `issues` is non-empty (`ready` is `false`). Warnings alone never fail exit
  status.

### `noko loop recover`

Legacy Rust resolves either `--from-step STEP` or `--from-gate GATE` for a
session and delegates recovery execution to session rerun.

* Grammar is `noko loop recover SESSION_ID --store ROOT --run-id NEW (--from-step STEP | --from-gate GATE --policy FILE) [LAUNCH_GRANT...]`.
* Missing `SESSION_ID` exits `1` with `missing session id`.
* Require canonical positive `SESSION_ID` and `NEW` with `NEW != SESSION_ID`,
  and a valid private `--store ROOT`.
* Enforce single-source recovery selection in `odin/loopops` before any IO.
  * Both `--from-step` and `--from-gate` present exits `1` with
    `choose either --from-step or --from-gate`.
  * Neither `--from-step` nor `--from-gate` present exits `1` with
    `specify --from-step or --from-gate`.
  * `--policy FILE` is required with `--from-gate` and refused as usage
    (`exit 2`) with `--from-step`.
* When `--from-gate GATE --policy FILE` is selected, resolve the gate before
  delegating.
  1. Read `FILE` once using `O_NOFOLLOW` and `O_CLOEXEC`, verify it is a
     regular file within `flowrun.MAX_INPUT_BYTES`, and refuse symlinks,
     directories, unreadable files, or oversized files with exit `1`. Never
     fall back to ambient `$HOME` or an unpinned registry.
  2. Decode the gate policy JSON strictly in `odin/loopops`. Root must be a
     JSON object. If `loop` is absent or `null`, or `loop.gates` is absent,
     `null`, or an empty array, refuse with `workflow defines no gates` and
     exit `1`. Every entry in `loop.gates` must be a JSON object with non-empty
     string `id` and non-empty string `stepId`. Reject malformed JSON, wrong
     field types, empty `id` or `stepId`, or duplicate gate `id` entries with
     exit `1`.
  3. Resolve `GATE` against the decoded gate policy table in `odin/loopops`.
     If no entry matches `GATE`, refuse with `gate not found` and exit `1`.
* Delegate both `--from-step` and resolved `--from-gate` to
  `runhost.rerun_main` with the exact canonical argument vector
  `["--store", root, "--run-id", new_id, "--from-run", session_id, "--from-step", resolved_step, ...launch_grant_tokens]`.
  All parent admission (confirming a settled ordinary durable session under the
  exclusive runstore owner lock, verifying `resolved_step` against the parent's
  sealed plan, and refusing `NOKOHSR1` review journals or unknown steps),
  blocker checks, lineage sealing, and child execution stay inside
  `runhost.rerun_main`.

### `noko loop start`

Legacy Rust routes `loop start` to the workflow run parser. This checkout keeps
all execution local and behind existing validated services.

* Scan the full argument tail in `odin/loopops` before any IO.
* Standalone `--help` or `-h` prints `loop start` usage and exits `0` with no IO.
* Empty tail prints usage on stderr and exits `2` with no IO.
* Reject `--endpoint` or `--endpoint=...` anywhere in the tail with exit `2`
  and `remote --endpoint is not supported` before touching any file, store, or
  driver.
* Classify the remaining tail deterministically into one existing host path.
  * `Start_Route.Review` when any review-loop flag appears (`--verifier-contract`,
    `--verify`, `--review`, `--repair`, `--accept`, or `--review-driver`).
    Delegate directly to `phcli.review_main(tail)`.
  * `Start_Route.Durable` when not Review and `--store` leads the tail.
    Delegate directly to `runhost.process_main("run", tail)`.
  * `Start_Route.Standalone` when neither Review nor `--store` appears.
    Delegate directly to `phcli.run_main(tail)`.
  * A misplaced non-leading `--store` on a non-review tail exits `2` before IO.
* Whenever agents execute under `loop start`, execution stays behind Miko and
  explicit local launch grants (`--authorize-launch`, `--review-driver` or
  `--claude`, `--workdir`, `--home`). Tests use private synthetic Miko fixtures
  and never contact live providers, endpoints, or real credentials.

## Known scope boundaries

Do not claim parity for unavailable backends.

* `loop promote` evaluates explicit local workflow JSON files. Automatic lookup
  from an ambient home SQLite workflow registry requires a separate workflow
  catalog service and is not synthesized here.
* `loop diff` compares the committed local review gate projection from
  `loopviews.gates_node` under explicit `--root`, `--definition`, and `--grant`
  authority. Ambient home discovery and non-review workflow gate schemas remain
  out of scope.
* `loop recover --from-gate` resolves named gates from an explicit local
  workflow JSON policy file (`--policy FILE`, reading `loop.gates` entries with
  `id` and `stepId`) and delegates to `runhost.rerun_main`, which derives
  children from settled ordinary durable sessions (including derived sessions).
  Ambient home workflow-catalog lookup is not synthesized here, and
  `runhost.rerun_main` does not derive children from `NOKOHSR1` review journals
  because review runs are outside the ordinary rerun lineage model.
* `loop start` delegates only to local `phcli.review_main`,
  `runhost.process_main("run", ...)`, and `phcli.run_main`. Remote `--endpoint`
  execution is explicitly rejected.

## Proof and model obligations

Keep the Lean proof and Quint model beside `odin/loopops`. Use unambiguous
domain-specific names in Quint (never `head` or `next`).

### Lean (`odin/loopops/proofs/LoopOps.lean`)

Prove the core pure decision invariants without `sorry`, new axioms, or
unchecked casts, and run warning-free executable boundary checks.

1. Single-source recovery selection theorem. `selectRecovery` succeeds if and
   only if exactly one of `fromStep` or `fromGate` is supplied (and when
   `fromGate` is supplied, the gate policy table is non-empty and contains the
   requested gate). Both supplied always yields `.Conflicting_Selector`. Neither
   supplied always yields `.Missing_Selector`. Empty gate policy table with
   `fromGate` always yields `.No_Gates`. Unknown gate against a non-empty table
   always yields `.Gate_Not_Found`.
2. Diff baseline selection theorem. `selectBaseline` uses the explicit
   `--baseline` ID whenever supplied regardless of store absence, falls back to
   the stored baseline ID only when `--baseline` is absent and a stored row is
   present, and returns `.Missing_Baseline` whenever both are absent.
3. Readiness determinism and completeness theorem. `evaluateReadiness` is a
   total deterministic function of parsed loop metadata, returns `ready = true`
   if and only if the issue list is empty, returns `.No_Loop_Metadata` when loop
   metadata is absent, and never lets advisory notification warnings alter the
   `ready` verdict.
4. Start route exclusivity theorem. `classifyStart` always rejects any tail
   containing `--endpoint` with `.Remote_Unsupported`, and otherwise maps every
   valid tail to exactly one of `.Review`, `.Durable`, or `.Standalone`.

### Quint (`odin/loopops/model.qnt`) and replay

Model the combined `loopops` decision state machine in `odin/loopops/model.qnt`
covering recovery selection (step, gate, conflict, missing, empty gate policy,
unknown gate), diff baseline selection (explicit, stored, missing baseline),
readiness evaluation (ready, incomplete, absent loop metadata, advisory command
warnings), and start routing (review, durable, standalone, `--endpoint`
refusal).

Replay deterministic ITF traces from `odin/loopops/model.qnt` through the public
production `odin/loopops` procedures from an independent consumer test package
under `tests/loop_ops/replay/`. Verify state, decision kind, resolved target,
readiness verdict, issue count, warning count, and exit code at every step.

Include a real failure control (mutants) that verifies the replay and unit tests
kill compiling mutants that break any of these rules.
* accept conflicting `--from-step` and `--from-gate` together,
* treat missing baseline as empty success instead of refusal,
* treat absent `loop` metadata as ready instead of refusal,
* allow `--endpoint` through `loop start`, or
* let advisory notification warnings flip `ready` to `false`.

## Verification and test gates

Add focused task `verify:loop-ops` to `mise.toml` and include `verify:loop-ops`
in `tasks.test.depends` without altering any other task.

`tests/loop_ops/check.py` must run under the pinned `mise` toolchain with
isolated build and temp roots resolved via `python3 -B scripts/odin_paths.py`
before changing `HOME`, `TMPDIR`, `TMP`, and `TEMP`, keeping generated Raven
traces and binaries under `.raven`.

`verify:loop-ops` must cover all of the following checks.

1. Package boundary check via `.agents/skills/odin-package-design/scripts/deps.py`
   confirming `odin/loopops` has zero imports of `runhost`, `loopbaseline/store`,
   `planhost`, `vendor/hako`, `core:os`, or `core:sys/posix`, plus an independent
   consumer compile check and negative private-API probe.
2. Lean proof check on `odin/loopops/proofs/LoopOps.lean` with zero warnings
   and zero `sorry`.
3. Quint typecheck, invariant check, deterministic ITF trace generation, replay
   through production `odin/loopops`, and mutant kill checks.
4. Native Odin unit tests for `odin/loopops` and `odin/cmd/noko`
   (`loop_ops_darwin_test.odin` and `main_test.odin`) in checked debug mode and
   optimized `-o:speed` mode with bad-memory fatal allocator checks.
5. Real linked `noko` CLI integration runs in both debug and `-o:speed` modes
   over isolated Hako SQLite baselines, real committed review journals, private
   synthetic workflow JSON fixtures, and private synthetic Miko fixtures.
   * `loop diff` with explicit `--baseline`, with stored Hako SQLite baseline
     (set via `noko loop baseline set`), equal sessions (`[]`), changed gates,
     missing baseline refusal, missing candidate refusal, and ungranted or
     contract-mismatched refusal.
   * `loop promote` on ready loop workflow (exit `0`), optional-but-incomplete
     loop workflow (exit `1` with ordered `LOOP_READINESS` paths), `nestedNoko`
     alias, advisory `command` notification warning (still exit `0` when ready),
     missing `loop` metadata refusal (`workflow defines no loop`), malformed
     type (`"required":"yes"`), and invalid `--scope` refusal.
   * `loop recover` on a settled ordinary durable session with `--from-step`
     and with `--from-gate` backed by a local `--policy` workflow JSON
     (`loop.gates` entries mapping `id` to `stepId`), each producing a real
     derived child run readable via `noko session lineage`, plus refusals for
     conflicting `--from-step`/`--from-gate`, missing both, missing `--policy`
     with `--from-gate`, `--policy` with `--from-step`, empty or missing
     `loop.gates` (`workflow defines no gates`), unknown gate
     (`gate not found`), gate resolving to a step absent from the parent's
     sealed plan, and attempting derivation from a `NOKOHSR1` review run.
   * `loop start` delegating to durable review (`phcli.review_main`), durable
     run (`runhost.process_main`), and standalone run (`phcli.run_main`) using
     synthetic local/Miko fixtures, plus `--endpoint` and `--endpoint=...`
     refusal before any store or driver effect.

The workflow verification step owns `git diff --check HEAD`, the scoped
combination check, and
`mise run --jobs 1 --continue-on-error verify:loop-ops ::: verify:loop-cli ::: verify:loop-baseline ::: verify:graphql-loop-views ::: verify:rerun-blocker ::: verify:packages`.
No verification or approval is claimed in this design revision step.
