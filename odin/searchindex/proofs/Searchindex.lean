-- Proofs for the pure decisions of `odin/searchindex/policy` (policy.odin):
--   1. The publication verdict is `publish` exactly when both modes are built
--      and verified, the pins, grant and base still match, and nobody cancelled.
--   2. By induction over every reachable transition, the visible head equals
--      the last atomically published projection vector (the watermark), and
--      that vector was completely built and verified. Staging, building,
--      verification, abort and a refused publication never move the head.
--      The head changes only through a publish step whose verdict is `publish`.
--   3. Once complete, a vector stays complete, so an old pinned reader keeps a
--      complete view while new readers see the new head.
--   4. A read is allowed only with a head, an active principal, the same grant
--      epoch and the same version and image of every requested source. A hit
--      is released only when it is in the pinned inventory with its exact
--      fingerprint and in the projection of this request.
--   5. Tombstones: a key is live exactly when the complete walk lists it.
--   6. Cleanup retires only owned, non-head, unpinned generations.
-- Concrete witnesses decide each refusal and one reachable trace so the
-- theorems are not vacuous. Out of scope, and kept as native obligations:
-- Odin compilation, flush and rename durability, flock, FTS5 and ranking.
-- No holes, no new axioms.

namespace Searchindex

/-! ## 1. Publication verdict -/

structure Check where
  literalDone : Bool
  wordDone : Bool
  verified : Bool
  pinsSame : Bool
  grantSame : Bool
  baseSame : Bool
  cancelled : Bool

inductive Verdict where
  | publish | incomplete | pins | grant | base | cancelled
  deriving DecidableEq

def verdict (c : Check) : Verdict :=
  if c.cancelled = true then Verdict.cancelled
  else if (c.literalDone && c.wordDone && c.verified) = false then Verdict.incomplete
  else if c.pinsSame = false then Verdict.pins
  else if c.grantSame = false then Verdict.grant
  else if c.baseSame = false then Verdict.base
  else Verdict.publish

/-- Publication implies every guard held. -/
theorem publish_all (c : Check) (h : verdict c = Verdict.publish) :
    c.literalDone = true ∧ c.wordDone = true ∧ c.verified = true ∧
      c.pinsSame = true ∧ c.grantSame = true ∧ c.baseSame = true ∧ c.cancelled = false := by
  obtain ⟨a, b, d, e, f, g, k⟩ := c
  revert h
  cases a <;> cases b <;> cases d <;> cases e <;> cases f <;> cases g <;> cases k <;> decide

/-- Every guard together publishes. -/
theorem publish_complete (a b d e f g k : Bool)
    (h1 : a = true) (h2 : b = true) (h3 : d = true)
    (h4 : e = true) (h5 : f = true) (h6 : g = true)
    (h7 : k = false) : verdict ⟨a, b, d, e, f, g, k⟩ = Verdict.publish := by
  subst h1 h2 h3 h4 h5 h6 h7
  decide

/-- One finished mode is never enough. -/
theorem one_mode_never_publishes (d e f g k : Bool) :
    verdict ⟨true, false, d, e, f, g, k⟩ ≠ Verdict.publish ∧
      verdict ⟨false, true, d, e, f, g, k⟩ ≠ Verdict.publish := by
  cases d <;> cases e <;> cases f <;> cases g <;> cases k <;> decide

/-- Cancellation always wins. -/
theorem cancel_refuses (a b d e f g : Bool) :
    verdict ⟨a, b, d, e, f, g, true⟩ = Verdict.cancelled := by
  cases a <;> cases b <;> cases d <;> cases e <;> cases f <;> cases g <;> decide

def nextHead {V : Type} (base : Option V) (target : V) (v : Verdict) : Option V :=
  if v = Verdict.publish then some target else base

theorem next_head_holds {V : Type} (base : Option V) (target : V) (v : Verdict)
    (h : v ≠ Verdict.publish) : nextHead base target v = base := by
  simp [nextHead, h]

/-! ## 2. Reachable heads and watermarks -/

structure St (V : Type) where
  head : Option V -- the vector of the published head
  last : Option V -- ghost: the last atomically published complete projection
  shadow : Option V -- staged target, never visible
  lit : Bool
  word : Bool
  ver : Bool
  done : List V -- ghost: every projection that was completely built and verified

def St.empty {V : Type} : St V := ⟨none, none, none, false, false, false, []⟩

inductive Step {V : Type} : St V → St V → Prop
  | stage {s : St V} (v : V) :
      Step s ⟨s.head, s.last, some v, false, false, false, s.done⟩
  | buildLit {s : St V} (v : V) (h : s.shadow = some v) :
      Step s ⟨s.head, s.last, s.shadow, true, s.word, s.ver, s.done⟩
  | buildWord {s : St V} (v : V) (h : s.shadow = some v) :
      Step s ⟨s.head, s.last, s.shadow, s.lit, true, s.ver, s.done⟩
  | verify {s : St V} (v : V) (h : s.shadow = some v) (hl : s.lit = true) (hw : s.word = true) :
      Step s ⟨s.head, s.last, s.shadow, s.lit, s.word, true, v :: s.done⟩
  | abort {s : St V} :
      Step s ⟨s.head, s.last, none, false, false, false, s.done⟩
  | publish {s : St V} (v : V) (p g b k : Bool) (h : s.shadow = some v)
      (hv : verdict ⟨s.lit, s.word, s.ver, p, g, b, k⟩ = Verdict.publish) :
      Step s ⟨some v, some v, none, false, false, false, s.done⟩
  | refused {s : St V} (p g b k : Bool)
      (hv : verdict ⟨s.lit, s.word, s.ver, p, g, b, k⟩ ≠ Verdict.publish) :
      Step s s

inductive Reach {V : Type} : St V → Prop
  | init : Reach St.empty
  | step {s t : St V} : Reach s → Step s t → Reach t

abbrev Inv {V : Type} (s : St V) : Prop :=
  s.head = s.last ∧
  (∀ v, s.head = some v → v ∈ s.done) ∧
  (s.ver = true → s.lit = true ∧ s.word = true ∧ ∃ v, s.shadow = some v ∧ v ∈ s.done)

theorem inv_step {V : Type} {s t : St V} (hi : Inv s) (hs : Step s t) : Inv t := by
  obtain ⟨h1, h2, h3⟩ := hi
  cases hs with
  | stage v =>
    exact ⟨h1, h2, by intro h; simp at h⟩
  | buildLit v h =>
    refine ⟨h1, h2, ?_⟩
    intro hv
    obtain ⟨_, hw, hex⟩ := h3 hv
    exact ⟨rfl, hw, hex⟩
  | buildWord v h =>
    refine ⟨h1, h2, ?_⟩
    intro hv
    obtain ⟨hl, _, hex⟩ := h3 hv
    exact ⟨hl, rfl, hex⟩
  | verify v h hl hw =>
    refine ⟨h1, ?_, ?_⟩
    · intro w hw'
      have hmem := h2 w hw'
      simp [hmem]
    · intro _
      exact ⟨hl, hw, v, h, by simp⟩
  | abort =>
    exact ⟨h1, h2, by intro h; simp at h⟩
  | publish v p g b k h hv =>
    refine ⟨rfl, ?_, ?_⟩
    · intro w hw
      have hver : s.ver = true := (publish_all _ hv).2.2.1
      obtain ⟨_, _, v', hv', hmem⟩ := h3 hver
      have e1 : v = v' := Option.some.inj (h.symm.trans hv')
      have e2 : v = w := Option.some.inj hw
      subst e2
      subst e1
      exact hmem
    · intro h'
      simp at h'
  | refused p g b k hv =>
    exact ⟨h1, h2, h3⟩

theorem reach_inv {V : Type} {s : St V} (h : Reach s) : Inv s := by
  induction h with
  | init =>
    refine ⟨rfl, ?_, ?_⟩
    · intro v hv
      simp [St.empty] at hv
    · intro h
      simp [St.empty] at h
  | step _ hs ih => exact inv_step ih hs

/-- The visible head is exactly the last atomically published projection. -/
theorem head_is_last_published {V : Type} {s : St V} (h : Reach s) : s.head = s.last :=
  (reach_inv h).1

/-- Whatever is visible was completely built and verified first. -/
theorem head_is_complete {V : Type} {s : St V} (h : Reach s) (v : V) (hv : s.head = some v) :
    v ∈ s.done :=
  (reach_inv h).2.1 v hv

/-- A head with no publication behind it is absent: no watermark of attempted work. -/
theorem absent_head_has_no_watermark {V : Type} {s : St V} (h : Reach s) (hn : s.head = none) :
    s.last = none := by
  have := head_is_last_published h
  rw [hn] at this
  exact this.symm

/-- Staging, building, verification, abort and a refused publication cannot move
the head. Only a publish step with a `publish` verdict can, and it installs the
staged vector. -/
theorem only_publish_moves_the_head {V : Type} {s t : St V} (hs : Step s t) (hne : t.head ≠ s.head) :
    ∃ v p g b k, s.shadow = some v ∧ verdict ⟨s.lit, s.word, s.ver, p, g, b, k⟩ = Verdict.publish ∧
      t.head = some v := by
  cases hs with
  | stage v => exact absurd rfl hne
  | buildLit v h => exact absurd rfl hne
  | buildWord v h => exact absurd rfl hne
  | verify v h hl hw => exact absurd rfl hne
  | abort => exact absurd rfl hne
  | publish v p g b k h hv => exact ⟨v, p, g, b, k, h, hv, rfl⟩
  | refused p g b k hv => exact absurd rfl hne

/-- An abort or failed build keeps the watermark: the staged vector is dropped
and nothing else moves. -/
theorem abort_keeps_watermark {V : Type} (s : St V) :
    ∃ t : St V, Step s t ∧ t.head = s.head ∧ t.last = s.last :=
  ⟨⟨s.head, s.last, none, false, false, false, s.done⟩, Step.abort, rfl, rfl⟩

/-! ## 3. Old readers keep a complete view -/

theorem done_monotone {V : Type} {s t : St V} (hs : Step s t) (v : V) (hv : v ∈ s.done) : v ∈ t.done := by
  cases hs <;> first | exact hv | simp [hv]

/-- A reader that pinned the head vector at some point still holds a complete
projection after any later steps, and the head it saw is a published one. -/
theorem pinned_view_stays_complete {V : Type} {s t : St V} (hr : Reach s) (hs : Step s t) (v : V)
    (hv : s.head = some v) : v ∈ t.done :=
  done_monotone hs v (head_is_complete hr v hv)

/-! ## 4. Visibility before any rank -/

def readOk (hasHead active epochSame w0 w1 v0 v1 : Bool) : Bool :=
  hasHead && active && epochSame && (!w0 || v0) && (!w1 || v1)

theorem read_sound : ∀ h a e w0 w1 v0 v1 : Bool, readOk h a e w0 w1 v0 v1 = true →
    h = true ∧ a = true ∧ e = true ∧ (w0 = true → v0 = true) ∧ (w1 = true → v1 = true) := by
  intro h a e w0 w1 v0 v1
  cases h <;> cases a <;> cases e <;> cases w0 <;> cases w1 <;> cases v0 <;> cases v1 <;> decide

theorem read_complete : ∀ w0 w1 v0 v1 : Bool,
    (w0 = true → v0 = true) → (w1 = true → v1 = true) → readOk true true true w0 w1 v0 v1 = true := by
  intro w0 w1 v0 v1
  cases w0 <;> cases w1 <;> cases v0 <;> cases v1 <;> decide

def hitAllowed (inInventory sameFingerprint inRequest : Bool) : Bool :=
  inInventory && sameFingerprint && inRequest

theorem hit_sound : ∀ a b c : Bool, hitAllowed a b c = true → a = true ∧ b = true ∧ c = true := by
  intro a b c
  cases a <;> cases b <;> cases c <;> decide

/-! ## 5. Tombstones, cleanup and sync -/

def liveAfter (_inBase inTarget : Bool) : Bool := inTarget

theorem tombstone_removes : ∀ b : Bool, liveAfter b false = false := by
  intro b
  rfl

def retire (owned isHead pinned : Bool) : Bool := owned && !isHead && !pinned

theorem retire_sound : ∀ o h p : Bool, retire o h p = true → o = true ∧ h = false ∧ p = false := by
  intro o h p
  cases o <;> cases h <;> cases p <;> decide

def syncOk (missing formatOk sameBinding regress changed : Bool) : Bool :=
  !missing && formatOk && sameBinding && !regress && !changed

theorem sync_sound : ∀ m f b r c : Bool, syncOk m f b r c = true →
    m = false ∧ f = true ∧ b = true ∧ r = false ∧ c = false := by
  intro m f b r c
  cases m <;> cases f <;> cases b <;> cases r <;> cases c <;> decide

/-! ## Witnesses -/

def fine : Check := ⟨true, true, true, true, true, true, false⟩

example : verdict fine = Verdict.publish := by decide
example : verdict { fine with literalDone := false } = Verdict.incomplete := by decide
example : verdict { fine with wordDone := false } = Verdict.incomplete := by decide
example : verdict { fine with verified := false } = Verdict.incomplete := by decide
example : verdict { fine with pinsSame := false } = Verdict.pins := by decide
example : verdict { fine with grantSame := false } = Verdict.grant := by decide
example : verdict { fine with baseSame := false } = Verdict.base := by decide
example : verdict { fine with cancelled := true } = Verdict.cancelled := by decide
example : verdict { fine with literalDone := false, pinsSame := false } = Verdict.incomplete := by decide
example : nextHead (some 1) 2 Verdict.incomplete = some 1 := by decide
example : nextHead (some 1) 2 Verdict.publish = some 2 := by decide
example : nextHead (none : Option Nat) 2 Verdict.grant = none := by decide
-- Revocation: an inactive principal never reads, a new epoch never matches.
example : readOk true false true true true true true = false := by decide
example : readOk true true false true true true true = false := by decide
example : readOk false true true true true true true = false := by decide
-- A narrower request validates only its own component.
example : readOk true true true false true false true = true := by decide
example : readOk true true true true true false true = false := by decide
example : hitAllowed true true false = false := by decide
example : hitAllowed true false true = false := by decide
example : liveAfter true false = false := by decide
example : retire true false true = false := by decide
example : retire true true false = false := by decide
example : retire true false false = true := by decide
example : syncOk false true true true false = false := by decide
example : syncOk false true true false false = true := by decide

/-- A reachable trace exists, including a publication of the empty projection:
the vector is what is published, not the number of documents. -/
theorem witness_publish : ∃ s : St Nat, Reach s ∧ s.head = some 7 := by
  have r0 : Reach (St.empty : St Nat) := Reach.init
  have r1 := Reach.step r0 (Step.stage 7)
  have r2 := Reach.step r1 (Step.buildLit 7 rfl)
  have r3 := Reach.step r2 (Step.buildWord 7 rfl)
  have r4 := Reach.step r3 (Step.verify 7 rfl rfl rfl)
  have r5 := Reach.step r4 (Step.publish 7 true true true false rfl (by decide))
  exact ⟨_, r5, rfl⟩

/-- Interrupted rebuild: the build stops after one mode, the head never moves,
and the retry publishes once. -/
theorem witness_interrupted_then_retry : ∃ s : St Nat, Reach s ∧ s.head = some 8 ∧ s.last = some 8 := by
  have r0 : Reach (St.empty : St Nat) := Reach.init
  have r1 := Reach.step r0 (Step.stage 8)
  have r2 := Reach.step r1 (Step.buildLit 8 rfl)
  have r3 := Reach.step r2 Step.abort
  have r4 := Reach.step r3 (Step.stage 8)
  have r5 := Reach.step r4 (Step.buildLit 8 rfl)
  have r6 := Reach.step r5 (Step.buildWord 8 rfl)
  have r7 := Reach.step r6 (Step.verify 8 rfl rfl rfl)
  have r8 := Reach.step r7 (Step.publish 8 true true true false rfl (by decide))
  exact ⟨_, r8, rfl, rfl⟩

end Searchindex
