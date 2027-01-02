# R3-F3 standalone sliding fanout

First design. Read-only design review must explicitly approve this contract
before implementation. R1 owns compilation. R3 owns dispatch and settlement.
This lane ends at physical drain and standalone publication.

## Checked input

For `noko-plan-1` only, accept this additional closed form of
`transitions[i].target.fanoutDecl` on a fanout target.

```json
{"items":["left",{"param":"right"}],"concurrency":2,"window":true}
```

Require literal boolean true when present. Reject false, null, other types,
duplicates and unknown keys at their original locations. Require integer
concurrency 1 or 2 even for zero or one item. Accept 0 through 254 operands
per window and at most 254 window operands across the resolved graph.
Use existing text and parameter rules. Equal values have distinct indices.
Keep the 1 MiB source ceiling and all tighter tape, pool, binding, projection
and graph checks. Limit each resolved item and worker result to 4096 bytes.
Check every declaration including unused bases and unreachable edges.
Preserve role exclusivity, synthetic return arcs and cycle checks.

Without the key keep the original 1 through 8 items, concurrency through
`min(count,2)`, batch semantics and diagnostics. Reject the key in
`noko-local-v1`. Preserve existing public layouts, signatures, error codes,
wire bytes and legacy digest vectors. Add no command or alternate decoder.

## Ownership and integration

* In `flowplan/schema.odin` and `graph.odin` validate before indexing.
  Store a distinct window tag and checked range into a plan-owned flat span
  slice. Empty still has the tag. Never write window items to `Edge.items`.
  Extend inspection and execution through checked accessors for mode, count,
  lengths and borrowed text. Preserve source ownership and include the option,
  order and bindings in the existing revision and instance identity rules.
* Give only standalone `planhost/cli.execute_validate` and `execute_run`
  explicit window support through the shared `ph.open` compile and admission
  pipeline. Keep existing entry points default closed via an internal option
  and additive entry points. Never infer support from an agent grant.
  Reject unsupported opens before writes or dispatch, including catalog,
  durable runhost, review and service paths. Guard legacy projection too.
  Preserve strict and plain diagnostics, snapshot wipe and agent preflight.
* In `flowplan/local` project an invocation-owned companion table keyed by
  source step alongside the existing view. Check ranges, roles, pool capacity
  and exact counts before admission. Use the same execute body, bridge,
  prompt projection, recovery, usage and driver. Keep the companion paired
  with its plan through release. Reject missing or inconsistent metadata.
* Put the pure decision kernel in `flowcore/window.odin` and the runner
  binding in `flowrun/window_run.odin`. Expose checked decisions to an
  importing replay package. Keep mutation helpers private. Bind at source
  settlement, issue_ready, dispatch, reap and settle in the existing loop.
  Use the same scheduler serials, live tickets, terminal latch and jobs.
  Bypass batch opening, all_done and fixed result arrays only for tagged waves.
  Keep `MAX_ITEMS`, legacy ABI assertions and the two physical slots intact.

## Decisions and invariants

1. Before issuing a tagged source require room for source, all workers
   and join in `min(max_steps,maxIssues,256) - used`. Check used first.
   Fail with `step_limit` before starting that source on shortage. Prior
   steps stay charged. Recheck on each visit. Reserve this exclusive wave
   without double charging. Debit one per issued ticket including join.
   On source success record run, source serial as wave ID, worker, join,
   count N and capacity C before any child effect.
2. While running, issued indices form exactly `[0,next)`. They partition
   into live and committed indices. Maintain
   `done + live = next <= N` and `live <= C`. Issue only next into a free
   slot with fresh serial and remaining credit. Record assignment before
   start and consume start authority once. Reject duplicate assignment
   without launch or debit. Refused start fails without a phantom join.
3. Accept a receipt only for the exact live run, wave, worker step, index,
   serial and owning slot. Derive identity from the issued job. Child text
   has no authority. Acquire completion and physically join before slot reuse.
   Ignore stale, forged, repeated and revoked receipts without changing
   output, usage, credit or readiness. Commit valid success once by index.
   Refill available capacity on the next issue turn without waiting for
   siblings. Retain lower-index priority among observed ready jobs and
   check stop conditions before each launch. Apply the same decisions to
   synchronous workers.
4. Only a running wave with all N committed can consume its one join claim.
   Encode the existing compact JSON string array in input order into inactive
   storage. Publish only after complete encoding. For N zero supply `[]`
   immediately with no worker issue. Dispatch the actual join step once.
   Clear wave state before ordinary routing resumes. A later visit has a
   fresh identity.
5. Keep existing boundary precedence and recovery policy. The first terminal
   claim wins. Unrecovered failure, cancellation, timeout, allocation error
   or limit revokes further issue and publication. Signal all siblings,
   physically join every started job exactly once and discard late results.
   No partial array or successful continuation may escape a stopped wave.

Preallocate reusable result storage for the largest window before dispatch
using the caller allocator. Bound payload by `254 * 4096` plus fixed metadata.
Check multiplication, offsets, subtraction and narrowing before use.
Count actual escaped bytes with the existing encoder rules including brackets,
quotes and commas. Start at two bytes and check each increment against
`196633 - total`. Reject excess with `limit` before join readiness.
Never truncate. Borrow prompts and jobs until physical join. Wipe and free
owned buffers on every exit including partial construction. Failed compile
returns a zero owner.

## Acceptance evidence

Run actual debug and `-o:speed` Noko binaries. Assert exact exit, stdout
and stderr bytes for both commands. Pin validate revision, instance and
maxIssues independently. Check strict locations and plain run errors.
Use synthetic offline fixture executables through existing local grants.
Use bounded file barriers and event records with unique per-item markers,
start, return and reap evidence. Never infer overlap from sleeps.

* Hold item 0 until item 2 starts after 1 returns at capacity two.
  Keep 0 blocked through repeated refills. Require peak two, one start
  per index, one join and exact ordered bytes plus newline for 17 mixed
  operands including bindings, Unicode, quotes, controls and backslashes.
  Reverse completion schedules and compare bytes. Test equal values,
  capacity one, singleton, empty with a counted join and a 254-item wave.
* For a three-step shape require 19 credits for 17 items and two for empty.
  Test exact and one short under each budget independently. Assert zero
  launches on shortage at entry, invalid schema, bad references, denied
  grants and unsupported paths. Exercise 255, cumulative overflow, malformed
  option, numeric overflow, oversized source and item, exact escaped join
  ceiling and one byte over. Retain every legacy acceptance and rejection.
* Fail one actor while the other blocks. Cancel during refill and race
  cancellation with final success. Check terminal bytes, no further starts,
  no join after stop and no surviving children. Inject duplicate starts,
  wrong slot and each wrong ticket field, prior-wave and post-reuse returns
  through production decisions with a counting host. Sweep allocation
  failures, mutate released input and check ownership with a tracking allocator.

Prove in runnable Lean beside flowrun by induction over legal transitions
that issued indices partition as above, capacity holds and join consumption
is unique and implies full coverage, including zero. Check without admits,
new axioms or ABI changes. Test native arithmetic boundaries separately.
Model issue, start, settle, revoke, drain and join independently in Quint.
Check invariants and export deterministic ITF witnesses for empty, refill,
stale, budget, stop races and join. Include seeded exploration. Replay init
and every action through public production decisions using decoded inputs
only. Compare live identities, cursor, credits, ordered results, effects,
claims and phase. Require targeted mutants for batch waiting, overissue,
stale acceptance, completion order, double join and post-stop refill to
diverge at the intended step. Keep minimized regressions under tests.

## Proof and model status

`odin/flowrun/proofs/Window.lean` proves the four obligations by induction
over `Reach`. `odin/flowrun/window.qnt` holds the independent model, the
`safe` invariant and the named witness runs. Both are written from the
contract and still need their first checked run. The replay adapter and the
gate wiring are open. Known gap for the replay lane. `window_invariant` in
`window.odin` requires `done + live = next` and `joined` only while Running.
That fails after a drained stop and after a stop that follows the join claim.
The proof tracks dropped indices, so use `done + live + dropped = next`.

## Gate and handoff

Add `verify:fanout-window` to `mise.toml` and the test aggregate. Require
all evidence above, affected planhost tests, external import and private
visibility probes and pinned dependency checks before and after. Keep
flowplan independent of flowrun and provider imports out of the kernel.
Fail closed on missing tools, fixtures, witnesses or incomplete logs.
Resolve the build root with `python3 -B scripts/odin_paths.py` before HOME
changes. Use a private `run.XXXXXXXX` there for TMPDIR, TMP, TEMP and
isolated fixture homes. Separate build and trace directories under
`.raven`. Clean only owned scratch. No live providers, credentials,
user data, GUI, network or external services.

Verification owns these foreground commands and records each final status
and complete log path. The coordinator owns integrated `mise run test`.

```sh
git diff --check HEAD
mise run --jobs 1 verify:fanout-window ::: test:flowrun ::: test:flowplan
```

Kernel-only progress stays open. Report the last working operation,
first missing binding, fixture and failing input. Require both CLI paths
and independent review before acceptance. A dependent runstate lane must
persist reservations, cursor, child identities, ordered result references,
terminal and join claims and prove restart replay before durable enablement.
