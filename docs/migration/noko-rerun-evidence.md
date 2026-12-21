# R2-F2 / RC6 · Derive a local run at a step

Approved design, implemented in `odin/runhost`, `odin/runstate`, `odin/runstore`,
`odin/sessiondiff`, `odin/rerunevidence` and the operator registry. The gate
`verify:rerun-evidence` is wired in `mise.toml` and the test aggregate. It has
not been recorded as passing here. Verification and final review remain open.

## Operator contract

Proposed syntax is `noko workflow rerun --store ROOT --run-id NEW --from-run SOURCE --from-step STEP [GRANT]`.
Use the durable parser's private absolute root, canonical nonzero u64 IDs
and grant grammar. Require distinct IDs and one valid step ID. Accept no
file, replacement plan, input bytes or caller-supplied evidence. Parse before
IO. Return 2 for usage, 1 for refusal, persistence or output failure and the
existing run exits for confirmed execution. Route through the real command
and operator discovery. Leave standalone run and resume parsing unchanged.

Resume keeps the same ID, admitted revision, history and remaining budget.
Only existing recovery rules may replace a reservation. A rerun creates one
linked child under a fresh permanent ID in the same store. It executes the
selected step and follows actual routes from its new outputs. It never
continues the parent's claim or edits the parent. An entry selection has
empty carryover and still names its parent.

Return a redacted report with parent and child IDs, source head revision and
chain digest, definition digest, selection, ordered deliveries, child outcome
and counts. Make the same lineage available after reopen through a read-only
`noko session lineage NEW --store ROOT` projection. Each row shows its origin
and destination keys below. Count distinct newly executed tickets by step
from committed Dispatch records. Report reservations, accepted completions
and imports separately. Dispatch alone cannot certify physical execution.
Use fixed reason codes. Name an authorized failed prerequisite and item so
the operator can select that producer. Never print inputs, grants, paths or
raw errors. A failed report write cannot undo a commit.

## Checked admission

1. Hold one runstore exclusive owner and token through validation and
   publication. Open the existing private local store without repairing the
   source. Apply session diff pinning and final identity checks under that
   owner. Reject aliases, pending images, receipt staging and contention.
   Require agreement of source ID, host binding, sealed source bytes,
   recompiled definition, policy, journal header, selected revision, chain,
   full terminal and confirmed receipt. Replay the complete selected image.
   Structural status, a loose blob or an unselected candidate proves nothing.
   Require settled terminal evidence. Reject live or uncertain work.
2. Recompute effective owner, destination read access to every origin and
   launch authority from current local policy and supplied grants. Match the
   sealed grant fingerprint or complete authorized manifest and route.
   Reject unsupported versions, substitutions, revoked rights and missing
   grants. Never inherit an active capability. Repeat binding, access and
   head checks immediately before reservation and authorization before issue.
3. Resolve the selection against the admitted executable plan and committed
   route history. Use the actual incoming edge or wave that reached the
   target, including a failed target. If failure prevented reaching the
   target, diagnose the blocking latest failure on the required path before
   reporting an unreached step. Refuse absent or ambiguous selections.
   Invalidate the target and its descendants. Never reuse their old outputs.
   For a local edge carry its exact predecessor output. For a join require
   every worker item exactly once in declaration order. For a selected
   fanout worker regenerate the whole wave from the verified trigger and
   sealed items. No branch names, fixed graph shapes or completion ordering
   enter the decision.
4. Fold committed reservations, replacements and settlements in revision
   order per logical producer instance. Bind the plan step, triggering wave
   and item independently of the attempt. Select the latest authorized
   attempt before examining success. A newer failure, open attempt,
   revocation or uncertain outcome shadows every older success. A late reply
   cannot change that ordering. Require exactly one matching accepted success
   for each required slot. Reject gaps, extras, duplicate or conflicting
   origins and mismatched routes. Selecting the failed producer requires
   only its own valid inputs.
5. Bind each immutable origin to store scope, source run, definition and
   policy, selected head, acceptance revision, full runstate Key including
   ticket serial, step, wave, item and attempt, and Ref size and SHA-256.
   Resolve agent bytes only through the canonical key and Ref reader with
   exact EOF. Recompute local results through replay. Check lengths, text,
   digest and plan binding before use. Reconstruct the exact scheduled input
   with runstate's join encoder and compare with the original reservation
   input where present. Never parse and reserialize agent text.
6. Assign a new delivery key per child ID, selected instance and ordered
   input slot. Cite the origin and bind the delivery to the fresh consumer
   Key on reservation. Replacements fence earlier attempts. Equal bytes do
   not merge deliveries. For derived sources follow imported links to the
   original accepted evidence, retaining immediate parent identity. Recheck
   every hop under the same owner. Reject cycles, broken links and excess
   depth beyond a fixed checked bound of 32 hops.

Any admission failure leaves both destination names absent for a fresh ID,
with zero child records, receipts, dispatches or provider calls. Preserve
existing reservations on collision. Fail closed on allocation, arithmetic,
clock, cancellation or inspection errors. The trust boundary is the existing
private local filesystem with cooperating locked writers.

## Publication and ownership

* Put the bounded latest-attempt fold, ordered input decision and lineage
  values in `odin/rerunevidence`. Import runstate and flowrun values only
  alongside core libraries. Keep IO, CLI, providers and store handles out.
  Runhost and external replay call the same public decisions.
* Keep native orchestration in new runhost files. Expose one headless derive
  operation used by the CLI. Borrow argv and replay views only during calls.
  Provision disjoint workspaces and bounded input storage before creation.
  Copy retained bytes before workspace reuse. Return a caller-allocator
  owned report with one zeroing release and a zero owner on construction
  failure. Drain workers and close pins, tokens and scratch on every exit.
* Stage the exact sealed definition and a canonical versioned immutable
  lineage manifest of references under the child host reservation. Bind its
  digest and current grant commitment into a domain-separated child policy
  and binding covered by the journal and receipt. Verify this commitment on
  every reopen. No copied inbox, fabricated success records or serialized
  workspace. Preserve existing binding versions. Stage and sync before
  runstore publishes the initial selected image. Only that publication
  makes a child runnable. Keep both permanent reservations after partial
  creation. Never promote pending data or reuse an orphan ID.
* Add a checked derived initializer shared by runstate creation and rebuild.
  Seed only ready state and verified input from the bound manifest. Keep
  flowrun as the sole scheduler. For worker entry reserve a trigger serial
  as wave context so worker tickets still satisfy `0 < wave < serial`.
  Charge that slot against the limit and exclude it from execution counts.
  Give it no live key or receipt. Readers account for it through
  `base_used` as set out in the compatibility section below. Start with no active work and zero child
  attempts. Validate the same seed in runstore replay and all host readers.
  Missing or changed evidence must fail closed without ordinary entry fallback.
* Use normal prepare, append, dispatch, guarded start, settlement and receipt
  publication. Use a fresh boot and start sample with the pinned limits,
  deadline duration and stall rules. Never reset them on reopen. Preserve
  cancellation priority, recovery fences and stale reply rejection. Only a
  newly committed dispatch grants a single consumable start right. Resolve
  unknown commits by existing coordinates after reacquisition. Report
  unresolved outcomes and stop. Never retry an uncertain issued effect.
  A repeated or racing derive for NEW cannot launch or overwrite anything.
  Use resume for a committed interrupted child.

## Derived run compatibility for readers

Status, diff and root result keep their output formats. Their input
validation gains one shared, read-only derived-run hook. Plain runs take
the old path unchanged.

Integration with durable plans and monitored execution. `NOKOHST4`
(`BINDING_MAGIC_V4`) belongs to the separate monitored execution feature
and is never a derived child. The unpublished derived-child format uses
exactly the eight-byte magic `NOKODRV1` (`BINDING_MAGIC_DERIVED`) in code,
tests and evidence. `derived_binding.odin` names its hook kind
`Derived_Binding_Kind`, distinct from the `Binding_Kind` of `binding_plan.odin`.
Plan bindings (`NOKOPLN1` to `NOKOPLN3`) and legacy bindings are never
accepted as a derived child, and a derived binding is never read through
the plan pin path. A forged magic swap in either direction is refused with
no execution and no downgrade. The operator ordinals of this feature are
appended after the signed handover entries: workflow rerun 91 and session
lineage 92.

Binding hook. Add a new binding magic `NOKODRV1` for derived children
only. `NOKOHST1` to `NOKOHST3` parse and validate exactly as today. One new
runhost file owns `derived_binding_check`. It takes the binding bytes, the
staged lineage manifest bytes, the sealed definition digest and the
current grant commitment. It returns a closed value of kind plain or
derived, `base_used` and the verified manifest digest. The child policy
digest is domain separated and covers the manifest digest and grant
commitment. Binding kind, session pair validation, root result staging,
session diff and reopen all call this one function. A reader never
derives its own policy. A derived binding with a missing, short, extra,
substituted or tampered manifest, a wrong digest, an unknown version or a
policy mismatch fails closed with the existing fixed refusal for a bad
pair. It never falls back to the plain policy check. A plain binding that
names a manifest also fails closed.

Serial offset. A worker wave child reserves serial 1 as an unissued wave
context. The first issued ticket then has serial 2. Sessiondiff does not
see this as a gap. Add `base_used` to `sessiondiff.fold_init`. It is 0
for plain runs and for derived runs without a reserved context. It is 1
for a worker wave child. It is only taken from the verified hook value and
is bounded to 0 or 1. Then:

* `issue_new` requires `t.serial == base_used + row_count + 1`.
* `row_of` and `coord_of` index `rows[t.serial - 1 - base_used]` and
  require `t.serial > base_used`. Serial 1 under base 1 has no row, no key
  and no receipt. A record naming it is poison.
* `terminal_ok` requires `t.used == base_used + row_count`.
* With `base_used` 0 every check is byte for byte the current one.
  Existing sessiondiff tests stay unchanged and must still pass.

Wave rule. The reserved serial is the wave of the first worker tickets, so
the existing `0 < wave < serial` check still holds in both runstate and
sessiondiff. The reserved slot counts toward the used limit and not toward
execution counts or diff rows. Runstore replay, rebuild and sessiondiff
agree on the same `base_used`, and the lineage manifest records it so a
changed value fails the digest.

Reader coverage. `session_diff_darwin`, `session_read_darwin` and
`root_result_darwin` call the hook once under their existing pins and take
`base_used` only from it. Status needs no format change. Lineage output is
a new read-only command and does not alter these readers. Add tests that
cover a real worker wave child through status, diff and root result, a
child with entry selection and base 0, tampered or missing manifests for
every reader, a plain binding naming a manifest, an unknown magic, and
that v1 to v3 stores still validate and render identical bytes.

## Acceptance before merge

Use real debug and `-o:speed` binaries and separate processes over synthetic
private stores. Observe physical calls independently with a local fixture
driver. Compare committed events, reopened receipts, lineage and exact
result bytes. Snapshot source files and reservations before and after.

* Run a literal trigger, two indexed agent items completing in reverse,
  then a pass join. Return distinct escaped texts. Select the join and
  require two distinct source Keys and Refs, two fresh ordered deliveries,
  one child pass, zero trigger and worker executions and byte-identical
  compact JSON. Select the worker instead. Require two fresh worker calls,
  one join and changed output from regenerated evidence. Repeat with renamed
  nodes, equal item bytes, a linear conditional changing route and entry
  selection. Check a second generation after reopen.
* Exercise success followed by a failed replacement for the same logical
  instance. Require downstream refusal naming the producer and successful
  regeneration from it. Use the production fold for histories the current
  frozen journal cannot emit. Never forge a second terminal or claim that
  vector as a CLI history. Exercise a real failed producer separately.
* Independently remove a blob, leave only an orphan, swap items, alter
  size, digest, version, owner, policy, grant, plan, receipt or ancestry.
  Race a binding change before publication. Assert pre-create refusal and
  unchanged source. Test wrong child grant before resume and stale parent
  completion against a live child.
* Race two creators. Inject loss before and after initial publication,
  reservation, dispatch, physical launch, completion and receipt publication.
  Reopen in another process. Check one winner, unchanged original tickets,
  fresh replacement authority, no duplicate calls, ambiguous issued work
  fenced, confirmed results stable and cancellation and expiry preserved.
  Exercise failed sync, lost acknowledgement and broken stdout. Check status,
  diff and root result remain read-only with unchanged formats and validation.
* Run allocator tracking with bad memory fatal, allocation failure sweeps,
  maximum bounds and cleanup checks in both modes. Use an external Odin
  consumer and the package dependency helper to check public access and
  forbidden transitive imports.

Historical anchors at Noko `a5e62e1` include
`production_projection_commits_exact_inputs_after_sqlite_reopen`,
`prepare_preserved_does_not_write`,
`ordinary_rerun_fences_source_and_rejects_forged_carried_messages` and
`transitive_ancestor_change_prune_and_owner_denial_fail_before_creation`.
These motivate regression cases. They establish no current Odin coverage.

## Proof and integration gates

Prove in runnable Lean that appending a later failed attempt for a required
instance makes an ordered carry decision impossible regardless of earlier
success. Prove successful projection preserves slot order and origin and
that imports add zero dispatches. Use a list specification, checked width
bounds and boundary vectors against Odin. Audit axioms and reject placeholders.
The theorem assumes verified records and says nothing about filesystem IO.

Model prepare, revoke, replace, create, issue, cancel, crash and reopen in
Quint. Require deterministic witnesses for both selection paths, stale
success refusal, competing creation and uncertain dispatch plus seeded
traces. Record operation and inputs from init onward. Replay through public
production decisions and compare admission, ordered origins, delivery IDs,
counts, authority and outcome after every step. Require a passing baseline,
specific divergence for stale fallback, reversed slots, reused delivery,
charged import and duplicate issue mutants, then a restored pass. Retain
seed and minimized regression under tests.

`verify:rerun-evidence` is wired into `mise.toml` and the test aggregate
following session diff. It runs `odin/rerunevidence/check.py` (boundary,
Lean, checked and speed unit tests and the `model_check.py` Quint stages),
`tests/rerun_evidence/native.py`, then for `-debug -o:none` and `-o:speed` builds the real
`odin/cmd/noko` and a `-define:RUNHOST_DRIVER=true` crash driver under
`$RAVEN_RUN_DIR/rerun-evidence-bin/MODE` and runs
`tests/rerun_evidence/processes.py` on each pair. Exit 3 from the process
suite means a required hook is uncovered and fails the gate. Keep all existing gates. Use pinned mise
tools only. Fail on missing prerequisites or incomplete evidence. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP, TEMP and
fixtures. Remove only that run. Separate binaries, traces and complete logs
under scoped `.raven` directories. No live providers, credentials, external
services, user workspaces or interactive UI.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:rerun-evidence ::: verify:discovery`.
Record final exit and complete log path for each. The coordinator owns
`mise run test` on integrated sources. Keep shared edits to dispatch,
discovery, seed and binding hooks and gate registration. Leave catalog
and GraphQL receipt parity to their own lanes. Preserve dependency pins,
approved proofs and independent review gates.
