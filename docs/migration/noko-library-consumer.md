# Public workflow and session calls

Design review approved this contract. The implementation is written. Verification of it remains open. See the integration notes at the end.

## Scope and evidence

At Noko `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, `crates/core/noko-surface/src/catalog_rows.rs` marks all five Library bindings Implemented. The table gives the required Darwin consumer observations. It makes no Rust ABI, SQLite, flag or full snapshot compatibility claim. Another lane owns `Library.graphql.document`.

| Historical ID | Entry point | Required direct evidence |
| --- | --- | --- |
| Library.workflow.inspect | inspectWorkflow | `flowgraph.read_view` returns numeric topology, diagnostics and executable digests |
| Library.workflow.run | executeWorkflow | A typed create commits the admitted source and returns a run view with ID, revision, digest and outcome |
| Library.session.status | sessionView | `runhost.session_read` then `session_status` returns confirmed ID, revision, terminal flag and cause |
| Library.session.resume | resumeSession | A fresh caller reopens the same ID, retains accepted work and completes only eligible work |
| Library.session.rerun | rerunSession | `rerun_derive` publishes a distinct child with checked parent head, target and ordered deliveries |

The pinned runner rejects conflicting claimed resume modes. Its recovery code protects recorded inputs and avoids double charging replacements. The historical GraphQL rerun test checks source inbox and owner-bound lineage on another surface. These motivate cases below. They supply no Odin test results.

## Public boundary

Compile a separate Odin main under `tests/workflow_library`. Call public imports directly. Keep inspection independent of the durable host. Pass bytes, mode, check-agent capability, caller storage and allocator to `read_view`. Preserve legacy preview and the executable path through `planhost.open` and `flowplan`. Never retry rejected executable input as preview. Inspection grants no execution rights.

In `odin/cmd/noko/main.odin` the durable CLI reaches `process_main` and `rerun_main`. The former parses text before private `runhost.execute`. Public `status_snapshot` also takes tokens. Guarded `control_execute` requires a confirmed nonterminal head. It cannot replace ordinary recovery. Keep those paths intact.

Add small typed create and resume procedures inside `odin/runhost`. Take a caller store path and nonzero u64 ID. Create takes a workflow file path, bounded limits and optional typed launch authority. Resume takes no file or replacement limits. Accept an optional expected journal revision with explicit presence so zero remains meaningful. Construct the operation and static verb internally. Use the existing validator, native platform and private execution path. Keep ordinary resume available for interrupted publication. Check any supplied fence under ownership against the rebuilt head before repair, recovery or any mutation. Never implement it as a prior status read.

Reuse public `Derive_Request`, `rerun_derive`, `Derive_Outcome` and the native platform. For a caller-pinned parent revision add a checked overload sharing the same selection body. Compare under the same owner before child staging. Preserve existing unfenced callers. Use separate request types to exclude mixed modes. Reject invalid tags, hidden grant data, conflicting operands, NUL paths, overflow and equal parent and child IDs before effects. Never expose a general command dispatcher.

Use caller-owned `Report` and outcome storage. Clear it on entry. Read kind, bounded code, view, selection reason and uncertainty fields directly. No output parsing, environment overrides, telemetry, process wrapper or service. Borrow inputs and callbacks only through synchronous return. Use the supplied allocator for snapshots and workspaces. Release plans with `flowplan.release` through their existing owner. Drain and join workers before freeing backing, closing descriptors, releasing the token and restoring signal state. Return only copied values or static literals. Keep payloads, paths and grants out of diagnostics.

## Invariants and refusal

* Require an existing caller-owned private local store for durable calls. Keep runstore metadata, ACL, link, device, lock and final identity checks. Never initialize a missing root or consult a default. Only runstore selects and commits journals. Only runstate and the coordinator decide recovery and dispatch.
* Snapshot once. Admit all arms with authored defaults and local capabilities before creation. Keep deployment refusals and the lesser of requested and admitted issue limits. Bind the exact source revision, immutable instance and policy. Reopen stored material only. Reject changed source, pin, manifest or binding without downgrade. Preserve legacy decoding, question rules and separate derived bindings. Keep older fixed profiles inspection-only where already supported. Require the current approved catalog for active use. Add no model strings.
* Require explicit consent and the requested executable with complete validated grant for agent work. Preflight unused profile entries too. Refuse unused authority on compute-only work. Match sealed authority afresh for executing resume and child creation. A start consumes one live right from an acknowledged Dispatch. A pin, import, reservation or prior grant supplies none.
* Preserve stop priority, cancel markers, deadlines, boot and clock loss. Use the same sample for safety admission and recovery. Allow absent authority for safety-only settlement with zero starts. Reject a supplied mismatch before nonterminal recovery. Terminal resume may confirm or repair the receipt without redispatch. A live parked wait redisplays unchanged without a grant or append. Only authorized Continue with the exact pending key and park revision consumes an answer. Keep Continue outside these five calls.
* Resume preserves identity, history and remaining budget. Replace eligible reservations once without charging again. Freeze an orphaned dispatch as ambiguous. Derive only from a verified eligible settled parent and reached unambiguous target. Retain existing binding restrictions and question refusal. Use `rerunevidence` to select the latest authorized attempt per step, wave and item before testing success. Failure, open, revoked or uncertain work shadows older success. Preserve slot order and lineage. Imports issue no dispatch. Never update the parent.
* Distinguish invalid input, compile or capability denial, allocation failure, missing or unsafe store, busy, stale, conflict, corrupt evidence and uncertain commit using existing typed reasons and report codes. Status requires a matching confirmed receipt and selected journal. It never repairs. Refusal creates no run or child and changes no parent. Preserve post-publication failure evidence and unknown resolution. Never infer rollback, retry creation or report an unconfirmed success.

## Acceptance after approval

1. Build independent source consumers and the real CLI in both `-debug -o:none` and `-o:speed`. Check exact ordered records against independently fixed expectations. Reject missing, extra, duplicate or reordered records. Compare CLI JSON, exits and streams separately. Check journal revisions, keys, charges, digests, receipts, result bytes, lineage and counted physical starts. Compute variable expectations from fixture inputs and recorded clock or boot facts. Never use one surface as the sole oracle.
2. Inspect and run a versioned two-step literal chain. Check independent source and instance vectors, topology, final result and zero launches. Reopen by CLI status and terminal resume. Reverse direction with CLI create and fresh typed status and resume on the same store. Edit then remove the original file. Require stable pins and no repeated work. Include approved legacy and current binding vectors.
3. Repeat the reviewed width-one sibling interruption at `After_Reserve` for ticket three using the existing test driver. Exit after left commits and right reserves. Resume in a fresh public consumer. Require only right to start and the ordered join to survive restart. Cut after dispatch separately and require ambiguity. Also persist a question wait, exit, redisplay from both surfaces, reject stale and conflicting answers, then continue once through the authorized CLI. Check cancellation and missing, wrong and matching grants with exact launch counts.
4. Derive from a real approved ordinary parent at entry and at a downstream step. Check empty and carried inputs, fresh child keys, accepted origins and CLI lineage. Read a CLI child through the library too. Reject stale parent, unsupported parent, shadowed success, duplicate child, busy owner and competing requests. Require one winner for a valid race. Compare complete parent inventory and bytes before and after.
5. Cover malformed JSON, dangling graph edge, denied hidden arm, invalid IDs and limits, missing root, public or linked store, changed stored source or instance, stale resume and mismatched executable. Compare rejected calls against the pre-call snapshot including any intentional corruption. Require zero launches and no new durable work. Sweep allocation failures with fatal tracking in both modes. Destroy caller inputs after return and check retained fields, release and descriptor balance.

Use synthetic files, private homes and a counted local test executable only. No real agents, credentials, user workspace, network, UI or external services. The harness owns and reaps every process. Keep crash controls out of production binaries.

## Proof and integration

Specify a pure typed admission decision used by production before delegation and at the owned revision fence. In runnable Lean prove agreement with an independent relation over operation, request shape, authority shape and optional expected and observed revisions. Admission selects exactly the requested route iff its applicable guards hold. Malformed or conflicting input and stale fenced writes select refusal with zero mutation or launch permission. Reads never grant either. Cover zero and maximum widths. Audit axioms and forbid placeholders. This theorem assumes verified host facts. Native checks establish persistence and cleanup.

Use pinned Quint with fixed seeds and deterministic witnesses for all five routes, denial, stale head, cancellation, park, crash, reopen and child conflict. Record init, operation and all inputs. Replay decoded inputs through public production decisions from a separate package. Compare route, reason, fence, allowed effects and observed state at every step. Require a clean baseline, specific divergence for mixed modes, ignored revision, implicit consent, writable status and parent reuse mutants, then a restored pass. Reject unrelated failures. Retain minimized reproduced regressions under tests.

Add `verify:workflow-library` to `mise.toml` and the test aggregate without replacing dependencies or `verify:windows`. Include source consumers, parity, both modes, memory checks, Lean, Quint and mutant replay. Run the package dependency helper and visibility probes. Require the intended owner imports. Forbid command, service and CLI adapter imports in consumers. Keep inspection free of runhost. Preserve existing package checks, proofs, gitlinks and independent gates.

Resolve `python3 -B scripts/odin_paths.py` before changing HOME. Use a private `run.XXXXXXXX` there for TMPDIR, TMP and TEMP. Separate mode binaries and traces under `.raven`. Clean only owned scratch. Fail closed on missing pinned prerequisites or incomplete logs. Verification owns `git diff --check HEAD` and `mise run --jobs 1 verify:workflow-library`. Record final exits, complete log paths, seeds and witness counts. The coordinator runs `mise run test` on integrated sources. Independent final review remains required.

## Integration notes

Public calls live in `odin/runhost/library_darwin.odin`. They are `library_create`, `library_resume` and `library_derive`. `library_derive` uses `rerun_derive_fenced`. `rerun_derive` keeps its behavior. The pure decision is in `library_decide.odin`. A stale fence reports `stale_revision`. A malformed or mixed request reports `usage`.

Consumers are `tests/workflow_library/inspect` and `tests/workflow_library/durable`. The gate is `tests/workflow_library/check.py`, run by `verify:workflow-library`.

| Historical ID | Evidence in the gate | Limit |
| --- | --- | --- |
| Library.workflow.inspect | Exact inspect records, source digest and validate parity, one preview input, malformed and dangling input | No legacy binding vectors |
| Library.workflow.run | Exact create records, CLI parity, consent and store refusals | One trusted grant only |
| Library.session.status | Confirmed status of library and CLI runs | No repair |
| Library.session.resume | Reservation and dispatch cuts, fence, grant, cancel and question redisplay | No window, profile or model switch runs |
| Library.session.rerun | Entry and join children, fence, lineage, race, CLI child and refused cancelled, uncertain, parked and question parents | Downstream shadowing stays with `verify:rerun-evidence` |

Library resume takes no progress, window, profile or alternate model operand. Those runs refuse or settle only through their existing safety paths. Legacy binding vectors are not repeated here. Inspect and status need no new wrapper. The Lean theorem covers their read branches as a model of those typed signatures. The replay treats an existing run, an existing child and an unsettled parent as harness facts. Its derive eligibility abstracts an ordinary parent, although its parent has a question. The native process suite covers them. Allocation and descriptor sweeps cover resume only. No denied hidden arm case is included.
