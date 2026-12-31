# Slice B remaining obligations at d086f586c

**Invariant.** On every finite path from the original binding init through
production step, the complete final valuation satisfies the original safe.
Across the five projections, the same current authority, lease and route
facts must justify each effect at its own cut. Only complete delivery and
successful release activate a provisional session. Only verified login can
activate a successor. B always denies C reads and instance dispatch.

The [session contract](../../../../docs/migration/browser-account-session.md)
(B, publication and ledger) owns behavior, bounds and installed acceptance.
The [ceremony design](../../../../docs/migration/browser-ceremony-models.md)
owns the additive S/V/B/H/P split, immutable names, proof table, recipes and
matrices. B in a model row means binding alone. The
[census](../../../../docs/migration/account-binding-census.md) defines the
supplement and its limits. This note allocates that work without changing
any of those authorities. Resolve discrepancies by independent review before
freezing the affected entry. Never derive a new expectation from a run.

## Evidence boundary

The [packet summary](README.md#companion-model-evidence-on-2027-01-01)
records the unchanged 67743bcff sources, simulations, directed runs and 46
named refutations. Keep these original results and their individual logs.

| Key | Module under odin | Nominal including controls / disabled / mutant | Exhaustive Veil states |
| --- | --- | --- | --- |
| S | localweb/account_selector.qnt | 22 / 2 / 8 | 73,066 |
| V | localweb/account_view.qnt | 24 / 2 / 9 | 22,710 |
| B | webauth/account_binding.qnt | 33 / 2 / 12 | no verdict |
| H | webauth/account_handoff.qnt | 18 / 2 / 6 | 2,811,183 |
| P | webauth/account_publication.qnt | 36 / 2 / 11 | 15,773,073 |

Binding still requires exhaustive Veil verification of unchanged init, step
and safe. Preserve bcb-pos1.summary.json and bcb-pos1-safe-step.log as
[recorded](preservation.md#gate-disposition), 180 s limit, 180.885 s elapsed,
exit 1, cleanup EPERM and all children reported gone. No identical retry,
system-kill retry, timeout adjustment, reduced search or substitute verdict.
No engine work is needed to do the following analysis.

## What the proof covers

The byte pin covers the whole module. The parsed closure ends at safe.
The [reviewed assembly](preservation.md#recorded-evidence) already covers
old-state dependency, Holds iff branch cases, initialization safety, both
step arms (5 and 16 alternatives), all 17 lane exports, production,
production_cases and all_safe. The latter discharges the generated
reachable_safe hypothesis. I found no missing preservation lane or reason
to strengthen I. Keep the syntax and target digests, Common, five lanes,
Join, resolved source and object closure and axiom audits together. The
only allowed dependencies remain propext, Classical.choice and Quot.sound.

The case equivalence is internal to the emitted Action. The trusted parser
and compiler still determine which Action was emitted. A common parsing
mistake on both sides of structural comparison can survive it. The suffix
with directed helpers, guided mutations and runs is outside the theorem.
Neither the Lean proof nor the counts show that each directed helper takes
a genuine production edge. Engine evaluation errors are also outside Holds.

Two small independent reviews are useful now.

* Compare source spans directly with the frozen tree **and emitted terms**.
  Trace declaration use, local scope, operator grouping, literal sets and
  record updates through the 13 commit cuts and extra registration choices,
  paired insertion faults and stale leases. Check the sampling guard and
  decision priority, pre-write facts, stopped and owner overrides, one shared
  post with exactly one write each to s, inp, result, effect and observed,
  and all 18 safe clauses. Keep the 14 existing controls and their actual
  template revision history. Only the pinned translation rerun is recorded
  after repair. For a future separate mapping test use fixed independently
  read term expectations with unchanged source and tree. Alter just emitted
  exclusion to union, reverse a nested conditional, exchange same-typed
  lock operands, drop a chooser membership or substitute post-owner evidence.
  Require the corresponding comparison to catch each change, beyond pin
  rejection. Leave the keyed translator, template and existing tests intact.
* Inventory every production oneOf site with enclosing guards, old-state
  dependencies and a member witness. In particular times minus before
  contains equal, leaseChanges minus exact contains slot, and the dynamic
  take set contains noLease even if values coincide. Check finite sets,
  record projections and updates, integer additions against I and the
  branch tests, and evaluation of pre-bound expressions even on refusals.
  Distinguish a false guard from an undefined expression. Check for missing
  or competing assignments on each enabled path. Record any engine-specific
  uncertainty separately. No claim of engine definedness follows from a
  nonempty domain alone.

For a concrete non-vacuity audit, init_unique and init_establishes both
assume Init. Exhibit `Init initial` by the five literal writes, then
`Reachable initial`. Exhibit `∀ v : Valuation, ∃ w, Step v w` by idleCut
in both arms of step (first when stopped, last when running), using
the actual applyInput post and showing idle does not sample invitation
time. Do not assume old observables survive. These are useful statements
for a separately reviewed witness companion over the frozen base if
mechanized. They imply neither progress beyond idle nor reachability of
any particular commit. For the latter record explicit paths as below.
No new acceptance condition is proposed.

## Freeze expectations separately from observations

Use the following review units under tests/browser_account. Proposed paths
are for later assignments only. Start with data and review notes in
`inventory/`. They are review inputs to the already specified
`ceremony.json`, never a second runtime manifest. Before integration copy
the approved sections exactly into that manifest, check equality against
the reviewed bytes or canonical section digests and freeze its digest
outside generated output. Thereafter the reviewed manifest is the sole
executable expectation source. Keep incomplete sections out of executable
use. No defaults, discovery, automatic refresh or partial success.

1. **Finite contracts — inventory/models.json.** One ordered entry per
   table row. Pin source revision, path, SHA-256, module, transitive imports
   (S includes localweb/account_predicates.qnt, the others standalone),
   init/step/safe, exact nested typed inputs, operations, inapplicable
   values, observables and comparator order. Transcribe literal
   expected.nominal, expected.disabled and expected.mutant arrays from
   Immutable witnesses and controls, then reconcile against declarations
   and separately executed names. Preserve stem order followed by controls,
   spelling and suffixes. The totals are 133 / 10 / 46. Require exactly
   nominal/<name>.itf.json, mutant/<name>.itf.json and sim/0.itf.json
   through sim/999.itf.json per root. Disabled entries identify the attempted
   action and intended .fail() with no ITF. Preserve Rust seed 12345,
   1,000 samples and traces at 60 steps per model, all three directed
   filters and unbounded Veil safe. Keep A and its imports and root separate.
2. **Adversarial pairs — inventory/adversarial.json.** Key each of the 46
   rows by model and literal X in the reviewed positional table. Link
   XSafe in safe, XStep, controlX_run, X_counterexample_run, named
   Rust-first refutation (seed 42, 20,000 samples, 60 steps), intended
   single changed decision and first forbidden observation. From ordinary
   init expand helpers through the common prefix. For each nominal edge
   record old state, production arm, chooser members, guards, typed operands
   and expected post, including enabled refusals. Check intermediate
   expectations, antecedents and both race orders. Require identical input
   sequences for the pair apart from mutation selection. Record first
   differing row (init 0), operand, ordered field path and both literal
   values separately from first XSafe violation and its preceding true
   observation. For example equalDeadline uses checkedAssertion then
   equal/before/acquired/acquired. The control expires with empty committed,
   the changed decision commits a counter. Determine the earliest field
   by the reviewed comparison order, never by the last assertion alone.
   Reconcile against retained trace bytes when available. A filename hash
   alone cannot supply row values. Leave unresolved differences open.
   Freeze assetControls names and expected components verbatim as a distinct
   section, including clean and exact15360 as the only successes.
3. **Arithmetic — inventory/theorems.json and inventory/vectors.json.**
   Transcribe all 20 qualified AccountBounds names from the six proof table
   rows (2 append, 4 encoding, 3 time, 2 identity, 5 sizing, 4 ticket).
   Bind statement, hypotheses, definition, Std closure, source digest,
   command, vector IDs and intended procedure and test names. Keep binding
   assembly references separate from AccountBounds, AccountPort and
   AccountAuth. Review literal inputs, expected outputs and post-state
   independently, including failures. Preserve every table boundary,
   0…1023 encoding lengths and exact and short buffers where possible,
   signed time extremes, equality and first overflow, u64 exhaustion and
   reuse, cookie variants, CRLF, both exclusion arrays, exact and short
   frames, each ticket mismatch and all fence/length/release combinations,
   repeat and distinct restaging. Distinguish positive TTL assumptions
   from invalid policy inputs, frame fit from route limits, and unchanged
   staging on failed completeTicket from terminal abort retirement.
4. **External CASE inventory — inventory/cases.json.** Freeze individually
   expanded IDs within head_matrix, ceremony_matrix, publication_matrix,
   custody_matrix and installed_matrix. For each record the contract
   location, synthetic fixture and setup, route, ordered inputs, barriers,
   fault site, expected return, bytes or accepted prefix, DOM where relevant,
   effects and dispatch counts, durable before/after and cleanup. Include
   refusal and healthy follow-up observations. Enumerate the reviewed
   dimensions explicitly, including Host/Origin/metadata/cookie/framing
   classes, both algorithms and finishes, revocation and capacity races,
   every applicable route at both sides of first and resumed sends with
   each syscall outcome and independent lock contention, each pin and
   custody failure, crash, retry and allocation failures. Preserve all
   installed probes including wireClean, wireScriptByte, wireStyleByte,
   isolated profiles sharing an ID and zero C access even on verified
   login. Identify required joins by matching tuple and cut across S/H/B/P
   and independent V receipt, including both options, both finishes,
   status, logout, first/resumed loss and cleanup retry. Keep exact dynamic
   allocation indices, production anchors and installed identities open
   until their sources exist. Family labels alone cannot stand for cases.

## Next independent slice

Start with models.json and the binding portion of adversarial.json plus
`inventory/binding-witnesses.md` for the source and definedness audit.
Review the five exact lists against the contract, then walk all 33 binding
nominal paths, two disabled attempts and twelve paired changes against
the pinned source. Record any helper edge lacking a production witness
with its first row and guard. Split the remaining adversarial rows by
S/V/H/P, arithmetic by the six theorem groups and CASE expansion by family
for subsequent review. These units need no production implementation.

For the arithmetic witness audit, reconcile the reviewed 4d8fc2986 source
and original complete keyed receipt first. The 104 declarations / 58
theorems excerpt alone lacks a final exit. Compare hypotheses and expected
literal vectors with the definitions, including actual bytes and lengths
where applicable. The checked-in AccountBounds.lean has no guard suite.
The separate future odin/webauth/proofs/AccountBoundsVectors.lean must
have the unchanged proof bytes as prefix followed by reviewed #guard
examples tied to those vector IDs. Keep its own proof entry and audit.
The coordinator alone resolves or obtains both receipts and seals the
reviewed proof references. No incoming packet dependency at runtime.

## Later integration

The coordinator owns immutable run ledgers keyed by commit, manifest,
source and import closure, options, bounds, seeds, tools and Raven pin.
Bind complete log paths and digests, final exits, verdicts, counts, proof
audits and trace hashes. Reuse intact matching passes only. Preserve
original evidence. Reject duplicate, unsafe, missing, extra, reordered,
stale, filtered or truncated records and retain the specified corruption
controls. No secrets, invitations, raw headers or bearer values in evidence.

Dependent work stays blocked pending the original prerequisites including
binding Veil success and independent ownership and race review. Separately
reconcile A at the actual integration revision. Later staged observations
cannot certify this checkout. Preserve its installed fixture, 37/5/10,
ten refutations, 1,000 × 40, replay, launch and ledger witnesses.

Later bind actual production hashes, test entry points and one-site edits,
native vector comparisons, current typed replay from init, packed V in
both engines, clean and changed first divergences, joined traces, asset
reproduction, mount and relocated installed acceptance. Preserve native
and importer checks, safety and sanitizers, package and ledger checks,
default and release gates and independent reviews. Full suite only at
final integration. This design ran no verification and closes no gate.

## Inventory and arithmetic observations on 2027-01-01

At `f8675518f2bc272bb87e70d775973a7c18b7901f`, all 137 binding
field paths agreed with the comparison order in the reviewed model
inventory. The 45 directed binding recordings matched 495 literal rows.
The first differing row and ordered differing fields matched for each
of the twelve pairs (`bcbw1.log`, `bc65chk1.log`). The separate
five-model check matched the 133 ordinary names, ten intended refusals,
46 mutant names, expected directed file identities and 25 step log
hashes (`bcmod2.log`). Selector uses the completed bcs-nom2 ledger.
The failed bcs-nom1 attempt remains recorded. At `754fd57cd` only two
historical log path prefixes were removed (`bc65refchk.log`).
Resolve historical log names against the original private evidence
bundle. No checkout or review packet is an authority at runtime.

The original AccountBounds proof receipt was reused with its unchanged
inputs. The companion includes the 15,703 original proof bytes followed
by 1,202 named guards. Its first attempt failed on nine split function
applications. The correction kept the complete operand sequence.
The coordinator checked both original logs, all three local Lean
source hashes for each invocation, the distribution, tool and Raven pin.

| Commit | Input key | Log | Result |
| --- | --- | --- | --- |
| `4d8fc2986` | `6d184de3f03fa6d551cb0515d99d7a78e47820ebb501f5d4f542a65d6015f21f` | `bb-lean2.log` | Original passed, 104 declarations and 58 theorems |
| `7471bfa12` | `10012b5f1b752df382caf3ded621f3cf3d9049e507f24876ce36a1071ae76a42` | `bcglean1.log` | Companion failed with exit 1 |
| `51ce0adc2` | `2333f47bcdef43a2f90ec69f2e111f233a0da5e39822dd0cfacdb04b6b8c6c18` | `bcglean2.log` | Companion passed with exit 0, 113 declarations and 58 theorems |

Both successful audits reported only propext, Classical.choice and
Quot.sound. The original binding Veil attempt still has **no verdict**.
Native comparisons, packed replay, the remaining inventories and
installed acceptance retain all their independent obligations.

## Directed browser inventory join on 2027-01-01

The five model inventories now share a reviewed diagnostic file.
Each component was checked against the original receipt and actual
ITF rows, including the fields at the first changed row for each pair.

| Model | Directed recordings | Rows | Mutation pairs | Local comparison |
| --- | ---: | ---: | ---: | --- |
| Selector | 30 | 395 | 8 | `bcws2.log` |
| View | 33 | 286 | 9 | `bcwv1.log` |
| Binding | 45 | 495 | 12 | `bcbw1.log` |
| Handoff | 24 | 225 | 6 | `bcwh1.log` |
| Publication | 47 | 759 | 11 | `bcwp2.log` |

The join at `1ec4e094a` preserved all 179 recordings and 2,160 rows.
The ten disabled attempts have no ITF. Local log and trace root
references were made relative. The original files stayed unchanged.
The audit (`bcwmerge1.log`) reproduced SHA-256
`077845d3cf7d7b6182115d3f67b7957b4c9d99947131b7250973c15da405a0b2`.
The [external case design](../../inventory/external-cases.md) is
included at `5d98f8db1`. No external family or production correspondence
is claimed here. The original binding timeout still has no verdict.
There were no new model runs.
