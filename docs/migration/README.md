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
For current operation mappings and acceptance scope, see the [operation crosswalk](current-operation-crosswalk.md).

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

## Operator surface at the historical checkpoint

This section describes the checkpoint at `14d2441`. The executable starts in
[main.odin](../../odin/cmd/noko/main.odin). Build it on macOS with
`mise run build:noko`. The result is `.raven/bin/noko`. The build first compiles
the pinned Hako SQLite library and never links the system SQLite. The workflow
catalog, event ledger and memory store use that library. This section does not
claim that the full suite or the migration has passed.

### Usable CLI outcomes

| Area | What works | Authority and limits | Source and tests |
|---|---|---|---|
| Workflows | Inspect, validate and run a local file. A separate `review-run` drives a review workflow | Agent steps and review drivers need an explicit launch grant | [runner](../../odin/planhost/cli), [example](../../examples/workflows/fanout.json), [test](../../tests/workflow_run.py) |
| Durable runs | Run with `--store`, then status, cancel, resume, continue, rerun and model or profile selection. One-call child runs and guarded local Git finalization also exist | Resume, continue and rerun repeat the grant when they launch. Child runs use pass steps at depth one. Git finalization moves one fixed local branch and never pushes | [runhost](../../odin/runhost), [check](../../odin/runhost/tests/check.py) |
| Sessions | Status, result export, event pages, diff, family, lineage and a terminal view | Reads confirmed records from a private store | [session source](../../odin/runhost/session_darwin.odin), [event tests](../../tests/session_events) |
| Agent turns | One-shot Claude Code or Codex, protocol profiles and offline quota inspection. Durable profiles are `claude`, `codex` and `agy` | Explicit launch, executable and path or model grants. This build refuses public `--http` endpoints | [aicli](../../odin/aicli), [profile tests](../../tests/launch_profiles) |
| Catalog | Initialize, import, update, restore, delete and read immutable workflow revisions | Private directories from the environment. Catalog `run` launches nothing and refuses agent steps | [catalog](../../odin/catalog), [CLI check](../../odin/catalog/check_cli.py) |
| Work and knowledge | A durable work board with hierarchy, links, comments and signed handover. Notes, versioned memory, topic policy and local lexical search | Writes need their explicit options. Search reads only stores you name | [work CLI](../../odin/workcli), [memory check](../../tests/memory/cli_check.py), [search](../../odin/searchcli) |
| Events and documents | A local event ledger, local PDF reads and document detect and convert | Cron sources and routines fire while `noko events serve` runs ([schedules](noko-schedules.md), not yet built or checked). No network delivery. Document reads need authorization | [events](../../odin/cmd/noko/events_darwin.odin), [documents](../../odin/documentcli) |
| Local setup | Profile config, environment, doctor and version | Offline checks of the current process. No daemon is contacted | [localconfig](../../odin/localconfig), [tests](../../tests/localconfig) |
| Service declarations | `service discover` lists shipped or private-root declarations | Discovery executes nothing and grants nothing | [source](../../odin/cmd/noko/service_main.odin), [tests](../../tests/service_manifest) |

### Local store examples

Run these from the repository root. Set `ROOT` to an existing absolute
directory that you own, with mode 0700 and no links. Store checks may also
reject ACLs. The run id is a positive decimal.

```sh
.raven/bin/noko workflow run --store "$ROOT" --run-id 7 examples/workflows/fanout.json
.raven/bin/noko workflow status --store "$ROOT" --run-id 7
.raven/bin/noko session status 7 --store "$ROOT" --output json
```

Catalog commands use `NOKO_CATALOG_CONFIG` and `NOKO_CATALOG_STORE`, or their
`_FD` forms. Both select private directories. File operands also need
`NOKO_CATALOG_PROJECT` or its `_FD` form. Run `noko workflow catalog --help`
for the exact verbs.

Use `noko workflow model --help` for the profile and model choices supported
by the current build. `noko workflow model inspect --store "$ROOT" --run-id 7`
shows the sealed selections and dispatch history. A selection never grants a
launch. Supply the matching launch grant when resuming an active run.

### Loopback GraphQL modes

Each mode below binds only to loopback. Each reads a 64 character lowercase hex
token and a newline on stdin. Requests send it as a bearer. There is no remote
listener or production server.

```sh
.raven/bin/noko workflow serve --runtime 7 --store "$ROOT" --once < "$TOKEN"
.raven/bin/noko workflow serve --control 7 --store "$ROOT" --once --allow cancel --if-revision "$REVISION" < "$TOKEN"
.raven/bin/noko workflow serve --session-diff 7 8 --store "$ROOT" --once < "$TOKEN"
.raven/bin/noko workflow serve --catalog --once --read < "$TOKEN"
```

| Mode | Outcome and limit | Source and tests |
|---|---|---|
| `--runtime` | One read of session status. `--events` or `--models` selects another read | [source](../../odin/cmd/noko/runtime_serve_darwin.odin), [test](../../tests/graphql_runtime/check.py) |
| `--control` | One cancel, resume or continue at a checked revision. Continue requires the launch grant. Resume needs it to launch | [source](../../odin/cmd/noko/control_serve_darwin.odin), [test](../../tests/graphql_control/check.py) |
| `--session-diff` | One comparison of two saved runs. No writes or launches | [source](../../odin/cmd/noko/diff_serve_darwin.odin), [test](../../tests/graphql_diff/check.py) |
| `--catalog` | Bounded catalog requests under explicit read, source, author or delete rights | [source](../../odin/cmd/noko/catalog_serve_darwin.odin), [test](../../odin/cmd/noko/catalog_server_darwin_test.odin) |

Other hosts serve one workflow file, one work topic list, a trusted-parent
runtime generation or one service catalog read. Their sources are
[file API](../../odin/flowapi), [work](../../odin/cmd/noko/work_serve_darwin.odin),
[generation](../../odin/cmd/noko/generation_serve_darwin.odin) and
[service](../../odin/cmd/noko/service_serve.odin).

### What root help lists

Root `noko --help` renders the [operator registry](../../odin/operator/operator.odin).
Its 159 earlier entries keep their positions. The next 22 describe [Google
Service](../connectors.md#google-service) commands with exact operation grants.
Alongside the other registered command families, it advertises the `--catalog`,
`--runtime` (including `--events` and `--models`), `--generation`, `--control` and
`--session-diff` hosts, `workflow continue`, the file server, `work serve`,
`service discover` and `service serve`.

The `--control`, `--session-diff` and `--runtime` modes have their own `--help`.
`service discover` and `service serve` have no `--help` route that exits 0.
Invalid arguments print usage to stderr and exit 2.
The [registry check](../../odin/operator/tests/check.py) covers root discovery.
It does not prove that every subcommand routed by
[`main.odin`](../../odin/cmd/noko/main.odin) is listed.

### Command help and agent guides

`noko help COMMAND` and `noko COMMAND --skill` print an embedded guide for each
top-level command, and `noko model --help` and `noko workflow --help` print their
whole grammar ([design](noko-help.md)). The [guide checks](../../tests/help_guides/check.py)
exercise the built command, compare the guide index with the registered
commands and test the failure cases. For a connector, inspect its guide and
the specific operation's account and grant requirements.

### Offline checks and live access

Help, validation, store reads, tests with fake providers and offline quota
inspection do not show that a provider login or account works. Live access
needs a separately authorized launch against a real provider. A historical
interface in the inventory is not a command in this binary. A pending
interface below was pending at this checkpoint.

### Open gaps at that checkpoint

| Decision | What is still missing | Delivery and gate |
|---|---|---|
| Compile one plan for inspection, validation and dispatch | Shared admission across every CLI and GraphQL surface is not yet accepted | [R1](runtime.md). The same invalid input must fail before any launch from every surface |
| Recover local runs across process loss | Durable commands exist. Acceptance of every recovery case is still open | [R2–R3](runtime.md). Exercise fresh claims, abrupt loss, stale completions, unknown outcomes, ordered publication, watchdog and nested execution |
| Expand agents independently | Several drivers exist. Parity with the 14 Rust vendor variants is incomplete | [R4](runtime.md). Use Miko and test every advertised transport, streaming boundary, permission denial, cost counter, cancellation and recovery path |
| Persist work and make it searchable | A work board and lexical search exist. The full work graph and knowledge query outcomes are not accepted | [R5](runtime.md) and [work and search](surfaces.md). Recover committed events and rebuild the index from them. Test Japanese text, short terms, filters and removal |
| Serve domain operations | Narrow loopback hosts exist. There is no general session and domain service | [R6](runtime.md). Share handler policy across CLI, GraphQL, events and local interfaces. Exercise authorization, concurrency, pagination and backpressure |
| Isolate remote execution | No local fallback can satisfy a remote-only grant | [R7](runtime.md). Reconnect, lease expiry and worker loss tests must show no duplicate effects |
| Restore integrations by operation | Service discovery does not restore the 60 binary directories, 22 plugin families or 43 skills | [Connector matrix](connectors.md). Deliver PDF and storage first. Then shared authentication, productivity, communication, social, marketing and Apple operations. Account for reads, writes, deletes and admin separately |
| Deliver operator interfaces | A CLI and terminal view exist. Voice, web and desktop remain pending. History had 42 CLI roots including aliases, and a prototype Rust desktop | [Surface matrix](surfaces.md). Use real domain services in terminal, voice, web and desktop. Share Emaki controls, keep platform rendering in Gekko |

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

Use gpt-6.3-astra (codex-agent) only for the initial design. claude-opus-5-6
(claude-code-agent) reviews the design and proofs and performs the final
review, blocking only on P0/P1 defects. A separate claude-opus-5-6
design-revision step revises rejected designs and repairs their proofs; it
never approves its own work. claude-sonnet-5-6 (claude-code-agent)
implements, tests and corrects rejected implementations. All use medium effort.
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
