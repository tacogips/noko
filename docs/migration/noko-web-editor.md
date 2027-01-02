# Local workflow editor

Design for Noko `8560d038`, approved by the independent design review.
Acceptance checks remain open until the verification run records them.

The draft routes, which write a new source from a description, are in [workflow drafts](noko-workflow-draft.md).

## Implementation limits

* The workflow `id` must equal its `sourceId`. Workflow, step and node IDs
  must be public IDs.
* `choice` is the integer 0 (original literal) or 1 (equality value).
  `definition` also returns each editable node's `assetRevision`.
* One copy per source and no delete route. A changed source or a replaced
  project directory makes the copy unusable until an operator removes it.
* A job advances one step per listener turn. The 64-session store is never
  evicted during a host's life. Cancellation has no HTTP route.
* Write interruptions are injected by a package-private fault in native
  tests. Power loss and filesystem durability are not exercised.
* The model covers gates, guarded publication and job ownership with small
  bounds. It does not cover HTTP framing, filesystem checks or graph parsing.

## Evidence and scope

At Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`noko-surface/src/catalog_rows.rs` binds the seven WebApi operations below.
The seven web parity expectations show four POST refusals with 403
`invalid_csrf` and three GET profile conflicts with 409
`workflow_launch_failed` or `run_evidence_error`. They establish neither
successful schemas nor a missing-record result after valid admission.
`noko-app-core/src/editor.rs` separates create-once copies in memory.
`noko-registry/src/service/editor_settings.rs` checks definition and asset
revisions and redirects a node to a hashed asset. Neither proves HTTP wiring.

The following is a proposed local contract. Use real `noko-local-v1` projects
with inline nodes, local transitions and literal, pass or fail operations.
Reject agents, fanout, file references and unsupported fields throughout
the plan. No Rust bundle import, arbitrary prompts, models or provider runs.

## Authority and transport

Extend `webcli` host parsing only. Document the opt-in invocation here and
preserve existing help bytes and all old invocations.

    noko serve --profile NAME --editor-root ABSOLUTE [--editor-write] [--port N]

Require explicit unique root and profile together for this mount. Reject
duplicate grants, write without a mount and editor options on probes.
The existing instance store and control socket confer no editor rights.
Without a mount retain the existing fallback. A mount alone permits reads.
Only the host startup grant permits copy, edit, restore and launch.
No environment defaults, request-selected roots, upgrades by header,
authentication changes or new credentials.

Bind one private project directory under ROOT/NAME to its opened device
and inode, exact local profile and fresh serving process generation. Pin
owner-controlled directory handles, traverse component by component without
following links, reject unsafe ownership, permissions, aliases and special
files. Require single-link regular files. Fence writers across processes
with an exclusive lock on the existing project directory. Revalidate the
binding under lock before lookup, commit, launch and disclosure. Refuse
replacement or lost ownership. No creation or repair on a read.

Keep the pinned transport listener on 127.0.0.1. In `webhost.admit_head`
retain `parse_head` and `localweb.admit` first, including actual peer,
Host and bound port, path, framing, limits, duplicate headers, bearer,
Origin and live CSRF checks. Only within admitted `Unknown_Api` try one
exact editor matcher. Leave every nonmatch to existing dispatch, including
reserved generations, console and admin. Reject query strings, encoded
aliases, extra segments, wrong verbs including HEAD and unsafe IDs.
Require exactly one admitted Noko or legacy profile header matching NAME
on every operation. Missing or changed profile gives 409 before lookup.
On every POST require matching Origin, live bootstrap CSRF and JSON media
even when all browser headers are absent. Never use browser detection as
write authority. Preserve earlier gate errors and precedence.

Today `consume_body` discards bytes and `respond` uses 1536 bytes. Retain
only editor bodies in bounded connection storage for both fixed and chunked
framing. Dispatch once after exact completion. Reject surplus buffered
bytes, truncated or malformed framing and GET bodies. Keep 32 KiB headers,
2 MiB API cap and existing deadlines. Decode one strict UTF-8 JSON object,
depth at most 64, rejecting duplicate decoded keys, unknown members, nulls,
wrong types and trailing values. Stage bounded JSON replies up to 2 MiB
and handle short sends with a deadline. Never truncate to success.

## Wire contract

Paths are relative to `/api/v1/`. IDs are case-sensitive single components
of 1–64 ASCII letters, digits, underscore or dash, also valid for their
domain. POST fields listed together are required. GET takes no parameters
beyond the path. Return JSON with 200 on success, 202 for accepted work.

| Operation | Method and path | Input and result |
| --- | --- | --- |
| definition | POST `workflow-editor/definition` | `sourceId, view` (source or copy). Return workflow ID, revision, entry, ordered steps, edges, node IDs, kinds and editable settings metadata. |
| editable-copy | POST `workflows/sources/{sourceId}/editable-copy` | `expectedRevision` of source. Create one independent copy. Return source ID, base and copy revisions. Existing copy conflicts. |
| node-settings | POST `workflow-editor/node-settings` | `sourceId, nodeId, expectedRevision, expectedAssetRevision` for copy. Omit change to read. Supply exactly one of `choice` or `restore:true` to edit. Return current choice, allowed choices and both resulting revisions. |
| launch-start | POST `workflow-editor/launches` | `sourceId, expectedRevision` of copy. Return fresh launchId, sessionId, pinned revision and accepted state only after owner acceptance. |
| launch-status | GET `workflow-editor/launches/{launchId}` | Return the same binding and current state, including terminal outcome. |
| run-evidence | GET `workflow-editor/runs/{sessionId}` | Return launchId, sessionId, workflow ID, revision, state and ordered actual executions with executionId, stepId and outcome. |
| run-step-evidence | GET `workflow-editor/runs/{sessionId}/steps/{executionId}` | Return that session's execution, ordinal, stepId, nodeId and observed outcome. |

Use fixed safe errors. Invalid input gives 400, denied writes 403, authorized
misses including mismatched session and execution 404, stale or busy 409,
excess size 413 and unavailable owner or capacity 503. Distinguish corrupt
storage from absence. Exclude raw text, private paths, environment, tokens,
instructions and diagnostics from projections, logs and traces.

## Commit and execution invariants

* Read `sources/{sourceId}/workflow.json` through the pinned project with
  a 1 MiB limit and validate identity and the entire graph using
  `flowrun.plan_compile`. Require pre-existing private `copies` directory.
  Store one versioned record per source there with the exact original
  snapshot, current workflow bytes and monotone u64 edit counter. Bind
  it to project, profile, source and base digest. Reject changed base.
  Use lowercase SHA-256 over length-delimited identity and exact bytes
  for source revision, include base and counter for copy revision and
  bind asset revision to node ID and current node bytes. Recompute on read.
* Allow only a literal used by one branching step. Its finite choices are
  the original literal and that step's equality value, both safe distinct
  public IDs. Expose only their indices and current selection. Replace
  only the selected JSON text token from the immutable base choices.
  Restore its original token byte for byte. Preserve other edits. Reject
  no-ops, arbitrary text, extra settings, stale tokens or counter overflow.
  Recompile before publishing. Restore advances the revision to prevent
  stale reuse even when workflow bytes return to the original.
* Serialize compare and publish. Create at counter zero without replacement.
  For edits recheck both revisions and increment once. Stage a complete
  private sibling, flush and close it, then atomically publish and sync the
  directory. A failed close publishes nothing and is never retried.
  Never open source for writing. Before commit remove only owned staging
  on failure. Recover abandoned owned stages under exclusive authority
  after interruption. Preserve unrelated files. After uncertain publication
  or lost reply require read-back, never retry automatically. Reopen to
  either complete old or complete new state.
* Compose a process-owned bounded local executor in `webhost`. Keep the
  production decisions in `odin/webeditor`, independent of IO. Drive
  real `flowrun` scheduler tickets and plan routing on the immutable
  accepted snapshot, evaluating literal, pass and fail locally. Advance
  bounded work between listener turns. No executable, shell, provider,
  ambient grant or parsing of instructions. Record issue and settlement
  from actual work, never enumerate possible steps as evidence.
* Reserve storage before accepting, up to 64 sessions per generation and
  128 executions per session. Refuse exhaustion without eviction or partial
  registration. Use collision-checked opaque IDs scoped to the full owner,
  launch, session and issue ticket. Keep evidence stable through host life,
  independent of later edits. No live job adoption or evidence after restart.
  Permit only accepted → running → succeeded or failed, or cancellation
  of that specific nonterminal job. Check owner and ticket on every
  settlement. Freeze terminal records. Disconnect cannot cancel accepted
  work. On shutdown revoke and drain only this host's jobs. No cancel route.
* Keep route glue private and small. `webcli` composes `webhost`, which
  imports `localweb`, `webeditor` and the execution adapter. Neither pure
  package imports host, CLI, transport, storage or providers. Borrow inputs
  for one call. Copy retained headers, IDs, plans and evidence into stable
  owner allocations. Release plans, buffers, locks and handles on every
  exit after last use. Wipe private scratch. Use checked int differences
  before narrowing, no escaped stack borrows or defers bypassed by exit.

## Acceptance plan

1. In `odin/webeditor/proofs/Bound.lean` prove for u64 used, incoming and
   cap that `used ≤ cap && incoming ≤ cap - used` iff the natural sum fits
   cap, and accepted addition equals that sum without wrap. Apply the
   production guard before each bounded append and counter increment.
   Check zero, equality, one over and maximum in Lean and native Odin.
   Require warning-free pinned Lean without holes or new axioms. This
   arithmetic claim excludes IO, authorization and compiler correctness.
2. In `odin/webeditor/model.qnt` model two contexts, grants, copy presence,
   bounded revisions, owner availability, two jobs, execution membership,
   interruption, cancellation and late settlement. Invariants require
   unchanged source, refusal without effects, exact guarded publication,
   owner-only disclosure, unique bounded issue and terminal stability.
   Record op and inputs in each post-state beginning with `init`. Avoid
   reserved `next` and `item`. Check finite invariants and replay fixed
   seeds plus directed witnesses for every operation and refusal class.
   From an external consumer apply inputs alone to the same public
   production transitions. Compare all state, replies and effects from
   init onward. Require detected divergences for omitted profile, stale
   asset acceptance, off-by-one capacity, cross-job cancellation and
   fabricated step. Retain seed and shrink real failures for regression.
3. Under `tests/web_editor` exercise public imports and require private
   access probes to fail for visibility. Check transitive dependencies
   and real host call sites. Run debug and `-o:speed` native consumers
   and CLI, tracking allocations, leaks, partial failure and cleanup.
   Extend `tests/local_web` only for shared listener regressions.
4. Drive all seven methods over actual HTTP to an owned port-zero CLI
   with synthetic HOME and projects. Obtain CSRF through bootstrap. Vary
   IDs and graph shapes. Copy, edit, reopen after restart, launch and poll
   to terminal, join every observed execution, restore and prove the other
   branch runs. Compare independent disk bytes and expected taken paths,
   including skipped steps and real failure. Verify repeated evidence,
   two interleaved jobs, targeted owner cancellation and late events
   through the native owner API. Check stale IDs after restart.
5. Test default and read-only hosts, unavailable owner, wrong root, profile
   and process, duplicate headers, missing CSRF, bad Host and Origin,
   wrong media, route near misses, malformed and split bodies, chunking,
   bounds, invalid settings, stale revisions, races, links, missing records
   and foreign steps. Snapshot files and job counts before each refusal.
   Inject write interruptions before and after publication, reopen and
   verify recovery. Force copy failure after staging and compare exact
   source bytes, absent destination and no residue. Scan for synthetic
   sentinel leaks. Retest bootstrap, environment, help and unrelated routes.
6. Add only `verify:web-editor` once to `mise.toml` and once to test
   dependencies. Preserve all paths, pins, targets, proofs and tests.
   Verification owns the supplied diff and baseline checks, three Odin
   vet checks and serial editor, bootstrap and environment-live gates.
   The coordinator owns integrated testing. Resolve the build root before
   changing HOME, isolate TMPDIR, TMP and TEMP per AGENTS.md, keep generated
   artifacts under private `.raven` runs, reap owned children and clean
   only owned scratch. No user state, external services or UI. Missing
   prerequisites, incomplete logs or missing exit status leave checks open.
   Record complete log paths and final statuses. Independent Neon final
   review checks integration, correctness, hardcoding and readability.
