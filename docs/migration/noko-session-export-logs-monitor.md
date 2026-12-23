# Session export, logs and monitor

First design only. Require explicit approval from independent read-only
design review before implementation. No verification result is claimed.

## CLI ownership

Keep the single `cmd/noko` call to `runhost.session_main`. Insert one exact
action branch there. Preserve every old line in order, including status,
events, diff, family, lineage and result. Leave progress, list, snapshot,
workflow sessions, graph, operator and deployment owners alone.

~~~text
noko session export ID --store ROOT [--output json]
noko session logs ID --store ROOT [--output json]
noko session monitor --store ROOT [--workflow ID] [--max-output-age-seconds S] [--timeout-seconds T] [--output json|text]
~~~

Use the existing positive canonical u64 session ID and root spelling.
Require one explicit store. Never discover a home or create a root.
Action comes first. As in the Rust scanner, allow named options in any
order after it, including before the ID. Accept separate positional values
and nonempty attached long values. Never consume another flag as a value.
Keep the last historical scalar value. Reject duplicate store authority,
extra positionals, missing values, empty selectors, unknown or cross-action
flags and attached booleans. Rust used the first positional and ignored
extras. Native arity is deliberately strict. Handle action help via
`-h` or `--help` without opening anything.

Anchor to `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, session.rs,
inspect.rs and catalog_rows.rs. Keep these catalog orders in help and
parser tests. Identify unsupported options explicitly.

* Export and logs list `--message-json --message-file --prompt-variant --continue-session --resume-step-exec --follow --output`.
  Rust inspection ignored the first six. Refuse them locally before any IO.
* Monitor lists `--workflow --max-output-age-seconds --scope --working-dir --scheduler-max-silence-seconds --event-source --require-app --app-profile --timeout-seconds --output`.
  Refuse scope and working directory overrides with the explicit store.
  Preserve the four scheduler, event and app refusals. Reject removed
  `--event-root` and `--session-store`. Parse timeout as u64 in 1 through
  300, default 30. It validates a single scan and starts no polling.
  Age must parse as nonnegative i64 seconds. Reject overflow before IO.

Default to JSON. Exit 2 for usage with a fixed action usage line.
Exit 1 for unavailable evidence, read, clock, allocation or write failure.
Use bounded static reasons on stderr. Never echo arguments, paths,
environment, payloads or backend errors. Stage the whole response before
writing. Refusals leave stdout empty. A broken output stream may have
accepted a prefix. Fail without retry. Exit 0 on successful delivery.

## Read invariant

Publish exactly once only after valid arguments, complete confirmed input,
supported projection, successful staging and final confirmation. Every
other path discards the report. No path changes the store. Never acquire
a writer, repair, sync, resume or launch anything.

Keep private Darwin reads in runhost. Expose small typed single-run and
scan readers to CLI and independent consumers. Borrow root and selectors
only for the call. Return a typed reason and zero owner on failure.
Copy values before observer return. One caller allocator owns compact
rows and copied strings. Provide one release that wipes and resets them.
Check lengths, growth and every allocation. Close pins and wipe scratch
on all exits. Keep descriptors, raw bytes and builders private.

1. Reuse `walk_root`, private no-follow file checks, `session_pair_verified`,
   `session_read_observed` and `runstore.committed` validation. Check owner,
   mode, device, link count, binding, policy, receipt, identity, instance
   or lineage pin, contiguous revisions, head digest and terminal agreement.
   Verify private source against the definition digest. Decode the actual
   top-level workflow ID under the validated grammar. Never use a file
   name or digest as an ID.
2. Reuse confirmed family and monitored reads where applicable. Preserve
   the existing version fallback only on its documented Unsupported case.
   Check manifest, chain and restored engine head as in `progress_view_read`.
   Ordinary unmonitored runs can supply structural progress. A missing
   required manifest cannot. Join only evidence pinned to the same head.
3. For monitor enumerate canonical host IDs under the pinned root.
   Ignore unrelated files. Reject broken session pairs, orphan journals,
   aliases and ambiguous identities. Validate all candidates before exact
   workflow equality filtering. Keep ascending numeric session order
   independent of directory order. Rust imposed no SQL ordering.
   Recheck membership, names, pinned objects, source and all selected
   heads including filtered candidates before publication. Reject drift
   as stale. This is a confirmed scan without a global transaction.
4. Keep missing, corrupt, mixed, stale, policy, unsupported, limit and IO
   distinct. Never skip a damaged candidate or return a partial batch.
   Preserve failed and completed runs equally. An interrupted run needs
   a confirmed nonterminal head. Never infer success or repair a lagging
   receipt. Reject layouts without a checked reader.

Put the allocation-free report decisions in a new small pure package,
`odin/sessionreport`. It owns the status mapping, matching and staleness.
Its tests, Lean proof, Quint model and replay live under that package.
Do not add files, procedures or tests to `odin/sessionview`. The existing
`verify:graphql-session-views` gate requires exactly four tests there.
Runhost supplies plain presence, match, age and completion facts after
all scope and ownership checks. Keep parsing, clocks, JSON, transport,
store imports and fixture knowledge outside the decision package.

Like `odin/sessionview`, `odin/sessionreport` imports no local or vendor
package. It defines its own small value enums and facts for terminal cause,
committed outcome, session phase and attempt disposition. These cover only
the inputs of the status tables. Runhost alone maps runstate values to them.
Use exhaustive switches without `#partial` or a default case for runstate
enums. A new source value must then fail the build until it is reviewed.

## Representation and evidence

Emit compact UTF-8 JSON with recursively sorted object keys, preserved
array order and one final newline per object. Escape strings correctly.
Only report allowlisted private facts. Exclude source, prompts, raw
results, credentials and environment. Refuse evidence that would require
disclosing excluded data to satisfy the requested representation.

**Export** returns the snapshot itself. No status wrapper or added session
field. Compare the common representation byte for byte with the pinned
Rust serialization of SessionSnapshot restricted to the same fields.
Use decimal string sessionId, workflowId, camelCase status and executions
in first Dispatch order. Correlate by full identity, ticket and attempt.
Progress updates do not add executions. Keep retries distinct and retain
completed attempts on failure. For ordinary standalone runs use exactly
sessionId, rootSessionId equal to sessionId, null parentSessionId,
workflowId, status and executions. Each execution has stepId from the
verified source mapping and status. Keep the global native attempt key
internal. It does not establish a Rust per-step attempt number.
Derive every status from the confirmed replayed head using the tables below.
For related runs require checked root and parent IDs under the same keys.
Reject ambiguous ancestry. Omit currentStepId and failureKind where the
native cursor and terminal vocabulary lack exact Rust equivalents.
Freeze each supported layout in independent fixtures before coding.
Never drop a corrupt field.

Native structural journals do not encode the full Rust snapshot. Arbitrary
variables, messages, recoveryLineage, snapshot and execution metadata,
UTC creation, update and attempt times, Rust execution IDs, inputSnapshot,
acceptedOutput, failure text, cost, token and duration fields need separate
evidence. Do not synthesize defaults or claim a restorable Rust dump.
Keep full fidelity open for a backend that persists these fields. Reject
unrepresentable states explicitly.

### Native status mapping

A confirmed head is nonterminal exactly when its terminal cause is `None`.
Session status uses the first matching row.

| Confirmed head | Session status |
| --- | --- |
| cause `Succeeded` | `completed` |
| cause `Cancelled` | `cancelled` |
| cause `Failed`, `Step_Limit`, `Timeout`, `Stalled`, `Ambiguous`, `Exhausted`, `Internal` or `Out_Of_Memory` | `failed` |
| nonterminal, header only with no committed record | `created` |
| nonterminal, parked with a pending question | `suspended` |
| nonterminal, any other committed state | `running` |

The last row covers a reserved attempt, a dispatched attempt, an answered
question and the gap between steps. It reports persisted state. It does not
claim that a process is alive. `suspended` is only a session status. No
execution uses it.

An execution exists only for an attempt with a committed Dispatch. An attempt
that was only reserved adds nothing, including one closed as unlaunched.
Each dispatched attempt uses exactly one row.

| Committed evidence for the attempt | Execution status |
| --- | --- |
| Complete with effective outcome `Success` | `completed` |
| Complete with `Failed`, `Internal`, `Out_Of_Memory` or `Timeout` | `failed` |
| Complete with `Cancelled` | `cancelled` |
| superseded by a committed `Replace_Reserve` | `failed` |
| no Complete and still dispatched on a nonterminal head | `running` |
| no Complete and closed as uncertain by a terminal head | `running` |
| Complete with `Lost`, closed as uncertain | `running` |

Use the outcome stored in the committed record. Replay may already have
changed a requested success to failure. The uncertain rows keep the last
recorded lifecycle state under a failed or cancelled session. The pinned
Rust reconcile path does the same. It changes only the session status and
leaves a running execution unchanged. Never turn uncertainty into success,
failure or cancellation. Pinned Rust treats a stall-replaced attempt as
failed or cancelled. Native replacement uses `failed`.

Any other combination is corrupt. Layouts with other operations, including
review and window journals, remain unsupported until each has its own
reviewed table. The native format never produces `skipped`.

**Logs** returns `{"logs":[...]}`. Visit every execution in snapshot order.
Append exactly one unchanged value for each present recentBackendEvents
key. Skip only missing keys. Preserve null, scalars, empty arrays, nested
arrays and duplicates. Never flatten or substitute journal events.
An execution schema with no such key contributes nothing. Require a
verified execution traversal even for an empty answer. Inaccessible or
undecodable metadata is unsupported, never evidence of absence.

**Monitor** returns `{"sessions":[...]}`. Text emits each identical entry
on its own line, with no header or bytes for zero matches. Each entry has
sessionId, workflowId, stale and progress. Derive progress from the same
snapshot. Include sessionId, workflowId, status, newExecutionCount and
latestBackendEventAgeMs. Count executions lacking importedFrom, including
failed ones. A present null import key still excludes the execution.
Use the checked engine counters to validate monitored evidence. Never
substitute receipt count for execution count.

For richer evidence follow noko-observe digest.rs. Carry parentSessionId,
previousStatus, failureKind, currentStep, currentStage, createdAt and
updatedAt from their actual sources. Use effectiveStepBudget then
stepBudget.limit. Prefer gateVisitCounts then convergence.gates. Accept
unsigned counts directly or via totalVisits, total_visits,
blockingVisitCount or blocking_visit_count in order. Without a persisted
object count gateId visits excluding failed and cancelled executions.
Use the last running execution's nonempty backend, falling back to the
last nonempty backend only if a running execution exists. Preserve null
for known absent optionals. Apply the same documented native field limits
as export. Unknown provenance or required progress evidence fails closed.

Sample UTC once for the scan. From each present events value inspect a
singleton or each immediate array element. Parse an RFC3339 string or
the first string among timestamp, observedAt and at. Ignore invalid times.
Take the maximum instant across all executions. Clamp future age to zero
and truncate elapsed time to whole milliseconds after subtraction.
No valid time gives null. Never use file times, revision, elapsed run
ticks or timeout as event time. Real nonempty logs and timed backend
activity require persisted backend metadata. Keep that gap visible.

## Proof and acceptance gates

For optional bound S and optional age A prove in Lean over the actual
fixed-width domain that the production comparison implements

~~~text
limit = min(2^63 - 1, 1000 * S)
stale = hasBound && (!hasAge || A > limit)
~~~

Prove guarded multiply agrees with mathematical saturation, equality is
fresh and no bound is always fresh. Run the theorem and executable examples
with the pinned Raven Lean runner. Require no warnings or proof holes.
Check Odin against independent vectors at zero, one millisecond either
side, the last safe product, its successor, i64 max and u64 max age.

Model parse, admit, enumerate, observe, filter, stage, recheck, publish,
refuse and release in Quint. Record init and every operation and input.
Track ordered retained rows, key presence, stale decisions, ownership,
latched failure and publication count. Assert unchanged store, no output
after refusal, exactly the stable matching subsequence on success and
no retained owner after release. Use deterministic witnesses for every
branch and seeded exploration. Replay ITF from a separate Odin package
through production decisions using inputs alone. Compare every observable
at init and each step. Cover every row of both status tables. Require
divergent replay for inclusive comparison, wrapping multiply, missing age
fresh, dropping null, reversed filter, reordering, premature publication,
parked reported as running and uncertain reported as completed mutants. Retain seed and minimized
failing trace for regressions. Proofs do not establish filesystem safety.

* Build the real pinned CLI in debug and `-o:speed`. Create private
  provider-free native workflows with distinct IDs, steps and outcomes.
  Run all three commands on one run and on multiple runs created out of
  order, including IDs 2 and 10. Check exact bytes, exit and both streams.
  Reproduce cli_session_loop.rs catalog dispatch success and the parser's
  removed event-root refusal. That historical smoke test does not check
  payload parity. Independently serialize equivalent historical fixtures
  and compare every common export field and ordered execution, including
  failed, completed, retried and interrupted cases. Include header-only,
  reserved, dispatched, parked, answered and terminal-uncertain heads.
  Build each through production journal transitions. Vary inputs to detect
  constants. Require real nonempty execution and progress differences.
* Check empty store, no matches, mixed workflows, repeated scans, both
  formats, timeout endpoints and failures, overflow, absent and malformed
  IDs, attached options, duplicates, collisions, help and every refusal.
  Check no-event CLI behavior with and without a bound. Exercise mixed
  keys, offsets, malformed and future times, exact boundaries and gate
  fallback through production projections with controlled inputs. Distinguish
  these from native CLI evidence. Never add a fixture reader to the product.
* Probe missing roots, non-session clutter, truncated or swapped files,
  bad ownership facts, links, stale pins, changed membership, source and
  head replacement, missing progress evidence and failure at each allocation.
  Compare store inventory, contents and metadata before and after every
  read. Restore only fixture damage and require the original report again.
  Check leaks, descriptor balance, output failure and diagnostic canaries.
* Run independent public reader and pure decision consumers. Require
  private import probes to fail for the intended names. Check transitive
  dependencies before and after with the package helper. Require the CLI
  to reach runhost and sessionreport. For sessionreport and its public
  consumer forbid `odin/runstate`, `odin/runstore`, `odin/runhost`,
  `odin/flowrun`, `odin/flowgraph`, `odin/adapter`, `odin/flowapi`,
  `odin/cmd` and `vendor`. The separate replay package may reach only
  sessionreport and Raven. Native CLI fixtures must also check the runhost
  enum mapping because pure replay cannot detect a wrong source mapping.
  Check existing dispatch order and reject fixture IDs, canned output and
  clock constants in production.

## Native gaps in this increment

These reads refuse with `evidence unsupported`. A monitor scan over a store
that holds one of them refuses as a whole.

* Family runs and derived children. They need a checked lineage projection.
* Review and window journals. Each needs its own reviewed status table.
* Workflow identifiers written with JSON escapes.

The native journal persists no backend events, import marks, gates, backends
or step budgets. Native logs are therefore empty and native event age is null.
Those projections run over controlled values in the Odin tests only. Step
budget fallback has no native source and is not implemented.

No native CLI fixture produces a replaced attempt. The Lean proof covers only
the age bound. The status tables are covered by Odin tests and replay.

## Integration handoff

Add only `verify:session-reports` to mise and append it once to the existing
test aggregate. Follow `verify:graphql-session-views` for Raven, package
checks, CLI flags and Hako SQLite. Preserve Sonnet 5.6, gitlinks and all
existing tasks and proofs. No Turso. Fail on missing pinned prerequisites.

Resolve the AGENTS build root before changing HOME. Use Raven's private
run directory with separate build, trace and scratch paths. Confine HOME,
XDG, temp variables, databases and synthetic fixtures there. Clean only
owned artifacts. No live services, real data, network, UI, agents, plugins
or workers. Leave loopback coverage to the existing isolated graph gate.

After approval and implementation the verification node owns these checks.

~~~sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:session-reports ::: verify:graphql-session-views
~~~

The coordinator runs `mise run test` on integrated sources. Record final
exit status and complete private log path for each foreground check.
Incomplete evidence leaves the gate open.
