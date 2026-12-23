# Read-only host console

First design. Implementation requires explicit approval from read-only design
review. All acceptance gates remain open.

## Scope and reference

Use Rust a5e62e1, the three console query rows in noko-surface catalog_rows.rs,
noko-graphql console.rs, noko-server console.rs and tests/integration/console.rs.
The counts route in overview.rs and its integration test are separate REST
work. Exclude them. Neither workflowInstances nor named workflow discovery
observes a serving controller.

Bound the Darwin binary to one trusted parent, one profile, one instance,
one workflow and one designated run per generation. Observe the local
GraphQL reader itself. Its counts measure admitted transport calls, never
workflow tasks. No fleet discovery, hot swap, launch, mutation or store scan.
No claim of full Rust parity.

## Authority and missing host integration

Gen_Serve already owns the actual servingadmission.State under mu. Its
runtime_server reads one confirmed receipt. runhost.session_read verifies
binding, revision and chain but supplies no workflow graph or update time.
Catalog detail has separate caller and snapshot checks. The servicemanifest
inspect and reader ceilings concern connectors. None grants console access.

Add an explicit console-only variant of the existing generation invocation.
Append `--console PROFILE` to the exact generation operands. Reject mixed
modes and invalid operands before binding. Require a separate private launch
frame with a dedicated console-read grant bound to PROFILE, G and N and a
fresh 64 lowercase hex bearer. Require exact framing and scope. Reject the
ordinary token line. The trusted parent must isolate credentials by profile
and rotate on restart. Never accept tokens in arguments or environment.
Mount only the three queries in this variant. Leave ordinary generation,
sessionStatus, catalog and every other profile unchanged.

Reuse the private control pipes, loopback listener, pinned transport,
Host and unique bearer checks, X-Noko-Generation, per-call principal,
runtimesession lifecycle and queue, start, read and finish gates.
Validate the grant before setup reads. Check the credential and generation
before queue. Check principal identity, scope, field and arguments before
consuming the one read ticket. No publication lookup, observation, inventory
request or store access on denial. No client path, profile, snapshot or
activity inputs. Keep all control, confirmation, expiry, deadline, call and
output limits. Never grant an extra read for nested fields.

Implement the missing parent interface first. The trusted launcher supplies
only safe definition metadata with the grant. Bind it once to this actual
controller before READY. For overview only, accept an optional inherited
private read pipe on a fixed descriptor reserved by the console launch
contract. Require explicit presence in the grant and validate pipe type,
direction and separation from control. After admission emit one bounded
`INVENTORY G K` request on private stdout for connection ordinal K.
Read one length-prefixed typed reply outside mu within the existing call
deadline. No new listener, process or control verb. Reject partial, extra,
oversize, malformed, duplicate or mismatched frames. Fence a desynchronized
channel. Keep generation control responsive throughout.

The trusted parent projects its current loaded graph and operation record
for that request from its own authorized local state. Require exact profile, publication revision, G, K,
instance, workflow, source and N binding. Include private receipt revision
and chain for a run. Compare with a fresh successful runhost.session_read
for ROOT and N. Derive sessionId from N and terminal state from the receipt.
Reject contradictory status or active steps on a terminal run. Require
host-sourced update time and step membership. Never infer execution from
a nonterminal receipt alone. Only an explicit complete observation of no
operations permits empty runs. Reject a reply for any earlier ordinal
even at the same publication revision. Never reuse a previous reply.
The parent is
trusted for graph, membership, step activity and time. The receipt cannot
prove those facts. This requires a cooperating launcher. No general
inventory producer exists in the current reader.

## Ownership and invariants

* `odin/consoleview` owns bounded typed values, publication and observation
  decisions, exact lookup and masking. Keep it independent of IO, GraphQL,
  store, CLI and providers. Expose production decisions for replay.
* `odin/consolehost` imports the domain and servingadmission. Own typed
  controller bindings, safe projection decoding and synchronous inventory
  reads. Inject narrow capture and confirmed-read callbacks. Keep handles
  private. New files in `odin/cmd/noko` compose runhost, the adapter and
  vendor/odin-graphql. Limit existing edits to opt-in parsing and routing
  through the existing gates. No global registry or dependency changes.
* Publish a complete owned value atomically. Require a nonblank fixed
  profile and nonnegative Int32 revision strictly above the last accepted
  one. Zero may be first. Never wrap. Validate canonical unique instance
  IDs and valid workflow IDs. Reject blank or padded IDs. Require exact
  key sets for definitions, metadata and controllers. Reject duplicates,
  extras, omissions, wrong workflow, rebinding and shared underlying
  handles even through distinct wrappers. Check before collapsing to maps.
  Preserve the previous value on any failure. Test two bindings in the
  domain even though the binary accepts one. Preserve definition order.
* Bind a stable controller owner to one identity. Under mu drain pending
  controls, apply existing time rules and take one immutable sample at
  the successful read grant. Require the actual current owner, generation,
  ticket and valid slot counts. Capture publication and controller together.
  Keep only existing bounded nonblocking control IO under mu. Drop mu
  before allocation, callbacks, store or inventory IO and GraphQL work.
  Recheck publication, owner, ticket and retirement after slow work before
  releasing data. Discard superseded results. Never take a second grant.
  One result uses one sample. Inventory is correlated to that request,
  without a distributed atomic snapshot guarantee.
* Retirement detaches only the matching generation. Late finish or retire
  cannot clear a successor. Replace by stopping and reaping before starting
  a higher G with a fresh credential. Keep profile and publication revision
  unchanged for generation-only changes. The parent owns history across
  launches. Never initialize a shadow controller from G.
* Limit each metadata or inventory frame to 16 KiB, identifiers to 128
  bytes, names to 128 bytes, each environment list to 32, steps and nodes
  to 32 each, transitions to 64 total and active steps to 32. Validate
  UTF-8, closed tags, canonical identifiers and all lengths before copying.
  Reject unknown keys, unsafe text, broken references and excess capacity.
  Preserve explicit host truncation flags. Never silently trim. Check all
  arithmetic, decimal conversions and GraphQL Int bounds. Keep runtime_limits.
* Use fixed owned publication storage through worker join. Borrow the
  controller and callback context only within that lifetime. Copy reply
  fields into checked request storage before reuse. Release partial results,
  descriptors and arenas on every exit. Fence before join and wipe grants.

## Query contract

All roots and fields are non-null except those marked `?`. Lists have
non-null elements. Each payload begins with profile String and revision
Int. Counts are Int. Flags are Boolean. Other scalar fields are String.

| Catalog operation | Query | Payload and remaining fields |
| --- | --- | --- |
| GraphQl.console.instances | consoleInstances | ConsoleInstanceListPayload with items [ConsoleInstance] |
| GraphQl.console.instance | consoleInstance(identity: String!) | ConsoleInstancePayload with item ConsoleInstance? |
| GraphQl.console.ops-overview | opsOverview | OpsOverviewPayload with instances [ConsoleInstance], workflows [OpsOverviewWorkflow], workflowsTruncated, runs [OpsOverviewRun], runsTruncated |

Match identity exactly. A miss retains profile and revision with null item.
Use the same ConsoleInstance projection everywhere.

* ConsoleInstance has id, workflowId, sourceId?, sourceKind? (directory or
  package), isDefault?, enabledAtLaunch?, name?, status, statusDetail,
  active, generation?, admissionOpen?, running, queued, environmentVariables
  and requiredEnvironment.
* A known unstarted or stopped controller gives `stopped`, `no active generation`,
  false, null generation and admissionOpen, and zero counts. Missing evidence
  fails. A live controller gives `running`, `admission open` or
  `admission closed`, true, decimal G, actual openness and actual counts.
  A successful single-slot query sees itself running and zero queued.
  Closed admission blocks new starts. Stopped and queued views require
  direct controller tests outside the querying slot.
* ConsoleEnvironmentVariable exposes sorted keys as name, isSet true and
  masked `********`. ConsoleRequiredEnvironment preserves required order
  with name and present? true for a configured key and null otherwise.
  Missing resolution yields an empty list. Accept names only. Never read
  ambient values or admit configuration, paths, arguments or raw values
  into metadata, persistence, diagnostics or output.
* Preserve inventory order throughout. OpsOverviewWorkflow has sourceId,
  name, workflowId, scope, sourceKind, entryStepId, managerStepId?, steps,
  nodes and stepsTruncated. OpsOverviewStep has id, nodeId, role? and
  transitions. OpsOverviewTransition has toStepId, label? and
  fanoutJoinStepId?. OpsOverviewNode has id, kind?, role? and addon?.
  OpsOverviewRun has instanceId, sessionId, workflowId, status,
  currentStepId?, activeStepIds and updatedAt.

Use execute_single_json. Split the Rust combined query into single roots.
Reject aliases and multiple roots. Transport refusal gives 401
UNAUTHENTICATED. Keep pinned validation and authorization errors. Map
missing publication, invalid observation and absent or failed inventory
to resolver failure with no partial data. The pinned Failed case emits
RESOLVER in place of Rust CONSOLE_UNAVAILABLE. Preserve engine limit and
internal failures. Never echo input. Inventory failure alone leaves list
and lookup independent.

## Acceptance and handoff

1. Add a runnable pinned Lean theorem over the publication decision.
   Prove acceptance implies validity and strict revision growth from any
   prior publication. Prove rejection preserves the whole prior value.
   Exercise first zero, equality, decrease and Int32 maximum. No admits or
   new axioms. This proves neither host provenance nor native memory safety.
2. Model publication, grant, queue, start, close, confirm, expiry, read,
   inventory completion, retire, replacement and late finish in Quint.
   Record init and all action inputs. Require deterministic witnesses for
   success and refusal. Replay decoded inputs through public production
   decisions from a separate consumer. Compare every observable at init
   and each step including effects, revision, generation, counters and
   read count. Require mismatches for equal revision acceptance, aliased
   binding, bypassed grant, invented counts, stale completion, old retire
   clearing new and missing inventory becoming empty. Reject vacuous traces.
3. Port Rust publication, real generation, authority, redaction, missing
   identity and refreshed overview regressions. Check every invalid mapping
   and rollback, mask length, sorted keys, required true and null, optional
   fields, capacity edges and overflow. Drive the actual controller through
   idle, queued, running, close during run, expiry, stop and replacement.
   Compare with control ACKs. Block inventory deterministically while
   retiring or republishing. Assert progress and no stale result. Count
   zero host reads on denial. Check allocation failure and leak-free cleanup.
4. Use one harness for debug and `-o:speed` real noko binaries. Drive
   private pipes and authenticated loopback with synthetic confirmed
   stores. Parse actual nested selections through transitions, nodes,
   environment and active steps. Check present and missing identities.
   Change parent inventory between calls at fixed revision and verify new
   request ordinals and results. Test absent, failed, empty, replayed and
   receipt-mismatched inventory. Observe QUEUED and ACK counts, closed
   refusal, reopening and a changed generation after supervised restart.
   Fail on fabricated activity, old credentials, cross-profile or ordinary
   bearer access, invalid grants, client snapshot inputs or any sentinel
   in responses, errors, stdout or stderr. Include secret-value and
   /private/path in rejected synthetic inputs. Never print failing payloads.
5. Check public imports from an external consumer and transitive boundaries
   with the package deps helper. Require the adapter to import the domain.
   Exclude host and vendor imports from the domain. Keep pinned checks
   mandatory. Consolidate builds in mise.toml under
   `verify:console-observation` and include it in test. Preserve
   `verify:service-generation` and existing proof and replay gates intact.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP
and synthetic fixtures. Separate build and trace directories under
`.raven`. Clean only owned scratch on exit. Retain failing seed and trace.
Shrink and replay a regression before checking it into tests. No user
state, UI, providers, real secrets or external services. Bound and reap
all children. Missing prerequisites or incomplete logs fail the gate.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:console-observation ::: verify:service-generation`.
Record final status and complete log path for each. The coordinator runs
`mise run test` on integration. Report proof, replay and binary evidence
separately. Keep acceptance open for any missing behavior.
