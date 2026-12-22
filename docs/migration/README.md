# Noko migration program

The Odin port is incomplete. This plan uses the last pre-removal tree
`a5e62e1aa6e2420f1a24de437dcba95ebf516340` and Riela
`627cecc50f3877a9713f8f1dfd81c9e1d657236b`. The old command spelling,
file hierarchy, plugin ABI and serialized formats may change. Preserve the
operator's outcomes, authority boundaries, cancellation and recovery.
Never silently accept an unsupported operation.

Read the [recovery cases](recovery-cases.md) for history corruption,
suspended questions, oversized handovers, timer ownership transfer,
ambiguous writes, rerun provenance and review convergence.
Use them when designing, testing and reviewing each contributing package.

## Integration checkpoints

At `ef36ed0` the [workflow compiler and local bridge](../../odin/flowplan/review.md)
passed the full Noko suite. Reproduce the package checks with
`mise run test:flowplan`. The run covered 63 tests in each build mode,
1,000 replayed traces and an audit of 184 Lean theorems. The public
[consumer](../../odin/flowplan/consumer/main.odin) compares the bridge
with the existing local runner. R1 stays open until the CLI and GraphQL
handlers consume the same plan and reject malformed input before launch.

At `fd59054` the [runstate kernel](../../odin/runstate/review.md) passed
independent review. Its public consumer exercises replay and restart cuts
in memory.

At `a022432` the [Darwin journal](../../odin/runstore/review.md) passed
independent package review. Run `mise run test:runstore` to check the Lean
proof, dependency boundaries, both Odin builds, 1,000 seeded traces and
six directed replays. These exercise journal ownership, interrupted writes
and recovery after a lost acknowledgement. The public consumer also checks
contention across processes. R2 and R3 remain open until the writer and CLI
recover the same workflow across a process boundary. The queue below uses
the package names in [durable.py](../../scripts/migration/durable.py).
Each row may progress independently up to its first shared caller.

| Lane | Package order | Required check at the shared caller |
| --- | --- | --- |
| Authoring | flowplan → planhost → catalog | Inspect, validate, serve and run identical bytes. Malformed edges must cause zero launches. Editing a registered workflow during execution must leave the pinned revision unchanged. |
| Recovery | runstate → runstore → runhost | Kill the process on both sides of publication. Reopen with a fresh owner. A late reply cannot commit, an ambiguous effect cannot launch twice and fanout publishes in declaration order. |
| Providers | agentpolicy → codexturn → agentusage | Compare direct and workflow execution with the same grants. A denied provider never starts. Duplicate terminal events cannot duplicate accounting. |
| Subscription usage | agentquota | Compare offline provider fixtures at window boundaries. Distinguish unavailable, stale and zero. Keep subscription windows independent of per-turn costs. |

When planhost, runhost or codexturn modifies the same dispatch path, integrate
one reviewed change at a time. Rebuild the remaining candidates on the merged
caller. Check a denied launch and an interrupted authorized launch against
that same executable before accepting the combination. Persist the admitted
plan identity and route decision before dispatch. A changed catalog entry
or a different default provider cannot silently redirect a resumed run.
Recheck the combined paths with Neon after resolving overlapping changes.

## What an operator can use today

The integration at `ac6f1cb` includes explicit one-shot Claude Code execution
through Miko, local PDF info/pages/text, inspection of a local workflow,
a loopback read-only GraphQL view of one definition, and a finite local
workflow runner. The executable is `odin/cmd/noko/main.odin`. The example
`examples/workflows/fanout.json` exercises the local dialect. A successful
offline run does not establish a provider login, persistent scheduling,
an authoring registry or a production server.

| Decision | Evidence for the gap | Delivery and gate |
|---|---|---|
| Compile one plan for inspection, validation and dispatch | The current inspector and runner accept different projections | [R1](runtime.md). The same invalid input must fail before any launch from every surface |
| Recover local runs across process loss | An in-memory fanout ticket dies with its process | [R2–R3](runtime.md). Exercise fresh claims, abrupt loss, stale completions, unknown outcomes, ordered publication, watchdog and nested execution |
| Expand agents independently | Rust declares 14 vendor variants. Noko dispatches one concrete driver | [R4](runtime.md). Use Miko and test every advertised transport, streaming boundary, permission denial, cost counter, cancellation and recovery path |
| Persist work and make it searchable | No work graph or knowledge query in the current executable | [R5](runtime.md) and [work and search](surfaces.md). Recover committed events and rebuild the index from them. Test Japanese text, short terms, filters and removal |
| Serve domain operations | A single-file query cannot manage sessions | [R6](runtime.md). Share handler policy across CLI, GraphQL, events and local interfaces. Exercise authorization, concurrency, pagination and backpressure |
| Isolate remote execution | No local fallback can satisfy a remote-only grant | [R7](runtime.md). Reconnect, lease expiry and worker loss tests must show no duplicate effects |
| Restore integrations by operation | 60 binary directories, 22 plugin families, 43 skills | [Connector matrix](connectors.md). Deliver PDF and storage first. Then shared authentication, productivity, communication, social, marketing and Apple operations. Account for reads, writes, deletes and admin separately |
| Deliver operator interfaces | 42 CLI roots, including aliases. The Rust desktop was a prototype | [Surface matrix](surfaces.md). Use real domain services in terminal, voice, web and desktop. Share Emaki controls, keep platform rendering in Gekko |

[Postponed application work](deferred.md) assigns all 61 historical Phase 8 exclusions to 14 acceptance journeys.

## Work order and ownership

1. Freeze a runnable local baseline. Keep each Rust oracle tied to the
   pre-removal commit. Resolve input ambiguities and define typed operation
   results at the CLI boundary. Replace help suffixes with discovery from
   the same operation table used by dispatch.
2. Start the recoverable execution lane with a pure run-state model.
   Develop the shared compiler, provider admission and read-only connector
   fixtures independently. A durable host can initially accept the local
   dialect only. It must bind recovery to the exact immutable definition
   and its compiled semantics before accepting a new input dialect.
3. Persist claims and receipts with a recoverable commit boundary. Publish
   the catalog and its immutable revisions under D39. An append-only run
   journal can own attempt history while a rebuildable index serves queries.
   Never let a journal and an index independently authorize the same action.
   Expose status, cancellation, resume and explicit reconciliation. Verify
   interruption immediately before and after each durable boundary.
4. Add fanout recovery, nested calls, loops, deadline escalation and
   agent protocols. Expose read-only service views as each state becomes
   stable. Add writes only after the local operation rejects invalid grants
   and duplicate requests. The same rule applies to external plugins.
5. Bring up workspaces, managed MainBot tasks, knowledge and search on
   durable records. Advance connector families and operator surfaces in
   parallel against stable service interfaces. Add remote execution after
   local recovery and revocation are observable. A production UI must
   demonstrate a real operation and failure path on a clean profile.
6. Before cutover run user journeys across packages, exercise interrupted
   upgrades and rollback, check resources, and ship a clean bundled build.
   Keep a release gap list with named decisions. An unreviewed waiver,
   an unreachable handler or a pending integration blocks that capability.

## Reconciling historical evidence

[References](references.tsv) inventories 301 implementation-plan Markdown
files, 31 dispatch JSON files, 37 design documents and 67 command and user
documents. The index records content hashes, declared status, decision
references, heading and checkbox counts. Dispatch metadata describes earlier
work, never commands to execute. Earlier plan status and task counters can
contradict later code. Resolve each such conflict using the latest operator
decision, reachable behavior and a fresh observable test. Retain relevant
failure cases even when abandoning a historical design.

[Capabilities](capabilities.tsv) enumerates all 1,692 historical trace rows,
including the 1,375 frozen IDs and the expanded CLI inventory. Rust classified
843 as ported, 392 as replaced, 455 as excluded and two as remediated.
[Replacement gates](replacements.md) assign the remaining 394 exclusions outside Phase 8 to 16 checks.
The separate gap ledger contains 613 open, 182 fixed and 38 accepted issues.
These are historical inputs. Every item starts unverified in Odin until
paired with consumer evidence. For an exclusion check the stated reason
against current requirements. For a replacement demonstrate the user outcome
through the chosen operation. For a previous fix retain a discriminating
regression. For each still-open defect assess applicability before migrating
the affected code. Do not inherit a release waiver as proof of correctness.

The routes in both tables are text-based search hints. They can overlap
or require manual triage. See [consumer assignments](assignments.md) for
239 capability records, 31 issues, 17 command differences and 55 Riela
progress records with no route.
The optional comparative pass reads 1,117 Markdown, JSON and SVG
files from Riela. Inspect the Swift sources cited in the plans when comparing
semantics. For example, a stalled dispatch needs a durable receipt decision
even if a transport timeout looks retryable.

Reproduce with full history. Pass the sibling Riela checkout explicitly
when running the comparative scan.

```sh
mise exec -- python -B scripts/migration_inventory.py
mise exec -- python -B scripts/migration_inventory.py --riela ../riela
```

## Approval and integration

Use gpt-6.3-astra (codex-agent) only for the initial design. gemini-4-neon
(antigravity-agent) reviews the design and proofs and performs the final
review, blocking only on P0/P1 defects. claude-sonnet-5-6 (claude-code-agent)
revises rejected designs, repairs proofs, implements, tests and corrects
rejected implementations. All use medium effort.
Run Lean against the reviewed inputs, Quint with the Rust backend and
trace replay against production transitions. Require the pristine program
to pass, each mutant to fail at its intended check and restored bytes to
pass again. Exercise the public CLI, tracking allocator and optimized
build before integration. Recheck the tested source revision and submodule
pins. Merge verified increments into `migration/odin` without waiting for
unrelated features. Keep each remaining item open until the operation,
its negative cases and its consumer are all independently verified.

## Cross-checks for the next integration gates

[Historical issues](issues.tsv) retains the reason and the one-based table
line in `testdata/audit/gaps.toml` at the pinned tree. All 833 IDs must
remain unique. Review the 42 open major issues and the 27 previously
accepted blockers before exposing the affected boundaries. Preserve a
negative test for each applicable fixed defect. If a whole boundary has
been removed, record how its replacement eliminates the failure mode.
Text routing can miss the actual owner. Apply these decisions first.

| Owner | Historical evidence | Required observable result |
|---|---|---|
| Run store and audit writer | GAP-P705C-01, 03, 04 | Write through one verified handle. With contention, return a bounded failure and record it. Transient I/O leaves valid data available. Separate policy rejection from retryable failure. |
| Work and identity | GAP-STATE-05, GAP-P6C16B-01 | Derive authenticated authority from the host. An external edit cannot elevate a human entry to system origin. Check the returned diagnosis and unchanged durable state. |
| Authoring and service | GAP-FANOUT-01, 02 | A malformed fanout yields the same failing step and reason on the CLI and GraphQL. Assert zero dispatches. |
| Catalog and commands | [58 historical discrepancies](cli-differences.tsv) | Derive help, discovery and admission from the compiled catalog. Compare advertised and reachable operations in both directions. Cover the 47 missing paths and 11 unlisted leaves by operator intent, including session health, provider save, model inspection and event delivery. Retire duplicated ask and bot spellings where a shared operation serves them. |

[Riela comparison index](riela.tsv) records 1,117 design and implementation
documents at the pinned revision. Use the following comparisons as tests
for the new contracts.

* From `design-fanout-dependency-waves-and-change-evidence.md`, validate the
  entire graph before dispatch. Reject duplicated completions, cycles and
  accepted children with missing accepted parents. Retry a failed middle
  branch while retaining original indices and accepted siblings. A successful
  subprocess still needs reducer acceptance. Test the same sequence across
  process loss with a late completion from the previous owner.
* From `design-open-model-provider-routing.md`, separate provider identity
  from transport choice. Reject unsupported adapter combinations before
  launching Miko. Reject unknown routing fields explicitly to prevent a typo
  from silently choosing the default provider. Check that the selected route
  survives inspection, execution and usage reporting.
* For the current flow compiler, require a single decision for parameter
  projection under prefix, inherited restrictions after replacement, invalid
  input on non-agent nodes, and missing host callbacks. Check precedence with
  two faults at once. A review rejection keeps this stage open.

[Service and plugin decisions](service.md) map both P6 journals to ordered
consumer tests. Check the [line assignments](service.tsv) when reviewing a route.
