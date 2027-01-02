# R6 local review loop reads

First design. Keep implementation blocked until independent read-only
design review explicitly approves this contract. Apply [R6](runtime.md#r6-expose-the-same-operations-through-a-bounded-service),
the [runtime host](graphql-runtime.md) and [durable review](noko-review-persist.md).

**Publication invariant.** Every returned value must come from the same
confirmed read interval for exactly the selected, authorized runs. Each
run must replay at its granted revision. One failed check discards the
whole response. A denied document opens no store. A spent request can
never grant another read.

## Reference and scope

At Noko `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`noko-graphql/src/loop_views.rs` requires read scope and an explicit
baseline. `src/composition/graphql_views/loops.rs` loads both sides under
viewer scope. It joins review receipts with accepted outputs and checks
authored gate and step matches for listings. It filters before limiting
and counts all gates in retained sessions. Evidence uses
`project_evidence(snapshot, &[])`. The diff compares decision arrays.
`noko-loop/src/supporting.rs` defines the traversal. Its separate cost
aggregator and regression score are outside these roots.

`noko-loop/src/gate.rs` parses historical output for display. Malformed
or blocked acceptance can become NeedsWork. Local review journals carry
different evidence. Use replayed role completions only. Never parse a
reply as policy, infer rejection from failure or promote approval to
acceptance. This is a typed local subset of the historical JSON API.

## Launch and authority

    noko workflow serve --loop-views DEFINITION ID@REV [ID@REV ...] --store ROOT --once
    noko workflow serve --loop-views --help

Add one leading selector branch in `odin/cmd/noko/main.odin` after
existing catalog precedence. Put the Darwin mount in new command files.
Preserve all other dispatch, help bytes, control behavior, public inventory
and operator listings. Mode help exits 0 offline. Require exact order,
one absolute private root with runhost spelling, one 64 lowercase hex
source digest and 1 to 8 distinct positive canonical decimal u64 run IDs.
Require canonical revisions in 1 through 4096. Reject mixed modes, extras,
duplicates and malformed operands with exit 2 before stdin, bind or IO.
No environment grants or default store.

Use the unchanged `oneshot_run`, `oneshot_close`, `runtimesession` and
pinned `vendor/odin-graphql` transport executor. Arm the 60 second limit
and 61 second hard alarm before blocking. Read 64 lowercase hex bytes,
LF and EOF from non-tty stdin. Verify IPv4 loopback on port zero. Print
only `http://127.0.0.1:PORT/graphql` and LF. Spend the attempt before
serving. Require one exact Host and one matching bearer with the runtime
full length check. Return 401 on failure. Keep startup exit 1 and timeout
124. Close listener before service and wipe the token on orderly exit.

Freeze a read-only principal for the launching local UID, root, definition
and revision map. Only this principal address has the four query grants.
Local ownership requires a known UID and runhost private file checks.
There is no remote owner table or implicit all-owner access. Reject unknown
owners and missing grants. Check principal, kind, field, coerced arguments,
workflow and membership of every operand before any IO. Lists cover only
the explicit map. Never enumerate the store or discover a baseline.

Use `gql.mount` and `gql.execute_json` in the one-request executor.
`execute_single_json` forbids aliases. Keep the runtime single dispatch
for the entire operation. Let the pinned engine plan every operation,
coerce variables and defaults, expand fragments and authorize all roots,
including skipped and unselected ones. Never short circuit on a prior
allow. Recheck each resolver. Only included resolvers may demand data.
No second parser. Keep `flowapi.service_limits()` including 32 KiB body,
8 KiB document, 1024 tokens, depth 12, 128 selections, 32 expansions,
32 aliases, 8 roots, 128 container entries, 512 input nodes, 2048 result
nodes, 4096 projected nodes and 64 KiB encoded response.

## Public values

    query Compare($id: String!, $base: String!, $n: Int!) {
      current: loopEvidence(sessionId: $id) {
        sessionId revision workflow status steps { stepId executionId status }
        gates { decision stepId executionId }
      }
      loopSessions(limit: $n) { sessionId status gates { decision } }
      loopWorkflowStats(limit: $n) { sessions gates }
      loopEvidenceDiff(sessionId: $id, baselineSessionId: $base) {
        path before after
      }
    }

All results, members and list items are non-null except missing diff
sides. IDs and revisions are canonical decimal Strings. Workflow is the
granted definition digest verified against sealed source. Labels are
fixed Strings. Counts and compiled step indices are Int.

* `loopEvidence` requires one session ID. Return the fields shown.
  Steps are closed role receipts in numeric closure revision order.
  Use the bound step index, ticket serial as execution ID and receipt
  disposition name from runhost as status. A live reservation adds no closed row. Session
  status is `incomplete` without a terminal and the runhost cause name
  otherwise. A confirmed initial head has empty steps and gates.
* Gates are successful Complete records in commit order for Review
  with verdict `passed` or `rejected` and Accept with verdict `accepted`.
  Use the corresponding closed ticket and step. Require terminal
  Succeeded and replayed gate acceptance for Accept. Preserve prior
  rejections after repair. Verify, Repair, invalidation, lost replies and
  failed closures add no decision. A pass alone leaves acceptance open.
* `loopSessions` returns the same session fields except steps.
  Both list and stats accept optional String `workflow`, `status`,
  `gateDecision` and Int `limit`. Null means omitted. Require exact
  workflow grant and known labels. Match status and any matching gate
  together. Keep all gates of matching runs. Sort by numeric ID ascending
  and then limit to 1 through 50, default 50. This replaces historical
  creation time order. Monotonic start times cannot order different boots.
  `loopWorkflowStats` returns session count and sum of gate lengths on
  that same page. No matches give an empty list and two zero counts.
* `loopEvidenceDiff` requires baseline and candidate IDs. Require equal
  definitions, role mappings, verifier contracts and convergence limits.
  Compare baseline gates to candidate gates. Allow self comparison.
  Skip equal subtrees. Walk arrays by numeric index and objects by sorted
  union of keys. Escape tilde then slash as `~0` and `~1` in pointer
  segments. Emit one change per unequal leaf or missing whole subtree.
  Return path and canonical compact JSON Strings for present sides with
  sorted object keys. Use null for absence. Never sort finished pointers.

Cap each run at 128 closed rows and 128 gate rows and each diff at 128
changes. Check sizes, sums and allocations before appending. Reject
overflow or any engine budget breach without a prefix. Historical owner
identities, authored workflow and gate names, wall times, recovery,
severity and finding text, artifacts, costs and full manifests remain
open. Reject unsupported fields or filters explicitly. Never substitute
zeros, synthetic verdicts or empty evidence for unavailable data.

## Read interval and failures

Keep bounded decisions, projection and diff in `odin/loopviews` using
value types without host imports. The command owns schema, grant, request
state and conversion. Add only a local review read in `odin/runhost`.
Reuse runstore codecs and existing replay. Leave transitions, topology,
formats, logs, models, dependencies and other lanes unchanged.

1. Keep authorization free of store effects. At first resolver entry
   after engine preflight call `rs_check` once. Require its success and
   `rs_dispatch` with live borrow and zero prior dispatches. Open one
   nonblocking shared lease on the existing permanent `owner.lock` as
   in session diff. Pin root and lock identity. Read only demanded IDs
   under that grant. Validate both diff operands before loading either.
   Memoize confirmed values only within this live interval. Repeated
   aliases share that work. Skipped roots never expand the read set.
2. Check private owner, mode, device, ACL, exact names and no-follow
   descriptors before consuming bytes. Pin host and run directories,
   binding, receipt, review header, source and selected journal. Decode
   the initial receipt first. Return typed `InvalidReceipt` only for
   malformed receipt bytes or invalid intrinsic fields. Stop there.
   Missing or denied files are unavailable. A valid receipt at a different
   revision is stale. Binding, identity or head disagreement is a separate
   mismatch. Never repair, acquire a writer, claim, resume, sync or launch.
3. Require `decode_binding_review`, recomputed policy, exact receipt
   binding and ID, matching review header and valid limits. Hash the
   bounded frozen source, compile it and check the four role steps.
   Require Review magic and at most `REVIEW_MAX_IMAGE_BYTES`.
   Run `runstore.review_replay_image` with independent workspaces and
   runhost's `review_reader` for referenced payloads and findings.
   Bound replay to 4095 frames per image. Reuse two cleared workspaces
   across runs. Repeat the checked read under the lease for confirmation.
   Require exact header, revision, chain and terminal agreement. Fold
   only frames decoded from that same validated image. Reject pending,
   torn, ordinary, corrupt or unverifiable state. Never use inspection
   alone or trust serialized flags.
4. Hold the lease through engine encoding into a private response.
   Recheck every demanded pin, byte content, reference, revision and
   lock ownership under the common fence. Require successful cleanup
   and accepted `rs_settle(true)` with the same live borrow before
   returning bytes to transport. This assumes cooperating local writers
   and promises no freshness after release. An empty selection reads
   nothing. Any failure poisons the batch. Destroy provisional output,
   settle an outstanding grant unavailable and refuse further use even
   if ownership returns. A refused settlement never publishes.
5. Keep typed causes internal. Use fixed engine validation, FORBIDDEN
   or resource errors and RESOLVER with null data for unavailable reads.
   Suppress partial data and dynamic diagnostics. Expose no local paths,
   prompts, bearer, provider text, findings or raw store bytes in summaries,
   errors or logs. Borrow schema through execution and arguments only
   during callbacks. Copy selected values to the checked resolver arena.
   Free and clear private buffers, plans and descriptors on all exits.
   Transfer only the final response to transport. Disconnect spends the
   attempt. Hard exit relies on kernel cleanup and adds no orderly release.

## Acceptance and integration

Create `tests/graphql_loop_views` and wire `verify:graphql-loop-views`
into the mise test aggregate. Require pinned prerequisites and fresh
debug and `-o:speed` CLI binaries, external Odin consumers and tracked
allocators in both modes. Fail on leaks, bad frees, missing fixtures,
skips or incomplete logs. Check transitive imports with the package
helper. Forbid command, runhost, runstore, flowapi and vendor imports
from the pure package. Compile positive public calls and negative private
access probes. Keep existing runtime and package gates intact.

* Build synthetic durable runs with real `runhost.review_execute`,
  deterministic local hooks and actual runstore files. Use a real pinned
  Hako fixture alongside them to check isolation. Hako supplies no review
  facts. Reopen after producer exit. POST the example and individual
  selections to fresh public listeners. Compare complete decoded values
  with independently authored fixture expectations. Check unchanged
  bytes and names after reopening. Count actual IO at the adapter boundary.
* Use IDs 2 and 10 for a repaired run with rejected, passed, accepted
  and a clean run with passed, accepted. Expect totals 2 and 5.
  A rejected filter or limit one gives 1 and 3. Add an initial head,
  a pass before Accept, repeated rejection stop, invalidation and an
  interrupted dispatch. Check zero matches and equal arrays. Compare
  initial to clean for additions at `/0` and `/1`, then reverse for
  removals. Check exact changed leaf order and values on repaired runs.
  Exercise indices 2 and 10 and escaped keys separately in pure tests.
* Cover both diff directions with an unknown owner, ungranted baseline,
  different contract, mismatched source and stale revision. Mix allowed
  and denied roots through aliases, fragments, skipped fields and other
  operations. Require zero reads on preflight denial. Test variable
  defaults, wrong types, duplicate keys, mutations, bounds at and beyond
  limits, bad framing, Host and bearer, listener exhaustion and timeouts.
  Verify unchanged default help and control routing.
* Corrupt the first receipt and assert the precise cause and no later
  read. Separately swap valid receipts, damage seals and payloads, hold
  a writer, replace pins and lose ownership after projection. Force failed
  settlement, allocation failure, cancellation and a second alias after
  failure. Require no published prefix or retry. Scan responses and both
  streams for synthetic sentinels. Reap every child.
* Run a checked Lean theorem beside the package. Define publication over
  a list of demanded IDs and a grant map. Prove by induction that success
  implies exact membership and revision agreement for every row, both
  comparison operands covered, live final fence and successful settlement.
  Prove poison is absorbing and page totals bounded by 8 times 128.
  Run concrete positive and negative evaluations against native vectors.
  Audit axioms and reject proof holes. This does not prove filesystem IO.
* Model admission, demand, replay outcome, loss, settlement, publication
  and release in Quint. Record operation and inputs from init onward.
  Require directed witnesses for each refusal and success above at the
  decision boundary plus seeded Rust simulator traces. Replay inputs only
  through production decisions and real runtime transitions. Compare
  admission, demanded set, read counts, borrow, poison, settlement,
  publication and release after every step. Require nonempty coverage.
  Mutate baseline membership, revision equality, final ownership and
  second dispatch separately in isolated copies. Require pristine pass,
  targeted semantic divergence and restored pass. Reject malformed traces.
  Preserve seeds and minimize real divergences under tests.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before isolating HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP
and fixture data. Clean only that run. Separate fresh build, trace and
log directories under `.raven`. Use owned foreground checks and bounded
loopback children only. No live providers, personal data, external services,
interactive UI or user workspaces.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:graphql-loop-views ::: verify:graphql-runtime`.
Record source revision, complete log path and final exit for each.
The coordinator owns integrated `mise run test`. Keep independent review
open until evidence exists. No checks are claimed by this design.
