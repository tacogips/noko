# Finite local workflow execution on macOS

Proposed for Neon review. Reference snapshot `3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7` under
`.raven/noko-flowrun-reference/crates/core`. Target Odin dev-2026-12.
This is an explicitly versioned local JSON dialect. It makes no claim to run arbitrary Rust definitions.

## Invariants first

1. No node effect until the complete immutable plan, all possible routes, payloads, bounds and caller authority pass. A file read and diagnostics are host IO.
2. Only a running coordinator can issue work. Each successful issue consumes one unit and creates exactly one fresh ticket. Each ticket authorizes at most one dispatch and accepts at most one settlement. Never retry an uncertain launch.
3. At most two live effects and eight branch results. A wave owns disjoint input indices. Only complete success of all indices enables one continuation, in input order.
4. Only the matching live owner can publish a result. A stale message cannot free or overwrite a current owner's storage. Shutdown revokes logical ownership immediately and waits out physical borrows.
5. The first terminal decision freezes the result, counters and routing. No action, including cancellation or a late success, can reopen it. Draining resources is independent of settlement.

## Capability map and decisions

| Reference | Local decision and reason |
| --- | --- |
| noko-workflow/src/model/{authored,node,transition}.rs, validate/*.rs | Keep named nodes, distinct step uses, explicit entry and tagged destinations. Require materialized steps. Closed local operations and literal text replace open attributes, inheritance, registry resolution and template evaluation. |
| noko-runner/src/runner/local_routes.rs, execution.rs | Rust evaluates label and condition against publication and rejects a second match. Use mutually exclusive equality and fallback on the actual successful text. No implicit traversal of both edges, expression evaluator, label inference or failure routing. |
| noko-workflow/src/fanout.rs and noko-runner/src/runner/{fanout.rs,execution/local_fanout_rounds.rs,execution/local_fanout_settlement.rs} | Preserve prevalidated items, indexed children, bounded concurrency, input order and a single parent join. Literal items, one child step per item, fail fast, no nested waves, dynamic pointers, dependencies, external workflows or workspace merging. |
| runner/execution/{identity,claimed_launch,fanout_budget}.rs and failure.rs | Replace durable claims, recovery and budget epochs with one invocation, monotone serials and a shared nonrenewable budget. No persistence, replay of effects, lease renewal, loops, replacement, child sessions or resume. |
| runner/dispatch.rs and dispatch/agent.rs | Use Noko's adapter for a real tool-free Claude Code turn. No shell, command, plugin, container, Git, provider discovery, service, remote lookup or implicit network. Explicitly authorizing a program trusts it and may permit its own provider traffic. This is no OS sandbox. |
| odin/flowgraph/{scan,project,analyzer}.odin | Reuse public scan_json and valid_id. Inspection skips unlisted values, permits cycles, never evaluates condition or label and rejects fanout. Its possible-edge graph cannot authorize execution. Keep its schema and output unchanged. |

Only add an exact `args[1:3] == workflow run` dispatch (check length first and compare each word) to
`odin/cmd/noko/main.odin` before the workflow fallback. Pass args[3:] to flowrun.process_main.
Keep serve, inspect, AI, PDF, version and discovery bytes intact.
Keep the pure transitions and plan in flowrun with private helpers, Darwin host in a separate file.
Import flowgraph for validation, adapter and Miko agent types for the host, base/core as needed.
No import of cmd, flowapi, provider internals or parser in transitions. An external replay consumer
uses the same public scheduler without installing handlers or opening a child.

## CLI contract

The exact help line for sole `--help` is the following plus LF, stdout only, exit 0.

    usage: noko workflow run [--max-steps N] [--deadline-ms N] [--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]] FILE

Options precede exactly one file. Allow any option order, separate nonempty values, each flag once.
Reject unknowns, extra operands, NUL, leading dash on file or values, stdin, equals forms and terminators.
Unsigned ASCII decimal, no sign, guard before multiply/add. Steps 1..256 default 256.
Deadline 1..86399000 ms default 300000. Launcher group all or none, model only with group.
Missing group on a valid agent plan is denied. Partial group, including paths without consent,
is usage. Check absolute UTF-8 executable, cwd and HOME (4096, 1023, 4096 bytes respectively)
and optional model matching ASCII `[A-Za-z0-9][A-Za-z0-9._:-]{0,127}` as in adapter/plan.odin.
No PATH search, implicit cwd, ambient HOME or inherited grants. Supplying the group alone never triggers work.

Success writes only final UTF-8 text verbatim and one additional LF, exit 0.
Failure writes only `noko: workflow run: CODE` plus LF to stderr. Exit 2 for usage,
130 for cancelled, 124 for timeout, 1 otherwise. Codes in processing order are
`usage`, `io` (including signal setup or file failure), `limit` (snapshot or scan depth),
`invalid_json`, `invalid_plan` (all dialect, type, count, duplicate and graph errors),
`denied`, then execution codes `cancelled`, `timeout`, `step_limit`, `failed` (explicit failure,
invalid dynamic result or unsuccessful driver), `internal` (worker infrastructure).
Checked allocation failure gives `out_of_memory` at its point of detection.
No payload, path, OS text or child diagnostics. Ignore SIGPIPE, retry EINTR and handle short writes.
On failed stdout including help, a prefix may remain, report `write_failed` once, exit 1.
Reporting errors never mutate the machine. Help and syntax errors never open a file.

## Preflight and data

Read once as in flowgraph/host_darwin.odin (private host). Bound path at 4096 bytes (io),
open nonblocking CLOEXEC without controlling terminal, fstat regular file, short-read loop to EOF
or 1048577 bytes, close once on all paths. Reject above 1048576. Run flowgraph.scan_json
over the whole snapshot first (strict UTF-8, depth 64). Then decode only the closed shapes
below with bounded cursors. Decode JSON escapes including pairs before comparison, track seen
bits per object, reject unknown or duplicate keys even escaped, nulls, wrong types and surplus
members in any order. Never use a lossy map or truncate. All listed fields required except
where explicitly optional. IDs and references obey flowgraph.valid_id. Text means 1..4096
decoded UTF-8 bytes, no NUL, nonblank under strings.trim_space. No expansion of text.

* Root has `format:"noko-local-v1"`, `id`, `entryStepId`, `nodes` and `steps` (each 1..128)
  and `transitions` (0..256). Unique node IDs and unique step IDs in separate namespaces.
  Step has `id,nodeId`. Resolve every reference. Nodes may be reused.
* Node has `id,kind`. A `literal` also requires `text` and returns it. A `pass` copies input.
  A `fail` fails. An `agent` uses its input verbatim as prompt and returns verified text.
  No other fields. Entry is literal or fail. No executable, env, model, system prompt, permission,
  tool, auth, retry or other data-driven option even on unused definitions.
* Transition has `fromStepId,target`. Group by source. Ordinary steps have zero successors
  (finish), one unconditional `{"kind":"local","toStepId":"s"}`, or exactly two distinct
  local destinations, one with extra `"equals":"TEXT"` and one with extra `"otherwise":true`.
  Check equality on decoded bytes without trimming or normalization, independent of edge order.
  The chosen successor takes the full output. Fail has no successors.
* Alternatively the sole outgoing target is
  `{"kind":"fanout","targetStepId":"worker","joinStepId":"join","fanoutDecl":{"items":["a","b"],"concurrency":2}}`.
  Items are 1..8 texts, duplicates allowed. Concurrency is the integer token 1 or 2 no greater
  than item count. Success of the source triggers the wave. Each child receives its item alone.
  Its worker step must have no outgoing transitions and be exclusive to this target.
  Join is a distinct ordinary pass or agent step with this single incoming wave. It receives
  the compact JSON array of child text results. Use comma separators, double quotes, backslash
  escape quote and backslash, encode every U+0001..001F as lowercase six-byte Unicode escapes,
  leave other UTF-8 including slash unchanged. No LF inside the encoding except as escaped data.
  Treat the array as text downstream. Sequential waves are allowed.
* Check all possible edges including source to worker and worker to join, both branch arms,
  even for constant predicates. Reject cycles anywhere, missing entry, unreachable steps,
  unused nodes and conflicting roles. Ordinary branch paths can converge without a barrier
  because only one arm runs. Check authorization for every agent after structural validation.
  No Rust condition strings, labels, metadata, inline transitions, extensions or defaults.
  Do not reject a low step budget statically based on untaken paths.

Example executable input, with no launcher needed, produces `["left","right"]` plus LF.

```json
{"format":"noko-local-v1","id":"demo","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],
 "transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
 "joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}
```

## Ownership and execution

Expose checked plan creation from borrowed bytes with an explicit allocator, release by pointer,
and a reusable run API accepting an immutable validated plan, a nonzero caller run ID (u64),
limits, optional trusted grant, cancellation and monotonic clock, effect host and allocator.
Validate typed options as well as argv. Pure scheduler initialization must require an admitted plan.
Caller supplies a fresh ID across runs sharing a completion channel. CLI has one private channel
per invocation and may use 1. No recycling while messages can cross runs. Keep plan contents opaque
by convention and private helpers, no unchecked public path from bytes to launch.

* Plan owns one fixed decoded pool up to snapshot size and fixed tables. Use offsets and lengths.
  Release input immediately after compile. On failure publish no plan. A run borrows plan, immutable
  grant strings and host contexts until all work drains. Runner owns nonmoving checked heap storage,
  manipulated by pointer only. No self-references in returned values, growing arrays of live jobs,
  or references into scratch, argv beyond return, reused frames or movable thread records.
* Keep eight 4096-byte child slots, two alternating 196633-byte text buffers
  (2 + 8 × (2 + 6 × 4096) + 7), fixed scheduler metadata and two stable worker records.
  Agent results are text capped at 4096, pass can forward a joined array. Worker pass only sees
  an item. Thus no recursive size growth. Check remaining capacity before each append.
  Transfer a separate owned final output to caller (reserve maximum before dispatch).
  Provide idempotent release that zeros the handle with the original allocator. No owned output
  on failure. No allocations proportional to elapsed time, history or event count.
* Issue returns an immutable effect descriptor with a copied ticket, operation and borrowed input.
  Input stays live until that job is physically returned. The host invokes each descriptor once,
  never under a scheduler lock. Completion carries its ticket, status and borrowed bytes valid
  through settlement only. Copy accepted data before release. Producer releases every outcome
  exactly once, including rejected and late ones. Keep a job's storage until joined even if revoked.
  Abort on checked allocation or start failure, cancel siblings, drain started jobs, release in
  reverse ownership order. No detached work or silent fallback. Use a thread-safe allocator
  or isolated per-worker allocators and proper Odin thread contexts. Bound driver memory with
  adapter limits and at most two Miko sessions, including their fixed frame and turn backstops.

### Single-writer transition contract

Use the following public operations for production and replay. Names may vary. Keep IO out of
the transition procedures. No worker mutates the machine. The coordinator orders all calls.

1. Init Running with entry ready, used=0, empty live set and no wave. Each ordinary step is a
   singleton batch. A wave partitions indices in ascending contiguous batches of size at most
   concurrency. The next batch opens only once the current one fully succeeds. Pending, Live,
   Done are disjoint per index. No issue for Done or Live. Never reset an index within a wave.
2. Before opening a batch of width b require `b <= limit - used` after checking used <= limit.
   Otherwise stop step_limit without issuing any of that batch. No charge for future batches.
   Issue one pending index at a time, lowest first. Recheck running, capacity and used < limit,
   increment used (u32), mark Live and store the ticket before exposing the effect. Every node
   including literal, failure, child and join costs one. No separate charge for edges or barriers.
   No refunds. No work ready or no free slot means no effect and no mutation.
3. Ticket is (run ID, serial=used after increment, step index, wave ID, item index).
   Use wave ID zero and item zero for ordinary work. For children use the serial of the triggering
   source and zero-based input index. Never infer identity from a node name or worker slot.
   Settle only in Running on full equality with a live ticket. Reject everything else unchanged
   before touching payload, including wrong run, fabricated index, duplicate failure or success.
   Remove the matching ticket on acceptance. Failure terminates. Ordinary success selects the
   unique route above. Wave success stores only that index and marks Done. The last success
   builds the ordered input, closes the wave and readies the join once. Terminal success requires
   an ordinary successful sink with no remaining work. Exhausting the exact budget at a sink wins.
4. Explicit stop while Running latches the cause, revokes all live tickets and discards ready work.
   All operations after terminal are inert, including repeated stop. Host resource bookkeeping
   continues outside this state. A worker that cannot start after issue consumes the ticket and
   causes terminal failure. No second issue to make up for it.

### Darwin host and authority

Use checked joinable workers for simultaneous agent children. Before each batch provision stable
records. Hand off immutable inputs and publish completion with release/acquire synchronization
or a mutex. Observe completed jobs without blocking on the first launched. If both are observed
together take lower item first. Process a failure immediately, signal cancellation to peers and
join them before return. No later batches after failure. Ordered success is independent of
completion order. First observed failure determines the error, with no partial output. A shared
atomic stop flag reaches every worker, including one between issue and spawn. Check it again
before entering the adapter. Never hold locks across adapter calls, cancellation callbacks or join.

Install CLI-only SIGINT, SIGTERM and SIGHUP handlers before execution following aicli/host_darwin.odin.
Handler only stores an atomic flag. Roll back partial setup and restore dispositions after drain.
Start the single monotonic execution deadline after preflight, before first issue. Poll at least
every 20 ms while awaiting work and before issue and settlement. At each such boundary sample
cancel first, then expiry, then process the event. This sample linearizes the decision.
Treat clock regression as timeout. Check now >= start before subtraction and elapsed >= budget
before computing remaining. Never add a deadline to a possibly maximal timestamp or pass zero
as adapter timeout. No renewal for a later node. A worker recomputes remaining at dispatch.
Use agent.Cancel for external and sibling abort, adapter deadline for timeout. Teardown can
outlast the execution budget. No waiting for a provider to voluntarily finish before signalling it.

For each agent only, require the caller's explicit grant. Issue one fresh adapter.Authorization
by pointer bound to decimal run ID, step ID, node ID, execution_index=serial, Claude_Code and
Deny_All. Never clone a fresh grant. Follow aicli/run.odin with NoTools, empty requested features,
no system prompt, optional caller model, exact executable and cwd, env only HOME from caller
and PATH=/usr/bin:/bin. Call adapter.run_claude_step with remaining deadline, result cap 4096,
stream cap 1048576, max_events 4096, empty sink and cancellation. Keep options, env, identity
and cancellation storage live through return. The pinned vendor/miko/claude/request.odin owns
the fixed argv, stdin encoding and disabled tools/MCP/persistence. session.odin and process/stop.odin
own child group shutdown, escalation, descriptor closure and reap. Never signal a recycled PID.
Only adapter reason None with full evidence, successful cleanup and valid text can publish.
Map Cancelled, Timed_Out and Out_Of_Memory to their specific codes, other unsuccessful outcomes
to failed. Always call adapter.free_step_outcome with the originating allocator. No retry.
No direct provider, process or network fallback. No claim that a malicious caller executable
honors these arguments or that an OS cleanup failure guarantees reaping.

## Proof and model obligations

Neon owns proofs/Flowrun.lean and design-review.md. Prove preservation from initialization
through arbitrary finite transition sequences, or equivalent composable lemmas with explicit
preconditions. Use mathematical naturals and relate the guards to the actual unsigned widths.
The proof is a specification checked against native behavior, with no new FFI.

| Invariant | Lean contract | Quint and native observations |
| --- | --- | --- |
| 1 | Issue implies Running, admitted and pending. Refusal preserves protected state. | Denial, invalid plan and inactive branch produce zero corresponding dispatches. |
| 2 | Issued serials are strictly increasing within a run, never reused after settlement. Pending to Live prevents reissuing the same job. Batch guard and increment preserve used <= limit <= 256 < 2^32. Remaining time is positive and bounded only under the two subtraction guards. | Log exact ticket sequence, used, admission, effect and refusal including at zero remaining and u64 clock extremes. |
| 3 | For 1 <= c <= 2 and n <= 8, indices stay below n, live cardinality <= c, live and done disjoint. Distinct successful writes commute. Only the last missing index enables the join and closing prevents a second join. | Compare every slot, index, batch cursor, ordered result and join count for both completion orders and multiple batches. |
| 4 | Only exact live ownership permits removal, at most once. Wrong owner is identity. A slot may be released once after return, never while borrowed. Distinguish revocation from physical release. | Exercise duplicate, wrong run, stale after reuse, teardown while borrowed and release counts. |
| 5 | Every terminal state is absorbing under every scheduler input, preserving cause, result and counters. | Apply successes, failures, issue, timeout and cancel after each terminal kind. |

Model in flowrun.qnt with independent safe predicate, small branching plan, at least three items,
widths one and two, two run IDs, limited budgets and finite symbolic outputs. Include issue,
success, failure, bad tickets, cancellation, timeout and late actions. Record op (init initially),
all action inputs, acceptance, effect and observables after each action. Keep history witnesses
for uniqueness and terminal stuttering independent of the transition guard. Include directed
named runs for rare paths. Map symbolic values to real plan inputs in an external Odin replay
package. Drive the actual production operations using only inputs, compare initial and every
post-state including effect ticket and result. Reject malformed traces, unknown operations,
missing observations, empty runs and trailing junk. Do not derive actual state from expected
fields. Model coverage does not establish JSON decoding, thread safety, allocator behavior,
OS signals or Miko correctness. Test these separately.

## Acceptance and evidence

Run focused checks in the foreground from the repository root. Use unique `.raven` scratch for
traces, logs and binaries. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME,
using a writable ODIN_BUILD_ROOT if needed. Use `mktemp -d "$root/run.XXXXXXXX"`, set TMPDIR,
TMP and TEMP there, isolate HOME, clean only that run. Use only synthetic fixtures. No external
requests or live credentials. Select the standalone Mach-O Quint 0.35.0 ahead of any Node shim
for Raven and direct calls. Provision the cached Rust evaluator offline. Fail on missing tools.
Keep exact commands, seeds, coverage counts, complete log paths and final statuses in tests.md.
No truncated, timed-out or skipped check counts as passing.

1. Review gate uses `.raven/raven lean prove odin/flowrun/proofs/Flowrun.lean` with successful
   axiom audit and session snapshot. Implementation check.py repeats proof, Raven Quint check,
   standalone test and seeded run with `--backend rust`, invariant safe, directed and random
   ITF replay (at least 100 nonempty random traces and positive per-case coverage).
   Preserve seed and failing trace, shrink reproducible divergences using Raven and keep
   minimized regressions in tests. Build and run native tests in debug and optimized mode with
   vet, bad memory failures and project custom attributes. Check compiler dependencies with
   the package design helper and run the actual linked odin/cmd/noko consumer. Coordinator
   owns full-suite integration. Never recursively invoke mise run test from check.py.
2. Compare whole (exit, stdout, stderr) byte tuples and independent fixture launch records,
   never substrings or output generated by the code under test. The example above costs four.
   Budget 2 stops before either child, 3 before join, 4 succeeds. Check exact JSON escaping,
   repeated items, eight items and ninth rejection, first and last index, concurrency 1 and 2,
   maximum text, oversized result, empty and non-UTF-8 results, short reads/writes and EPIPE.
   Exercise 256 issues and refusal beyond budget with a generated multi-wave plan.
3. Production CLI with an absolute offline scripted Claude fixture in a disposable directory.
   Assert exact pinned argv, env, cwd and stdin independently. Literal `ask` feeds agent A,
   scripted answer `green` selects equality to agent B, whose exact prompt must be `green`.
   B returns `done`, pass prints `done\n`. Change A to `red` and take fallback to a literal
   `stop`, stdout `stop\n`, only A launched. Reverse declaration order. Assert no unchosen
   effects. Also exercise explicit fail, failed process, tool request, malformed protocol,
   missing stop evidence and cleanup error without leaking output.
4. Use bounded fixture rendezvous proving two children overlap, release second before first,
   then invert. Require identical ordered join prompt and exactly one join launch. Require
   settlement of the faster failing second child to interrupt a stalled first. Test actual
   timeout, SIGINT, SIGTERM and SIGHUP after launch markers, ignored TERM, held pipes,
   no surviving fixture group, stable descriptor counts and no pending threads. Use bounded
   watchdogs with owned cleanup. Never accept watchdog expiry as application timeout.
5. For each denial assert empty stdout, exact diagnostic and exit, absent launch marker and
   zero injected calls. Include missing/partial consent, bad paths/model, malformed final
   node after an otherwise runnable agent, unsupported fields on untaken routes, escaped
   duplicates, null, invalid UTF-8, junk suffix, excess depth/size, cycle, dangling targets,
   ambiguous branch, shared worker, invalid join and unsupported Rust forms. Confirm existing
   inspect, serve help, AI help, PDF help and version bytes against independent goldens.
6. External API tests release/poison input after compilation and completion bytes immediately
   after settlement. Retain final output across run/plan destruction. Inject each allocation
   failure in turn and worker creation failure with a live sibling. Require exact cause,
   balanced counts, no leaked capabilities or stale publication, no new launches after stop.
   Exercise full ticket mutations one field at a time, duplicate and cross-run settlement,
   cancellation racing success, max clock boundary and terminal stuttering.
7. Before **each** negative control run its exact pristine case to completion and check its
   full oracle. Mutate a single observation in a fresh copy, e.g. used, ticket, branch output,
   index order or terminal cause. Require the specific replay mismatch at the predicted step
   and field with exact expected and actual values and designated exit. Also test rejection
   of a same-size wrong CLI result and a wrong launch record by the independent oracle.
   Compilation, parsing, missing input, unrelated assertion, crash or timeout cannot satisfy
   a semantic negative control. Never mutate approved files. Record the clean and mutant logs.
