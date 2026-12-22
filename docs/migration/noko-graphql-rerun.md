# Bounded GraphQL rerun and confirmed lineage

First design only. Independent read-only design review must explicitly approve
this contract before implementation. Keep the [durable rerun](noko-rerun-evidence.md)
and [control](noko-graphql-control.md) contracts and their gates intact.

## Local surface

Add two exclusive Darwin forms in the existing workflow serve dispatch.

```text
noko workflow serve --rerun --once --allow rerun --if-revision R --store ROOT --run-id C --from-run P --from-step S GRANT
noko workflow serve --lineage C --store ROOT --once
```

Require exact order and exhaustion. Reuse control revision bounds and
runhost rerun and lineage parsing. Require distinct canonical positive IDs,
an exact step ID and an absolute private root. For this bounded write require
the complete local fixture grant `--authorize-launch --claude EXE --workdir DIR --home HOME`.
Restrict writes to parents sealed for that grant. Keep grant-free CLI reruns
unchanged. Reject mixed modes, repeats and bad tails with usage exit 2 before
stdin or bind. Leave discovery IDs, launch, catalog, ordinary sessionStatus,
--control, --events, --session-diff and all other routes unchanged.

| Mode | Sole allowed root | Required String! arguments | String! result |
| --- | --- | --- | --- |
| rerun | mutation `workflowRerun` | parentId, childId, fromStep, ifRevision | confirmed child ID |
| lineage | query `sessionLineage` | childId | compact JSON of the CLI lineage object |

Compare coerced strings byte for byte against local operands. Never parse
client strings into launch instructions. No caller shell, argv, files, grant,
credentials, workflow, input, override or history. Read authority cannot
derive. A bearer alone cannot grant launch. Scope each fresh principal to
one server generation, mode and immutable local tuple including the store
and fixture. Reject foreign pointers, stale generations and retired rights.

## Admission and ownership

* Compose in new files in `odin/cmd/noko`. Reuse runtimesession and the
  control one-shot transport. Require synthetic stdin token framing as in
  control, exact loopback Host and bearer, ephemeral IPv4 loopback and the
  same deadline and hard stop. Spend the attempt before framing. Bad auth,
  disconnect and timeout never restore it. Emit only the standard URL line.
* Use pinned odin-graphql `execute_single_json` with service limits and
  a side-effect-free probe. Mount only the mode's field and deny any required
  placeholder. Authorize every root. Require one document operation, one
  expanded occurrence, one included field and one probe call. Reject aliases,
  hidden or merged siblings, repeated spreads, introspection, batches,
  extra requests and invalid variables, arguments or directives. Check the
  entire execution and exact scalar envelope before any owner call.
  No resolver dispatch. Keep the control body, document and response caps.
* Extend the pure `odin/controlsession` operation set with a distinct Rerun
  value. Keep existing values and control parser scopes fixed. Put the
  bounded tuple decision there in a separate file. Compare actual requested,
  authorized and observed identities and revision. Require verified source,
  grant equality, free child and live authority. Use the production cs_init,
  cs_reserve, cs_dispatch, cs_admit, cs_settle and reply and retirement
  transitions. Refused transitions preserve state. Reads get no write state.
* Borrow argv through synchronous shutdown. Copy bounded probe values before
  arena release. Reserve the exact quoted C response and fixed redacted
  failure before dispatch. Never send the probe. For reads encode the
  shared formatter output once as a JSON string with checked escaped size.
  Fail closed on overflow. Transfer one owned response to transport and
  free all others with their original allocator. Release pins, locks, pools,
  buffers and principal state once on every exit including cancellation.

For each generation require
`0 ≤ success replies ≤ confirmed settlements ≤ owner admissions ≤ dispatches ≤ attempts ≤ 1`.
One dispatch means one derive call. The child can execute several steps.
Retirement is permanent. Allow cleanup after retirement and suppress late
success. A denied probe cannot open the store.

## Durable boundary

1. Dispatch synchronously to runhost's `rerun_derive` using only local
   `Derive_Request` values. Add a narrow optional typed guard in new runhost
   code with minimal hooks in the existing path. Leave CLI callers unguarded.
   Use existing-only ownership for the guarded store. Keep GraphQL and
   controlsession out of runhost. Borrow callback context only during derive.
2. Under the same exclusive owner require the named settled parent, confirmed
   receipt, revision R, chain, binding, definition and exact S resolved by
   `rerun_select`. Reuse pinned source, ancestry, committed input and output
   references, ordered carry, plan, policy and grant fingerprint checks.
   Never infer evidence from loose files. Revalidate pins and head at the
   publication boundary. Check both child names free and call the live
   admission guard immediately before the first reservation in `publish_child`.
   Keep exclusive creation. Busy, stale, unavailable, mismatched or duplicate
   requests cause no child creation or physical launch by the refused caller.
   Never alter the parent. Preserve the existing launch checks and drive path.
3. After ownership releases require successful derive, acknowledged publication
   and a fresh confirmed child receipt. Match final child identity, revision
   and chain to the committed result. Capture the final stamp inside runhost
   if needed. `Derive_Outcome.revision` and `chain` describe the parent.
   Require `lineage_project` to agree on P, C, R, parent chain, definitions
   and resolved selection before settlement. Only then return C.
4. For reads call `lineage_project` for C and reuse `bput_lineage` through
   a bounded runhost formatter. Preserve ordered deliveries, origin refs,
   destinations, binding classification and nullable counts exactly.
   No family traversal, repair or status fallback. Plain children, invalid
   manifests and unconfirmed receipts are unavailable. Preserve the CLI's
   unknown parent classification when the child remains confirmed.

Keep transport errors as in control. Return a fixed redacted GraphQL error
without success data on refusal or failed confirmation. After reservation
assume durable effects are possible even when published is false. On lost
acknowledgement, sync failure, interruption, failed execution or lost reply,
never retry, erase names, infer rollback or start replacement work. Inspect C
through a fresh confirmed read. Leave recovery to existing local operations.

## Acceptance evidence

Historical Noko `a5e62e1` tested owner-bound source inbox reuse and chained
selection in `graphql_rerun_runs_with_source_inbox_and_owner_bound_lineage`.
Tampered loop and timeout commitments and unsupported provider overrides
motivate refusal tests. These are historical examples only.

Run each process case with real `-debug -o:none` and `-o:speed` noko binaries.
Use separate foreground harness runs with bounded, joined child processes.

* Seed equivalent private stores with real CLI runs. Derive via GraphQL and
  via `workflow rerun` independently. Select a join after two reverse-finishing
  indexed workers with distinct escaped outputs. Check ordered carry and
  zero new worker calls. Select the worker and require two fresh fixture
  calls and regenerated output. Select the entry and chain a second child.
  Count physical calls from the fixture log independently of journal counts.
* Exit the writer. Reopen in fresh processes. Compare decoded sessionLineage
  exactly with actual `session lineage C --store ROOT --output json` under
  `lineage` on each store and with the CLI rerun report where available.
  Check reopened child and parent receipt stamps independently, terminal
  result bytes and unchanged source. Compare stable fields across stores
  and validate run-specific digests against their own receipts. Snapshot
  store bytes around reads. Check existing routes still reject these roots.
* Exercise bad framing, Host, token, scope, stale principal, second request,
  skipped and duplicate roots, malformed late fields, wrong parent with equal
  revision, wrong step, foreign child, stale R, changed fixture or grant,
  missing output, orphan blob, swapped slot, damaged policy, binding, receipt
  and ancestry. Require no new calls or durable changes on preflight denial.
  Test read denial and redaction including paths, tokens and payloads.
* Race creators for C and require one winner. Inject changed pins before
  publication, retirement, reservation loss, `rerun_ack_lost`, receipt failure
  and disconnect after commit using scoped driver hooks. Check durable names,
  no false success and no repeated work on reopen or duplicate submission.
  Label injected results separately from real CLI observations.

## Proof and integration

Prove in runnable Lean that admission implies equality of all three bound
identities and revisions and valid consent, and that a second admission
in the same generation is impossible by induction over legal transitions.
Include rejection, retirement and ambiguous settlement. Run boundary examples
against Odin including zero, maximum and overflow. Audit axioms and reject
placeholders. Verified pin and grant observations are assumptions. The proof
does not establish transport, disk or process behavior.

Extend pure decision coverage with Quint. Record init and every action with
inputs. Check the count invariant and exact admission implication. Require
seeded runs and named deterministic ITF witnesses for success, foreign parent,
wrong entry, stale revision, grant mismatch, duplicate, retirement, ambiguous
commit and failed reopen. Replay decoded inputs from an external package
through production decisions. Compare all fields and outcomes after init and
each step. Require baseline success, specific first divergence for mutants
ignoring each binding, admitting twice or replying on uncertainty, then a
restored pass. Reject missing witnesses and unrelated runner failures.
Retain seed and minimize real failing traces under tests.

Add `verify:graphql-rerun` in mise.toml and the test aggregate alongside
existing gates. Include proofs, replay, checked allocator tests with fatal
bad memory, allocation failure sweeps, both binary suites and public consumer
and private symbol probes. Use the package dependency helper to forbid
host, store, cmd and GraphQL in controlsession and replay, require replay
to import controlsession and keep runhost free of controlsession and GraphQL.
Preserve existing proof contracts, dependency gitlinks and unrelated lanes.

Use pinned mise tools only. Fail on missing tools, hooks or incomplete logs.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP,
synthetic fixtures and loopback data. Clean only that run. Separate builds,
traces and complete logs under scoped .raven paths. No live providers,
real credentials, user workspaces, external services or interactive UI.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:graphql-rerun ::: verify:rerun-evidence`.
Record final exit status and complete log path for each. The coordinator
owns integrated `mise run test`. Keep independent final review separate.
