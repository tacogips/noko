-- Decisions of odin/gitfinalize: recovery table, last boundary guards,
-- adoption epoch and the effect of one compare-and-swap on a set of refs.
--
-- Scope: the pure `observe`, `publish_allowed` and `adopt` of
-- odin/gitfinalize/gitfinalize.odin. A successful transition that changes a
-- ref needs live authority, a matching pending intent and the predecessor.
-- It yields the successor and preserves every other ref. A revoked, cancelled,
-- stale or mismatched claim preserves the ref. Reconciliation at the successor
-- never issues a compare-and-swap. Native locking, durability and Git
-- behavior are covered by the process cases and the Quint replay, not here.
-- No holes, no added axioms.

namespace Verified

inductive Tip where
  | unknown
  | missing
  | isP
  | isC
  | other
  deriving DecidableEq

inductive Phase where
  | absent
  | pending
  | conflict
  | done
  deriving DecidableEq

inductive Act where
  | deny
  | startIntent
  | sendCas
  | settleDone
  | recordConflict
  | returnDone
  | reportDivergence
  | reportUnknown
  deriving DecidableEq

/-- The recovery table, written like `observe`. -/
def observe : Bool → Phase → Tip → Act
  | _, _, Tip.unknown => Act.reportUnknown
  | _, _, Tip.missing => Act.reportUnknown
  | false, _, Tip.isP => Act.startIntent
  | false, _, _ => Act.deny
  | true, Phase.absent, _ => Act.deny
  | true, Phase.pending, Tip.isP => Act.sendCas
  | true, Phase.pending, Tip.isC => Act.settleDone
  | true, Phase.pending, _ => Act.recordConflict
  | true, Phase.done, Tip.isC => Act.returnDone
  | true, Phase.done, _ => Act.reportDivergence
  | true, Phase.conflict, _ => Act.reportDivergence

/-- A compare-and-swap is decided exactly for a pending intent with the tip at P. -/
theorem cas_iff (p : Bool) (ph : Phase) (t : Tip) :
    observe p ph t = Act.sendCas ↔ (p = true ∧ ph = Phase.pending ∧ t = Tip.isP) := by
  cases p <;> cases ph <;> cases t <;> decide

/-- Reconciliation at the successor never starts or retries an update. -/
theorem successor_never_updates (p : Bool) (ph : Phase) :
    observe p ph Tip.isC ≠ Act.sendCas ∧ observe p ph Tip.isC ≠ Act.startIntent := by
  cases p <;> cases ph <;> decide

/-- An unreadable or missing tip never decides an effect. -/
theorem unknown_tip_reports (p : Bool) (ph : Phase) :
    observe p ph Tip.unknown = Act.reportUnknown ∧ observe p ph Tip.missing = Act.reportUnknown := by
  cases p <;> cases ph <;> decide

/-- Without a durable intent no action but starting at P and denial exists. -/
theorem no_intent_never_settles (ph : Phase) (t : Tip) :
    observe false ph t ≠ Act.sendCas ∧ observe false ph t ≠ Act.settleDone := by
  cases ph <;> cases t <;> decide

structure Guards where
  owner : Bool
  cursor : Bool
  gen : Bool
  root : Bool
  host : Bool
  binding : Bool
  receipt : Bool
  ws : Bool
  direct : Bool
  exact : Bool
  revoked : Bool
  cancelled : Bool

/-- The Boolean decision, written like `publish_allowed`. -/
def allowed (g : Guards) : Bool :=
  g.owner && g.cursor && g.gen && g.root && g.host && g.binding && g.receipt &&
    g.ws && g.direct && g.exact && !g.revoked && !g.cancelled

/-- The reviewed guards, stated independently. -/
def spec (g : Guards) : Prop :=
  g.owner = true ∧ g.cursor = true ∧ g.gen = true ∧ g.root = true ∧ g.host = true ∧
    g.binding = true ∧ g.receipt = true ∧ g.ws = true ∧ g.direct = true ∧ g.exact = true ∧
    g.revoked = false ∧ g.cancelled = false

theorem allowed_iff (g : Guards) : allowed g = true ↔ spec g := by
  simp [allowed, spec, and_assoc]

theorem denial_revoked (g : Guards) (h : g.revoked = true) : allowed g = false := by
  simp [allowed, h]

theorem denial_cancelled (g : Guards) (h : g.cancelled = true) : allowed g = false := by
  simp [allowed, h]

theorem denial_stale_owner (g : Guards) (h : g.owner = false) : allowed g = false := by
  simp [allowed, h]

theorem denial_claim (g : Guards) (h : g.exact = false) : allowed g = false := by
  simp [allowed, h]

theorem denial_workspace (g : Guards) (h : g.ws = false) : allowed g = false := by
  simp [allowed, h]

theorem denial_generation (g : Guards) (h : g.gen = false) : allowed g = false := by
  simp [allowed, h]

/-- The adoption epoch grows by one and stays bounded. -/
def adopt (e m : Nat) : Option Nat :=
  if e < m then some (e + 1) else none

theorem adopt_monotone (e m n : Nat) (h : adopt e m = some n) : n = e + 1 ∧ n ≤ m := by
  unfold adopt at h
  split at h
  · injection h with hn
    subst hn
    omega
  · cases h

/-- Refs by number. One update changes one ref. -/
def update (refs : Nat → Nat) (r c : Nat) : Nat → Nat :=
  fun x => if x = r then c else refs x

structure Req where
  ref : Nat
  p : Nat
  c : Nat

/-- The ref map after one decided step. -/
def casStep (g : Guards) (a : Act) (refs : Nat → Nat) (q : Req) : Nat → Nat :=
  if allowed g = true ∧ a = Act.sendCas ∧ refs q.ref = q.p then update refs q.ref q.c else refs

/-- A changed ref map proves live authority, a compare-and-swap decision and the
predecessor. It yields the successor and preserves every other ref. -/
theorem cas_effect (g : Guards) (a : Act) (refs : Nat → Nat) (q : Req)
    (h : casStep g a refs q ≠ refs) :
    allowed g = true ∧ a = Act.sendCas ∧ refs q.ref = q.p ∧
      casStep g a refs q q.ref = q.c ∧ ∀ x, x ≠ q.ref → casStep g a refs q x = refs x := by
  by_cases hc : (allowed g = true ∧ a = Act.sendCas ∧ refs q.ref = q.p)
  · have e : casStep g a refs q = update refs q.ref q.c := by
      unfold casStep
      split
      · rfl
      · contradiction
    refine ⟨hc.1, hc.2.1, hc.2.2, ?_, ?_⟩
    · rw [e]
      simp [update]
    · intro x hx
      rw [e]
      simp [update, hx]
  · have e : casStep g a refs q = refs := by
      unfold casStep
      split
      · contradiction
      · rfl
    exact absurd e h

/-- A denied guard set preserves the whole ref map. -/
theorem denied_preserves (g : Guards) (a : Act) (refs : Nat → Nat) (q : Req)
    (h : allowed g = false) : casStep g a refs q = refs := by
  unfold casStep
  simp [h]

theorem revoked_preserves (g : Guards) (a : Act) (refs : Nat → Nat) (q : Req)
    (h : g.revoked = true) : casStep g a refs q = refs :=
  denied_preserves g a refs q (denial_revoked g h)

theorem cancelled_preserves (g : Guards) (a : Act) (refs : Nat → Nat) (q : Req)
    (h : g.cancelled = true) : casStep g a refs q = refs :=
  denied_preserves g a refs q (denial_cancelled g h)

theorem mismatched_claim_preserves (g : Guards) (a : Act) (refs : Nat → Nat) (q : Req)
    (h : g.exact = false) : casStep g a refs q = refs :=
  denied_preserves g a refs q (denial_claim g h)

/-- A moved branch is never overwritten. -/
theorem moved_branch_preserved (g : Guards) (a : Act) (refs : Nat → Nat) (q : Req)
    (h : refs q.ref ≠ q.p) : casStep g a refs q = refs := by
  unfold casStep
  have : ¬ (allowed g = true ∧ a = Act.sendCas ∧ refs q.ref = q.p) := fun hc => h hc.2.2
  simp [this]

/-- A reconciliation decision at the successor changes no ref. -/
theorem reconcile_at_successor_preserves (p : Bool) (ph : Phase) (g : Guards) (refs : Nat → Nat) (q : Req) :
    casStep g (observe p ph Tip.isC) refs q = refs := by
  have hne : observe p ph Tip.isC ≠ Act.sendCas := (successor_never_updates p ph).1
  unfold casStep
  have : ¬ (allowed g = true ∧ observe p ph Tip.isC = Act.sendCas ∧ refs q.ref = q.p) :=
    fun hc => hne hc.2.1
  simp [this]

-- Executable vectors.
example : observe false Phase.absent Tip.isP = Act.startIntent := by decide
example : observe true Phase.pending Tip.isP = Act.sendCas := by decide
example : observe true Phase.pending Tip.isC = Act.settleDone := by decide
example : observe true Phase.pending Tip.other = Act.recordConflict := by decide
example : observe true Phase.done Tip.isC = Act.returnDone := by decide
example : observe true Phase.done Tip.isP = Act.reportDivergence := by decide
example : observe false Phase.absent Tip.isC = Act.deny := by decide
example : observe true Phase.pending Tip.unknown = Act.reportUnknown := by decide
example : observe true Phase.pending Tip.isP ≠ Act.settleDone := by decide
example : allowed ⟨true, true, true, true, true, true, true, true, true, true, false, false⟩ = true := by decide
example : allowed ⟨true, true, true, true, true, true, true, true, true, true, true, false⟩ = false := by decide
example : allowed ⟨true, true, true, true, true, true, true, true, true, false, false, false⟩ = false := by decide
example : adopt 1 4 = some 2 := by decide
example : adopt 4 4 = none := by decide

/-! ## Derived children

The observations are assumed authentic. Native replay, locking and persistence
are covered by process cases. The checks mirror `derived_eligible` and
`derived_publish_allowed`. -/

structure Generation where
  run : Nat
  revision : Nat
  definition : Nat
  policy : Nat
  digest : Nat
  ticket : Nat
  attempt : Nat
  deriving DecidableEq

structure Evidence where
  generation : Generation
  lineage : Nat
  parent : Nat
  parentRevision : Nat
  parentChain : Nat
  deriving DecidableEq

structure Approval where
  repo : Bool
  grant : Bool
  parentGrant : Bool
  policy : Bool

inductive Reason where
  | none
  | identity
  | lineage
  | grant
  | unsupportedPolicy
  deriving DecidableEq

def eligible (e o : Evidence) (a : Approval) : Reason :=
  if e.generation ≠ o.generation then Reason.identity
  else if e.lineage ≠ o.lineage ∨ e.parent ≠ o.parent ∨ e.parentRevision ≠ o.parentRevision ∨
      e.parentChain ≠ o.parentChain then Reason.lineage
  else if a.repo = false ∨ a.grant = false then Reason.grant
  else if a.policy = false then Reason.unsupportedPolicy
  else Reason.none

theorem eligible_exact (e o : Evidence) (a : Approval) (h : eligible e o a = Reason.none) :
    e = o ∧ a.repo = true ∧ a.grant = true ∧ a.policy = true := by
  unfold eligible at h
  split at h
  · cases h
  rename_i hg
  split at h
  · cases h
  rename_i hl
  split at h
  · cases h
  rename_i ha
  split at h
  · cases h
  rename_i hp
  refine ⟨?_, ?_, ?_, ?_⟩
  · obtain ⟨eg, el, epa, erv, ec⟩ := e
    obtain ⟨og, ol, opa, orv, oc⟩ := o
    simp at hg hl
    simp [hg, hl]
  · cases hr : a.repo
    · exact absurd (Or.inl hr) ha
    · rfl
  · cases hr : a.grant
    · exact absurd (Or.inr hr) ha
    · rfl
  · cases hr : a.policy
    · exact absurd hr hp
    · rfl

/-- The authority of a parent never replaces the grant of the child. -/
theorem parent_authority_insufficient (e o : Evidence) (a : Approval) (h : a.grant = false) :
    eligible e o a ≠ Reason.none := by
  intro hc
  have := (eligible_exact e o a hc).2.2.1
  rw [h] at this
  cases this

def derivedStep (g : Guards) (e o : Evidence) (a : Approval) (act : Act) (refs : Nat → Nat)
    (q : Req) : Nat → Nat :=
  if eligible e o a = Reason.none then casStep g act refs q else refs

/-- A derived commit implies exact child evidence with its policy, every
approval, a live exact claim and the predecessor at the tip. -/
theorem derived_commit (g : Guards) (e o : Evidence) (a : Approval) (act : Act) (refs : Nat → Nat)
    (q : Req) (h : derivedStep g e o a act refs q ≠ refs) :
    e = o ∧ a.repo = true ∧ a.grant = true ∧ a.policy = true ∧ spec g ∧ act = Act.sendCas ∧
      refs q.ref = q.p ∧ derivedStep g e o a act refs q q.ref = q.c ∧
      ∀ x, x ≠ q.ref → derivedStep g e o a act refs q x = refs x := by
  by_cases he : eligible e o a = Reason.none
  · have step : derivedStep g e o a act refs q = casStep g act refs q := by
      unfold derivedStep
      simp [he]
    rw [step] at h ⊢
    have x := eligible_exact e o a he
    have y := cas_effect g act refs q h
    exact ⟨x.1, x.2.1, x.2.2.1, x.2.2.2, (allowed_iff g).1 y.1, y.2.1, y.2.2.1, y.2.2.2.1, y.2.2.2.2⟩
  · have step : derivedStep g e o a act refs q = refs := by
      unfold derivedStep
      simp [he]
    exact absurd step h

theorem derived_denied_preserves (g : Guards) (e o : Evidence) (a : Approval) (act : Act)
    (refs : Nat → Nat) (q : Req) (h : eligible e o a ≠ Reason.none) :
    derivedStep g e o a act refs q = refs := by
  unfold derivedStep
  simp [h]

theorem derived_reconcile_at_successor_preserves (p : Bool) (ph : Phase) (g : Guards)
    (e o : Evidence) (a : Approval) (refs : Nat → Nat) (q : Req) :
    derivedStep g e o a (observe p ph Tip.isC) refs q = refs := by
  unfold derivedStep
  split
  · exact reconcile_at_successor_preserves p ph g refs q
  · rfl

-- The same vectors as the Odin tests.
def childVector : Evidence := ⟨⟨8, 3, 0, 0, 0, 1, 1⟩, 0, 7, 5, 0⟩
def fullApproval : Approval := ⟨true, true, true, true⟩

example : eligible childVector childVector fullApproval = Reason.none := by decide
example : eligible childVector { childVector with generation := ⟨9, 3, 0, 0, 0, 1, 1⟩ } fullApproval = Reason.identity := by decide
example : eligible childVector { childVector with generation := ⟨8, 3, 0, 1, 0, 1, 1⟩ } fullApproval = Reason.identity := by decide
example : eligible childVector { childVector with lineage := 1 } fullApproval = Reason.lineage := by decide
example : eligible childVector { childVector with parent := 6 } fullApproval = Reason.lineage := by decide
example : eligible childVector { childVector with parentRevision := 6 } fullApproval = Reason.lineage := by decide
example : eligible childVector { childVector with parentChain := 1 } fullApproval = Reason.lineage := by decide
example : eligible childVector childVector ⟨false, true, true, true⟩ = Reason.grant := by decide
example : eligible childVector childVector ⟨true, false, true, true⟩ = Reason.grant := by decide
example : eligible childVector childVector ⟨true, true, true, false⟩ = Reason.unsupportedPolicy := by decide

end Verified
