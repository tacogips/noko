# Workflow activation and launch admission

First design only. Independent read-only design review must explicitly approve this contract before implementation. No gate has run.

## Checked scope

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, `catalog_rows.rs` binds four operations.

| Surface | Binding |
| --- | --- |
| Cli.workflow.activate | `noko workflow activate ID` |
| Cli.workflow.deactivate | `noko workflow deactivate ID` |
| GraphQl.workflow.activate | `mutation activateWorkflow` |
| GraphQl.workflow.deactivate | `mutation deactivateWorkflow` |

The lifecycle CLI accepts scope, origin and output. It consumes origin without using it for unique SQLite IDs. Its expected revision flag belongs to update. The SQLite claims path checks claims and caller visibility under BEGIN IMMEDIATE. It changes active and update time and returns the row without advancing revision. Hidden and absent rows both yield missing.

The registry GraphQL provider requires authoring, a nonblank definition revision and an expected activation state despite nullable inputs. It includes inactive targets and projects the result by user origin. Historical origin hashes include scope, source kind, provenance, name, workflow ID and canonical locator. The local catalog lacks that locator and registry overlay. Support only one mutable user workflow per authority and ID. Exclude project shadowing, packages, immutable origins, bundles, registry activation files and consolidation. Never fall through to another origin or file.

## Local interface

* Keep both exact CLI verbs. Accept one ID, optional `--scope auto|user`, `--origin-id TOKEN` and `--output text|json`. Default to auto and text. Auto resolves only the bound user catalog. Define TOKEN as the existing snapshot prefix `authorityHex/ID`. Validate any supplied origin against the verified root and ID. Reject unsupported scopes, duplicate options and extra arguments. Add optional `--expected SNAPSHOT` and `--expected-active true|false`. When omitted use the current values under the writer lock. Print the ID in text. Return `id`, `workflow_id`, boolean `active`, numeric `revision` equal to head sequence, `snapshot` and `originId` in JSON. Explain these forms in verb help, catalog help and serve help without opening storage.
* Mount both fields only on authenticated loopback `workflow serve --catalog`. Use `input` of type `SetWorkflowActivationInput` with required `target`, `expectedDefinitionRevision` and `expectedActivationState`. Require target `workflowId`, explicit `scope` USER and matching `originId`. Use the full existing snapshot string for the local definition revision and ACTIVE or DEACTIVATED for state. Publish the encoding in help. Reject null, blank, malformed and unknown values. Use the same checks for variables and literals.
* Return `accepted`, `overwritten` false, `workflow` with `workflowId`, `originId`, `definitionRevision` and `activationState`, empty `retiredWorkflows` and `errors` on success. Return accepted false, null workflow and a bounded error code on domain refusal. Preserve transport and engine rejection for authentication, validation and coercion failures. Expose no source or private paths. Allow clients to discover current state and origin on authorized current-head show projections. Never attribute today's state to a historical snapshot.
* Give each verb only its own activation right. Add independent serve flags `--activate` and `--deactivate`. Neither implies the other or read, source, author, delete or launch. Existing rights alone grant neither. These are narrow authoring permissions. Bind the host-owned local principal by identity. Check field grants at schema construction, probe, resolver and catalog entry. Never accept caller identity from input. Restrict activation to the verified local owner and user-owned heads. No per-row principal string exists.
* Keep flowapi's two passes through `execute_single_json`. Validate the whole document, grants, inputs and worst-case escaped response capacity before effects. Preserve pinned operation selection by operationName. Reject ambiguous operations, invalid unselected operations, aliases including self aliases, repeated or skipped roots and mixed invalid siblings before dispatch. Dispatch only the selected validated root once. Size schema arrays and budgets for the new fields. No mutation on probe.

## One catalog transition

Keep pure decisions beside `odin/catalog/decision.odin`. Both adapters call the same public owner operation. Keep Hako SQLite, schema checks, pins and transaction internals private. Keep argv parsing in catalog clispec and catalog parser, GraphQL types and admission in flowapi and composition in cmd/noko. Add only exact verb branches before the workflow fallback. Preserve existing command descriptors and ordinal values.

1. Validate syntax, principal, verb right, owner health, directory and file identity. Hold the existing process writer lock. Begin immediate and recheck authority. Reject foreign authority or mismatched target before lookup. Return Missing for absent, hidden, non-user or tombstoned targets before exposing claim or revision. Reject claimed as Reserved. Never clear a claim on retry.
2. Read current head and activation in the same transaction. Check stored history framing, content length and source hash using the existing snapshot checks before parameter binding. Activation needs no bindings or execution grant. Reject damaged rows. Compare the whole expected snapshot and expected active bit before testing equality with the desired bit. Either mismatch is Conflict. Acquire the existing exclusive ordinal fence through commit. Return In_Use for a selected head and Busy for writer contention. No check may be bypassed by a same-state request.
3. Matching desired state succeeds without a write. Otherwise conditionally update exactly one matching head bit and verify the returned row. Recheck identity, authority, cancellation and deadline under the existing commit guard. Return success only after confirmed commit. Keep sequence, ordinal, live, claim, ownership, history, bytes, revision and instance digests unchanged. Preserve the bit on update, delete and restore, including restore from a tombstone. Only a fresh import defaults active.
4. This is a state setter with no request key. Leave definition fingerprints, receipts, receipt items, high water and cursor semantics intact. Receipt items uniquely reference history rows. Never fabricate a revision for a toggle. Repeating an unconditional CLI setter converges. Replaying a stale expected bit conflicts even if the requested state now holds. State comparison cannot detect an intervening off and on cycle. After lost output read current state before retrying.
5. Roll back any precommit failure. Quarantine on failed rollback or uncertain commit and report Unknown. Reopen to resolve uncertainty. Never claim rollback after committed output loss. Preserve bounded errors and nonzero CLI failures. Borrow argv and arena data only through the call. Copy results before owner close. Finalize statements, wipe temporary content and release allocator-owned buffers, descriptors and fences on every exit.

## Disk compatibility

`sqlite_darwin.odin` checks exactly six table names and rejects extra tables, triggers and views. Its head query selects named columns. Adding only a defaulted column would let old executables ignore deactivation. Keep authority and meta version 1. Recognize exactly two shapes under the writer lock.

* Legacy has the original six strict tables and original heads layout. Read every head as active. Keep init and ordinary legacy reads and writes unchanged.
* On the first effective deactivation add `heads.active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1))` and a strict `activation_format` table with a single checked singleton row carrying format 1 and the matching 16-byte authority. Apply both DDL changes, marker insert and bit change in the same transaction. Keep the marker permanently. Existing named inserts get the default. Existing head updates preserve the column.
* Validate actual table definitions, column order, types, defaults, checks, keys and marker contents against the supported layouts. Account for SQLite's ALTER serialization. Reject partial pairs, unknown layouts, extra objects outside the approved schema, invalid storage classes and out-of-domain bits. Never infer legacy from a failed query. Keep all existing open checks. A complete external rewrite to legacy is indistinguishable from an old backup. The trust boundary remains the verified private store.

New clients open both shapes. Old clients intentionally fail closed on the seventh table even after reactivation. Upgrade all readers and writers before first deactivation. Do not remove the marker to downgrade. Existing owners serialize through the same process lock. Coordinate any further schema extension with the durable execution lane before merging.

## Launch invariant

Every new catalog selection requires a live active current head in the verified authority. Enforce this inside `select_internal` before compilation, pin acquisition or slot registration. Cover `select_plan`, `select_head_plan` and both input variants, including explicit digest matches. Return a distinct inactive refusal. Preserve snapshot checks, runtime re-admission and driver grants. No fallback through another spelling, exported path or cached plan. Independent file runs retain their semantics.

Selection wins by taking its shared pin while the writer is held. Close the owner before dispatch and retain the pin through joins and finish. A competing toggle fails until release. If deactivation commits first, no new selection succeeds. Never revoke an issued plan. Resume of an already committed run from its pinned content stays independent. Any fresh catalog resolution, including a derived run, must use the guarded selector. Hand this rule to the durable lane. No new resume route here.

## Acceptance after approval

1. Own `tests/workflow_activation`. Run real non-probe Darwin binaries in checked debug and `-o:speed`. Reuse catalog fixture descriptors and the literal demo from `check_cli.py`. Import two IDs. Run and assert exact output. Deactivate by CLI, exit, reopen, deny the same run and succeed on the other ID. Activate through authenticated HTTP and run again. Reverse clients and repeat after server restart. Compare actual payloads, current show, raw SQL rows, digest pairs, exported bytes and original receipt retries. Include typed bindings, update, delete, restore and old snapshot reads. Count selections and issues on denials with instrumented production boundaries. Test every selector externally.
2. Exercise missing, hidden, tombstoned, foreign principal, wrong origin, authority, ID, sequence and state, claimed, pinned, busy, repeated and stale requests. Combine hidden with claimed and stale with already desired. Check exact precedence and unchanged storage. Cover help, bad flags, absent authentication, forged principal pointer, each grant alone, reversed grants and existing grants. Test named selection, ambiguous documents, fragments, aliases at both levels, duplicate roots, invalid siblings, mixed grant and coercion errors and response limits. Assert zero effects on rejection.
3. Use a genuine six-table fixture with history and receipts. Verify legacy reads do no DDL. Check old open policy against both layouts. Race independent processes using bounded barriers for selection versus toggle, two identical expected-state writers and update versus toggle. Require only serial outcomes. Inject failures between DDL steps, after update and around commit. Kill and reopen at each boundary. Require the complete old or new state. Exercise corrupt marker, missing column, invalid bit, damaged content, lock release, cancellation, disk errors and unknown outcomes.
4. Run external Odin consumers with bad-memory checks, allocation failures and borrowed-buffer mutation. Check imports before and after with the package dependency helper and existing link checks. Require the public API to compile and private SQL access to fail for the intended reason. Keep clispec free of storage and transport, flowapi free of catalog storage, and catalog free of CLI host, GraphQL and provider adapters.
5. Add a runnable Lean theorem beside catalog. Prove for all guard inputs that successful fresh selection implies live and active, a successful setter preserves definition identity and sets exactly the requested bit, and refusal preserves state. Include positive witnesses and audit axioms. Reject placeholders. This proves the pure rule only.
6. Model two IDs, import, select, finish, claim, toggle, update, delete, restore, rollback and reopen in Quint. Record init and every operation and input. Require deterministic witnesses for both race orders, stale refusal, no-op, isolation and reactivation followed by issue. Replay decoded inputs through public production decisions from a separate Odin package. Compare status, bits, snapshots, pins, writes and admission at init and every step. Require specific divergences for ignored active, stale or fence checks, swapped grants, revision bumps and cross-ID writes. Keep seeds and shrink genuine failures into regression fixtures.

## Integration handoff

After approval wire `verify:workflow-activation` and its checks into mise.toml and the test aggregate. Retain catalog admission, catalog tests, independent package gates and all existing proofs. Reserve the four bindings above for later reviewed ordinal integration. Leave ordinal tables, common routing policy, events, prompt history, provider grants, models and dependency pins alone.

Use pinned mise tools only. Fail closed on missing prerequisites. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP and synthetic fixtures. Separate owned build and trace directories under `.raven`. Clean only owned scratch. Use bounded foreground processes and private loopback with disposable synthetic authentication. No live providers, real secrets, user workspaces, UI or external services.

The verification node owns these commands and records final exit status and complete log path for each. Incomplete logs cannot pass.

```sh
git diff --check HEAD
mise run --jobs 1 verify:workflow-activation ::: verify:catalog-admission ::: test:catalog
```

The coordinator runs `mise run test` on integrated sources. Verification remains open. The implementation step did not compile or run anything.

## Implementation notes

* The shared transition is `catalog.set_activation`. Pure rules are `decide_activation` and `launch_admission`.
* The four bindings stay outside the ordinal tables until a later reviewed integration. `ACTIVATION_USAGE` and `ACTIVATION_HELP` live in catalog clispec and are not part of `TABLE`.
* A serve process with only an activation grant declares an inert query field named `workflowActivationOnly`. No grant allows it. The GraphQL engine needs one query root.
* The serve usage line is unchanged because the operator check asserts it. Serve help describes `--activate` and `--deactivate`.
* Upgrade every reader and writer before the first deactivation. Older executables reject the migrated store.

## Limits of the added checks

* Only one mutable user workflow per authority and ID exists here. Project shadowing, packages, immutable origins, bundles, registry activation files, historical origin hashes and consolidation are not ported.
* The Quint replay covers pure decisions. It does not model grants. Native tests and real executables cover grants.
* Selection against a toggle is tested with a held selection in process and in the model. The binary check holds the pin and writer lock files from a second process. It does not pause a real run while it holds its selection.
* The approved acceptance plan asks for a replay mutant with swapped grants. No public pure grant decision exists, so that mutant is missing. This stays open.
* No test counts driver issues at an instrumented boundary. Refused runs are observed through real executables.
* No test injects a disk write error or an uncertain commit result. Interruption cuts cover process exit around each step.
