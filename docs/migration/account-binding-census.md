# Account binding census

**Invariant to prove.** For every finite path from the original `init` through
zero or more original `step` transitions, the entire last valuation
`(s, inp, result, effect, observed)` satisfies the original `safe`. This
includes refusals, stutters, loss, cleanup and restart, with no depth limit.

## Decision and evidence boundary

Keep **no verdict** for B in [the ceremony contract](browser-ceremony-models.md).
The input is `odin/webauth/account_binding.qnt` at
`67743bcffc47b660cb89defb8fb480fa2938030e`, SHA-256
`6cb7a4d89a15a09b356968b693e62fc6e24b0e3999e49d83f5497206d51ebba9`.
The coordinator reports a separate Veil timeout at 180 s, about 39 s compiling
and 141 s searching, checker RSS above 14 GB near timeout on a shared 32 GB
host. Process-group cleanup returned EPERM and all children are reported gone.
This was a timeout, with no basis for a system-kill retry. Preserve the cleanup
error alongside the timeout. Rust simulation, directed checks and the twelve
named negatives are reported successful. They exercise witnesses and controls
but cannot establish universal safety. This is source analysis only. No logs
were opened, no exit code or log path inferred and no new verification run made.

## A reachable subset

Count different values, never paths. Use only production `step`, mutation
`"none"`. Unless specified use exact current owner, acquired locks, before
deadlines, current-incarnation generation 1 request, matching kind and challenge,
verified raw finish, asserted zero and room. Options always use generation 1.
A successful take replaces the ceremony lease with its own request. Leave the
invitation exact and before until the final samples.

1. Before starting anything choose either hash for the eventual slot. For
   hashA leave rowB absent or load prior or device via `observeExistingRow`.
   For hashB leave both absent. These **4** pairs remain distinct by slot
   hash and bystander row. No later external row load is needed.
2. Build **15** first-incarnation histories. For each ID independently leave
   unused, start login options only, or start and take at equality (consumed
   without work). That gives nine. Alternatively choose one ID, complete a
   login through commit on the original subject, reserve hashA and try the
   full-population confirmed insert. It clears work without inserting and
   leaves highWater 1. Give the other ID any of the three earlier histories.
   These six have a distinct committed bit. Crash once. Restart clears
   pending and work but preserves all three history sets, rows, stored
   subject and highWater. All fifteen have the original zero-count subject,
   no enrollment and an empty slot.
3. In incarnation 2 choose **2** ways to assign one ID to a login and the
   other to later work. Start **both** options now, while U is enabled,
   choosing login or registration for the second ID as in step 4. Leave
   that ceremony pending. For the first login take choose **2** generations.
   Before verification sample from stored using **7** classes, exact, uuid,
   credential, algorithm, key_bytes, key_length or backup. Each is enabled
   with counter zero. Login checks equality with the sampled snapshot at
   commit, so keeping it unchanged permits assertions 0, 1 and 2. Commit
   persists the tuple with that counter. Reserve the chosen absent hash
   (identity 1 or 2) and insert confirmed. Leave provisional, complete
   delivery, or complete then logout on that hash without deletion, giving
   **3** phases including retired. The slot retains generation and committed
   subject. No further reservation is required.
4. For the other ID choose **2** take generations. Count **60** combinations
   of the preceding committed counter and this ID's checked work per generation
   as shown below. Stop before the second commit. A nonempty slot does not
   disable options, take or verification.
5. Independently resample live subject from stored (**10** distinct choices
   below), set invite to any of **4** classes and choose **3** ages. Leave
   before or issue registration options at equal or after on an already
   started ID. The acquired cut samples age before the identity refusal,
   without changing work. Finally use replaceOwner with **4** pin classes.
   Replacement alone does not latch loss. All these states remain running.

For step 4, at most one of uuid, credential, algorithm, key_length and backup
already has its replacement value. Take the first four in that order that
actually differ, plus exact and the key_bytes toggle. These six enabled
samples preserve the stored counter. Add disabled, missing and the two other
counter values for ten distinct samples. Each sample derives from stored,
never from the last live sample.
The second options already succeeded before any uuid change. Take it now
and sample before verification. Registration verification records any of
the ten snapshots with asserted −1. For login the six enabled same-counter
samples allow respectively three, one or zero assertions. At positive stored
counts also use counter_zero with all three assertions.

| Stored counter | Login pairs | Registration snapshots | Total |
| --- | ---: | ---: | ---: |
| 0 | 6 × 3 | 10 | 28 |
| 1 | 6 × 1 + 3 | 10 | 19 |
| 2 | 0 + 3 | 10 | 13 |

The masks recover the old history and the new committed ID. Slot, rows,
stored, work (including snapshot, kind, assertion and lease), live subject,
invite, age and owner recover every remaining choice. Thus even retaining
only `s` gives at least

    4 × 15 × 2 × 2 × 7 × 3 × 2 × (28 + 19 + 13) × 10 × 4 × 3 × 4
    = 290,304,000 distinct State values.

For **each** append any one of these state-preserving last cuts. Their
different `inp` records distinguish full valuations even when outcomes agree.

| Cut | Count | Reason |
| --- | ---: | --- |
| idle | 1 | Always enabled |
| Registration options | 16 | Two IDs × four times × busy or uncertain store. No age sample or owner observation |
| Delete | 6 | Two hashes × busy, failed or substituted. Retirement required or unconfirmed |
| Logout | 6 | Three hash operands including none × busy or uncertain host |
| Delivery | 2 | Exact lease, complete, before, busy or uncertain host |
| Eligibility | 4 | Exact lease, before, either store or host alone busy or uncertain |

The last three rows cannot observe loss under those locks, even with a
replaced owner. Stale delivery or binding also leaves state intact. This
yields **10,160,640,000** full reachable valuations (35 per core), before
counting any other families. This is a mathematical lower bound, independent
of the checker's storage strategy.

## Resource decision

Do not extend the unchanged search on this host. Even a hypothetical eight
bytes per distinct full valuation would take 81.3 GB decimal before queues,
tables or runtime. Even with all 32 GB available the allowance would be
about 3.15 bytes each. An explicit traversal finishing in 141 s would need
over 72 million new full valuations/s for this subset alone. Doubling the
wall limit to 360 s with the same compile cost still requires about 32
million/s. Isolation cannot supply that memory for an ordinary full-state
table. These are conditional costs, not measurements of Veil's layout or
proof that compression is impossible. RSS alone gives neither throughput
nor distance to closure. There is no evidence of a nearly exhausted frontier
or bounded memory plateau to justify a longer run. No identical retry or Java.

## Smallest supplementary proof to review

Use one inductive strengthening and one-step symbolic case proofs on the
source relation. Avoid storing a visited set even for `s`. Prove the following
contract in a separate Lean target before relying on any implementation.
Here V is the complete valuation, R is the original step and I is the
conjunction of the supporting facts below on its State component.

    init(v) → I(v.s) ∧ safe(v)
    ∀ v w, I(v.s) → R(v,w) → I(w.s) ∧ safe(w)
    ∀ v, Reachable(init,R,v) → safe(v)

Derive the last by path induction. No incoming observable is assumed safe
in the step lemma. Every production guard and right hand side reads only
old `s` and fresh choices. Prove this dependency from the source and prove
both directions of the correspondence between R and the union of generated
cases, including every output. The proof quantifies over all incoming
observables and checks every resulting valuation, including edges back to
the same core. It need not compute an exact reachable count.

Start I with these claims, each owed at init and preserved on every branch.

* Incarnation is 1 or 2. History sets contain only A/B identities through
  that incarnation, committed ⊆ consumed ⊆ started. Each pending ceremony
  has its current identity started and unconsumed. An absent ceremony is
  noCeremony. A non-idle work item names a current consumed ID, with current
  incarnation, valid kind and phase. Taken and checked are uncommitted,
  committed and reserved are committed. Reserved implies empty slot and a
  positive work slotId equal to highWater. Use canonical noWork for idle.
* Redemptions stay in 0…1, highWater in 0…2. Each owned-row equivalence in
  ownedRows holds. Empty means noSlot. Other slots are provisional, live
  or retired with a modeled hash, current incarnation and positive slotId
  at most highWater. A nonempty slot implies nonempty started, excluding
  prior/device overwrite. Stopped implies cleared ceremonies and work and
  no provisional or live slot.

For example, consume removes pending before creating work. Restart cancels
work and makes the new identity bits fresh without clearing old history.
Reserve advances highWater only on empty, insert needs reserved work and
an absent row, and restart strands the held row. Revocation can reset stored
and registered independently of redemptions. Never assume stored equals
subject, snapshot stays current, owner replacement implies stop, or that
work excludes a live slot. If induction fails, distinguish a reachable
failure from a missing supporting lemma. Prove any stronger fact from init
and preservation before use.

Bind the proof to the pinned Quint bytes. Use a checked embedding of only
the syntax used by the transitive closure of init, step and safe. Require
an independently reviewed source-to-term mapping with exact declaration,
type, field, literal, guard and branch coverage. Parse the pinned source,
check the embedded syntax tree structurally against it and prove the case
expansion equivalent to its semantics. Reject drift, unsupported constructs,
unresolved names, omitted alternatives and extra assumptions. A handwritten
lookalike or digest alone cannot establish correspondence. Preserve integer
arithmetic, set semantics, record updates, nested choices, branch priority
and simultaneous assignment. Keep the mapping and its trust boundary visible
in review. No new axioms, admits or unchecked solver results.

Split on the two step arms and their original alternatives. Stopped retains
idle, owner, options, deletion and restart. Running retains options, take,
verification, commit, reservation, insertion, delivery, cookie, eligibility,
deletion, logout, external (including owner and revocation), both existing-row
loads, restart and idle. Keep symbolic operands with exact membership proofs,
including all 13 commit cuts and extra registration populations, paired faults,
stale leases and clock failures. Expand applyInput once with the monotone
invitation guard, decide precedence and final stopped/owner evidence overrides
on pre-bound values. Share lemmas for unchanged fields, latch, cancel, retire
and erase. Split local conditionals only as needed. No cross-product of
unrelated histories or pruning by successful result.

Check the literal safe conjunction on init and every case. It includes
repeatCeremonySafe, doubleRedeemSafe, equalDeadlineSafe, equalInvitationSafe,
changedSubjectSafe, staleCountSafe, cookieReentrySafe, registerLoginSafe,
reuseSlotSafe, wrapSlotSafe, evictLiveSafe, reviveLogoutSafe, committedAfterTake,
ownedRows, deliveryBeforeActivation, authorityLossSafe and both final range
and stopped-slot clauses. Preserve even fields unused by these predicates.
Reject a missing case, changed observable or removed conjunct in independent
mapping controls. A failed proof remains open.

## Gates

This proposal adds no execution or acceptance rule. Keep the original
exhaustive Veil requirement open even if the supplement succeeds. Preserve
the prior evidence separately. Future coordinator evidence needs keyed source
and import closure, translation and proof inputs, options, bounds, seeds,
tools and Raven revision, complete log paths and digests, final exits,
verdicts and applicable counts or proof audit. Reuse only intact matching
passes. Retain B's 1,000 simulations at 60 steps, 33 nominal including
controls, two disabled and twelve mutant cases and named refutations.
Current consumer replay and first-divergence mutation checks remain separate.

Independent design and proof work can proceed. Dependent B implementation,
including binding, worker and publication integration, mount wiring and
installed acceptance, remains gated. Preserve A, the other four models,
arithmetic proofs and vectors, independent reviews, joined traces, assets,
native safety, package, release and final integration checks. Eligibility
still grants no reader operation. C and later slices remain open.
