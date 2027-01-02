# R5 local task handover

Design and implementation status follow. No final integrated result is claimed here.

## Scope and precedent

Extend one existing workboard task through local delivery and independent review.
At Noko `a5e62e1`, `dispatch.rs` separates preview from transactional authorization.
`deliverables.rs` projects scoped identifiers. Projection alone cannot establish content.
`guard_coordinator.rs` saves evidence before acting. In `noko-tasks`,
`autonomous_review.rs` checks a non-author reviewer, epoch, live claim and head.
A failed review can return to Todo or block. `board.rs` fences manual status changes.
Preserve the placement and comment rules in `tree.rs` and `comments.rs`.

Here the owner assigns one reviewer per attempt. Explicit supersession replaces
lease expiry. Retry is manual. Approval closes local work only. No merge, dispatch,
provider, daemon, scheduler, network, workspace edit or automatic effect follows.
This contributes local cases to RC4, RC6 and RC7. Runtime recovery, derived runs
and unattended publication remain open.

## Authority and invariant

Trust the private directory owner to enroll the initial task owner once under
the writer lock. Require the existing local write grant and proof of possession
of the proposed owner key. First successful assignment fixes that owner for
the task. A competing first assignment loses on version. No takeover by
resubmitting a grant, editing a label or refreshing the version is allowed.
Protect against stale requests, mixed stores and damaged data. A hostile OS
owner replacing the entire trusted history or rolling back the disk is outside scope.

Use a read-only handover inspection to report the opened directory identity
(device and inode), board version, topic, task ID, revision, edit version,
generation, attempt and current evidence ID. Return explicit absence before
enrollment. Bind a fresh store nonce on first enrollment and retain it thereafter.
Check both directory identity and nonce against the open store. Refuse copied
managed images in another directory. Never derive authority from a path string.

Require a signed canonical request over all these expected fields, action,
actor and action arguments. Include the task content digest and prior history
head. Use length-delimited versioned bytes and a pinned standard signature
implementation. Identify actors by verified public keys. Require distinct
owner, worker and reviewer keys. Take detached signatures through bounded
input. Never handle private keys in the CLI. Reject malformed or ambiguous
encodings. Check the signer against committed rights on every edit.
For an unbound directory, inspection offers a fresh random nonce without writing.
The first assignment signs the unbound expectation, directory identity and
proposed nonce. Persist that binding once. Never fill missing fences from a
newer snapshot. Recheck under lock even for direct store callers.

For a managed task, Done implies exactly one accepting review for its current
generation and attempt, by its designated reviewer, over its exact worker-signed
delivery. The authorized store must still contain the matching bytes. No
superseded or rejected attempt can satisfy this predicate. History is append
only. Each accepted edit advances board version and task revision once and
sets task edit version to the new board version. No counter wraps or ID repeats.
Refusal changes no committed field. Preserve every unrelated row and counter
except the board version and required ID allocations.

## Operator path

Extend `noko work ACTION --store DIR --topic TOPIC` and its registry help,
text and JSON results. Start with existing create and Todo operations.
Add `handover-show` for bounded history and signing inputs. Reads create nothing.
Keep `--profile local --target local --operation noko.work.ACTION --write --expected VERSION`
mandatory on edits. Require the signed fields above in addition to these flags.
Return committed fences and IDs on success. Report stable reasons and nonzero
exit on denial. Keep payloads and signatures out of diagnostics.

| Action | Required state and signer | Atomic result |
| --- | --- | --- |
| `assign` | Unmanaged Todo Task, initial owner, absent attempt and generation zero | Record rights and start generation one with a fresh attempt in In_Progress |
| `deliver` | In_Progress, current worker, no delivery yet | Seal one delivery and enter Pending_Review |
| `reject` | Pending_Review, current reviewer, exact delivery and nonempty finding | Record verdict and finding, retire attempt, return Todo to that same worker |
| `retry` | Returned Todo, responsible worker, exact rejected attempt and finding ID | Advance generation, issue fresh attempt to that worker, retain reviewer and enter In_Progress |
| `supersede` | Active, pending or returned work, recorded owner | Retire current rights for that attempt, advance generation and start a fresh In_Progress assignment with explicit worker and reviewer |
| `accept` | Pending_Review, current reviewer, exact verified delivery | Consume review once and enter Done |
| `reopen` | Managed Done, recorded owner, exact accepted head | Preserve closed history and start a new generation and attempt with explicit assignment in In_Progress |

All other pairs fail. A reviewer cannot write work or change the assignment.
An owner cannot approve or submit on another actor's behalf. Retain the retired
attempt ID as a fence until replacement. Reject generic status and task revision
edits on managed tasks that would bypass the table or invalidate signed work.
Keep unmanaged transitions, graph rules, independent comments, links, promotion,
lane order, operator views and GraphQL `workList` contracts intact.

## Evidence and publication

Store nonempty bounded payload bytes inline in the board image. Bind their
length and SHA-256 digest to the full signed delivery request including scope,
worker and attempt. Derive the evidence ID from that canonical signed record.
Chain signed decisions to prior records. Validate signatures, IDs, order,
references, task projection and recomputed payload digests on load and before
closure under lock. Reject missing, substituted or duplicate records even if
the caller supplies a matching label or recomputes an unsigned checksum.
History inspection exposes provenance and findings without exporting payloads.

Read `NKWB0001` as unmanaged. Preserve its encoding for ordinary legacy edits.
Upgrade on first enrollment in one atomic publication. Use a distinct supported
schema and preserve all extensions on every later write, including old commands.
Never downgrade, silently initialize over damage or accept unknown versions,
truncation, trailing bytes, invalid counts or broken chains. Keep existing
bounded corrupt-graph diagnostics. Enforce board row and image limits and
use MAX_TEXT bytes per payload or finding. Check size arithmetic before allocation.

Reuse private descriptor checks, writer serialization, locked reload, candidate
validation, exclusive staging, file sync, atomic rename and directory sync.
Verify directory and image identity at publication. Serialize competing handles
within and across processes. Pre-publication failure leaves the old image.
After possible publication report Indeterminate on uncertain durability.
Reopen and reconcile the signed record before another decision. Never blindly
retry or adopt a stage. A fresh reader sees one complete old or new image.

## Package boundaries

* Put typed fences, history, role checks and candidate transitions in dedicated
  `odin/workboard` files. Keep decisions pure. No clock, filesystem or host imports.
* Extend `odin/workboard/store` with a narrow authenticated apply procedure
  and validated snapshot reads. Keep the existing public `store.encode` and
  `store.decode` intact for unmanaged `NKWB0001` consumers. Current callers in
  `tests/workboard/consumer`, `tests/workoperator/forge` and
  `odin/topics/replay` keep compiling unchanged. Their signatures and
  behavior do not change. Put the new handover schema codec helpers, identity
  and nonce binding checks, evidence verification and publication in private
  procedures or private dedicated files. Make `publish` private. Expose no
  public raw state writer, no public handover encoder and no caller-supplied
  verification boolean. The public decoder must refuse a managed handover image
  as unmanaged input or return it only through the validated snapshot path.
  The public encoder must never emit a managed handover schema. Use the same
  decision procedure for replay and production.
* Extend `odin/workplan`, `odin/operator` and `odin/workcli` for admission,
  help, parsing and rendering. Keep host IO in the Darwin adapter. Preserve
  unsupported-host refusal. No second database, queue or dependency change.
* Borrow command buffers for one call. Copy retained bytes into caller-allocator
  state. Release snapshots, partial candidates, scratch and descriptors on all
  exits. Keep fixed-width IDs distinct. Copy borrowed trace values before reuse.

## Acceptance and integration

1. Add a runnable Lean proof beside workboard over the action relation.
   Prove by induction from unmanaged state that accepted closure requires
   matching current scope, revision, generation, attempt, signer and verified
   evidence. Prove rejection preserves worker and history, replacement fences
   old completion and a verdict cannot be consumed twice. Treat signature and
   byte verification as explicit premises. Check original, a failing guard
   deletion and restored proof without admits or new axioms.
2. Add a bounded Quint model with two stores, tasks, competing owners and
   successive attempts. Record init and every action input. Run pinned Rust
   backend checks and named deterministic witnesses for each table row,
   refusal, restart and race order. Replay only inputs through production Odin
   from a separate consumer. Compare actual reason, versions, rights, lanes,
   bytes, IDs and ordered history at init and after each step through fresh
   handles. Independently remove scope, revision, owner, generation, attempt,
   worker return, evidence and single-review guards. Require a specific
   divergence for each compiling mutant and clean replay of minimized traces.
3. Drive real debug and `-o:speed` CLI binaries in separate processes from
   create through reject, restart, retry, accept and reopen. Supersede pending
   work, reopen the store and submit old delivery and review with fresh outer
   versions. Deny both. Race two owners and conflicting verdicts behind a
   barrier. Require one winner and no lost unrelated edits after explicit
   refresh. Check missing grants, wrong operation, foreign directory with
   identical IDs, wrong topic, self-review, forged signer, duplicate verdict,
   stale task revision and generic status bypass. Assert exit, output and disk.
4. Damage bytes, identity, signature, length and history separately. Swap
   evidence between attempts. Exercise unsafe paths, schema errors, overflow,
   capacity and allocation failure. Interrupt upgrade and later edits at every
   existing publication cut, including process loss around rename and lost
   acknowledgement. Compare complete reopened state including unrelated
   topics, placements, comments, promotions and links. Exercise ordinary
   writes after upgrade and compare graph, operator and `workList` reads.
5. Require tracking allocator balance and bad-memory checks. Compile external
   public consumers and negative private-access and wrong-ID fixtures with
   positive companions. Retain existing transitive import exclusions and
   verify workcli reaches store and workplan through pinned package checks.

Add `verify:work-handover` to `mise.toml` and the test aggregate. Retain old
gates and proofs. Fail closed on missing tools, witnesses or incomplete logs.
Use only synthetic offline fixtures and ephemeral test identities. No real
credentials, user data, UI, external services or listener. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Isolate HOME,
TMPDIR, TMP and TEMP inside `mktemp -d "$root/run.XXXXXXXX"`. Clean only that
run. Separate binaries, traces and complete logs under a unique `.raven`
run. Keep minimized real regressions under tests.

After approval and implementation the verification node owns
`git diff --check HEAD` and
`mise run --jobs 1 verify:work-handover ::: verify:workboard ::: verify:work-operator`.
Record each final exit and complete log path. The coordinator runs
`mise run test` on integrated sources. Report proof, replay, native and
integration evidence separately. Leave any unexercised case open.

## Implementation status

Nothing below is claimed as passing until the verification node reports it.

Written in this increment.

* `odin/workboard/handover.odin` holds the signed request, the derived per-task
  table, the single step procedure shared by commit and load replay, and
  `handover_apply`. Ed25519 and SHA-256 checks run inside the decision.
* `odin/workboard/store` reads and writes the private `NKWB0002` schema. Public
  `decode` refuses it and public `encode` refuses a bound state. Load refuses a
  copy in another directory. `handover_apply` and `identity` are the new public
  procedures. Publication is unchanged.
* Generic retitle, move, locate, unlocate and status edits on a managed task
  return `managed_task`. Comments, links and promotion stay open.
* `workplan`, `operator` and `workcli` parse and run the seven actions and
  `handover-show` (`odin/operator/handover.odin`, `odin/workcli/handover_*.odin`).
  `workview` maps the new reasons.
* `odin/workboard/proofs/WorkHandover.lean` proves the acceptance guard,
  refusal without change, single consumption, worker retention and fresh
  attempt fencing over a small model.
* `tests/workhandover/consumer` drives the public API on real private
  directories and `tests/workhandover/check.py` runs it in debug and speed builds.
  `mise run verify:work-handover` wires both and the aggregate includes it.

Test suites present in this checkout. Results come from the verification node.

* `tests/workhandover/publication` for crash cut publication.
* `tests/workhandover/model` for the Quint model (`odin/workboard/handover.qnt`),
  production replay and mutation controls.
* `tests/workhandover/processes` for signed CLI processes with a separate signer.
* `tests/workhandover/check.py` requires and runs all three after its original
  checks, each with its own private `RAVEN_RUN_DIR` and evidence directory.

Still open.

* The inductive Lean theorem over the whole action relation. The proof covers a
  small model.
* Allocation failure sweeps over the managed schema.
* Board rows outside the signed history are not covered by a digest, so an
  offline edit of an unrelated title is not detected on load.
