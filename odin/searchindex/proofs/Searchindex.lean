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

/-! ## Acknowledgement and restart provenance -/

def acknowledged (installed flushed : Bool) : Bool := installed && flushed

theorem acknowledge_sound (installed flushed : Bool) :
    acknowledged installed flushed = true ↔ installed = true ∧ flushed = true := by
  simp [acknowledged]

theorem unflushed_install_is_visible {V : Type} {s t : St V}
    (hr : Reach s) (hs : Step s t) (moved : t.head ≠ s.head) :
    (∃ v, t.head = some v ∧ v ∈ t.done) ∧ acknowledged true false = false := by
  obtain ⟨v, p, g, b, k, _, _, hv⟩ := only_publish_moves_the_head hs moved
  exact ⟨⟨v, hv, head_is_complete (Reach.step hr hs) v hv⟩, rfl⟩

inductive Recovery {V : Type} (prior installed : Option V) :
    Bool → Bool → Option V → Prop
  | priorIntact (newIntact : Bool) : Recovery prior installed true newIntact prior
  | installedIntact (oldIntact : Bool) : Recovery prior installed oldIntact true installed

theorem recovery_provenance {V : Type} {prior installed observed : Option V}
    {oldIntact newIntact : Bool} (h : Recovery prior installed oldIntact newIntact observed) :
    (oldIntact = true ∧ observed = prior) ∨ (newIntact = true ∧ observed = installed) := by
  cases h
  · exact Or.inl ⟨rfl, rfl⟩
  · exact Or.inr ⟨rfl, rfl⟩

/-! ## Read authority and source coverage -/

structure SourceCursor where
  present : Bool
  version : Nat
  image : Nat

structure ReadVector where
  principal : Nat
  epoch : Nat
  board : SourceCursor
  notes : SourceCursor

structure ReadRequest where
  active : Bool
  board : Bool
  notes : Bool
  current : ReadVector

inductive ReadVerdict where
  | allow | missing | widening | revoked | stale
  deriving DecidableEq

def covered (want : Bool) (indexed : SourceCursor) : Bool := !want || indexed.present

def fresh (want : Bool) (indexed current : SourceCursor) : Bool :=
  !want || (current.present && decide (indexed.version = current.version) &&
    decide (indexed.image = current.image))

def coverage (indexed : ReadVector) (q : ReadRequest) : Bool :=
  covered q.board indexed.board && covered q.notes indexed.notes

def freshness (indexed : ReadVector) (q : ReadRequest) : Bool :=
  decide (indexed.principal = q.current.principal) && decide (indexed.epoch = q.current.epoch) &&
  fresh q.board indexed.board q.current.board && fresh q.notes indexed.notes q.current.notes

def readDecision (head : Option ReadVector) (q : ReadRequest) : ReadVerdict :=
  match head with
  | none => .missing
  | some indexed =>
    if !coverage indexed q then .widening
    else if !q.active then .revoked
    else if !freshness indexed q then .stale
    else .allow

theorem read_refusal_priority (indexed : ReadVector) (q : ReadRequest) :
    readDecision none q = .missing ∧
    (readDecision (some indexed) q = .widening ↔ coverage indexed q = false) ∧
    (readDecision (some indexed) q = .revoked ↔ coverage indexed q = true ∧ q.active = false) ∧
    (readDecision (some indexed) q = .stale ↔
      coverage indexed q = true ∧ q.active = true ∧ freshness indexed q = false) := by
  cases hc : coverage indexed q <;> cases ha : q.active <;> cases hf : freshness indexed q <;>
    simp [readDecision, hc, ha, hf]

theorem typed_read_allow (indexed : ReadVector) (q : ReadRequest) :
    readDecision (some indexed) q = .allow ↔ q.active = true ∧
      indexed.principal = q.current.principal ∧ indexed.epoch = q.current.epoch ∧
      (q.board = true → indexed.board.present = true ∧ q.current.board.present = true ∧
        indexed.board.version = q.current.board.version ∧ indexed.board.image = q.current.board.image) ∧
      (q.notes = true → indexed.notes.present = true ∧ q.current.notes.present = true ∧
        indexed.notes.version = q.current.notes.version ∧ indexed.notes.image = q.current.notes.image) := by
  have allowed : readDecision (some indexed) q = .allow ↔
      coverage indexed q = true ∧ q.active = true ∧ freshness indexed q = true := by
    cases hc : coverage indexed q <;> cases ha : q.active <;> cases hf : freshness indexed q <;>
      simp [readDecision, hc, ha, hf]
  rw [allowed]
  cases hb : q.board <;> cases hn : q.notes <;>
    simp [coverage, freshness, covered, fresh, hb, hn, and_assoc, and_left_comm, and_comm]

theorem allowed_release (indexed : ReadVector) (before after : ReadRequest)
    (a b c : Bool) (indexedFp currentFp : Nat)
    (hbefore : readDecision (some indexed) before = .allow)
    (hafter : readDecision (some indexed) after = .allow)
    (same : b = true → indexedFp = currentFp)
    (hit : hitAllowed a b c = true) :
    before.active = true ∧ after.active = true ∧ a = true ∧ c = true ∧ indexedFp = currentFp := by
  obtain ⟨ha, hb, hc⟩ := hit_sound a b c hit
  exact ⟨((typed_read_allow indexed before).1 hbefore).1,
    ((typed_read_allow indexed after).1 hafter).1, ha, hc, same hb⟩

private def bothIndexed : ReadVector := ⟨1, 1, ⟨true, 1, 9⟩, ⟨true, 0, 7⟩⟩
private def bothNow : ReadRequest := ⟨true, true, true, bothIndexed⟩
example : readDecision (some bothIndexed) { bothNow with current := { bothIndexed with principal := 2 } } =
    .stale := by decide
example : readDecision (some { bothIndexed with notes := ⟨false, 0, 7⟩ }) bothNow = .widening := by decide
example : readDecision (some bothIndexed)
    { bothNow with current := { bothIndexed with notes := ⟨false, 0, 7⟩ } } = .stale := by decide
example : readDecision (some bothIndexed)
    { bothNow with notes := false, current := { bothIndexed with notes := ⟨false, 0, 7⟩ } } = .allow := by decide

/-! ## Live generation handles

Publication extends an immutable store under a fresh generation. Reader tokens
refer to exact tuples, including for equal projections published at different IDs.
-/

structure Verified (V : Type) where
  id : Nat
  projection : V

structure Live (V : Type) where
  build : St (Verified V)
  store : Nat → Option (Verified V)
  pins : Nat → Option (Verified V)

def mapPut {X : Type} (m : Nat → Option X) (id : Nat) (value : Option X) :
    Nat → Option X := fun n => if n = id then value else m n

def Live.empty {V : Type} : Live V := ⟨St.empty, fun _ => none, fun _ => none⟩

def referenced {V : Type} (s : Live V) (id : Nat) : Prop :=
  ∃ token view, s.pins token = some view ∧ view.id = id

def isHead {V : Type} (s : Live V) (id : Nat) : Prop :=
  ∃ view, s.build.head = some view ∧ view.id = id

def reclaimable {V : Type} (s : Live V) (id : Nat) (owned : Bool) : Prop :=
  retire owned false false = true ∧ ¬isHead s id ∧ ¬referenced s id

theorem reclaim_keeps_pin {V : Type} {s : Live V} {id token : Nat} {v : Verified V}
    {owned : Bool} (allow : reclaimable s id owned) (held : s.pins token = some v) :
    v.id ≠ id := by
  exact fun same => allow.2.2 ⟨token, v, held, same⟩

inductive LiveStep {V : Type} : Live V → Option Nat → Live V → Prop
  | build {s : Live V} {b : St (Verified V)}
      (step : Step s.build b) (headUnchanged : b.head = s.build.head)
      (reserve : ∀ v, b.shadow = some v → s.store v.id = none) :
      LiveStep s none { s with build := b }
  | install {s : Live V} (v : Verified V) (p g b k : Bool)
      (shadow : s.build.shadow = some v) (guard : verdict ⟨s.build.lit, s.build.word, s.build.ver, p, g, b, k⟩ = .publish)
      (freshId : s.store v.id = none) :
      LiveStep s none { s with build := ⟨some v, some v, none, false, false, false, s.build.done⟩,
                               store := mapPut s.store v.id (some v) }
  | pin {s : Live V} (token : Nat) (v : Verified V)
      (head : s.build.head = some v) (free : s.pins token = none) :
      LiveStep s none { s with pins := mapPut s.pins token (some v) }
  | unpin {s : Live V} (token : Nat) :
      LiveStep s (some token) { s with pins := mapPut s.pins token none }
  | reclaim {s : Live V} (id : Nat) (owned : Bool)
      (allow : reclaimable s id owned) :
      LiveStep s none { s with store := mapPut s.store id none }
  | skip {s : Live V} : LiveStep s none s

inductive LiveReach {V : Type} : Live V → Prop
  | init : LiveReach Live.empty
  | step {s t : Live V} {release : Option Nat} : LiveReach s → LiveStep s release t → LiveReach t

def LiveInv {V : Type} (s : Live V) : Prop :=
  Reach s.build ∧
  (∀ v, s.build.head = some v → s.store v.id = some v) ∧
  (∀ token v, s.pins token = some v → s.store v.id = some v)

theorem live_step {V : Type} {s t : Live V} {release : Option Nat}
    (hi : LiveInv s) (hs : LiveStep s release t) : LiveInv t := by
  obtain ⟨reachable, head, pins⟩ := hi
  cases hs with
  | build step same _ =>
    exact ⟨Reach.step reachable step, fun v hv => head v (same ▸ hv), pins⟩
  | install v p g b k shadow guard freshId =>
    refine ⟨Reach.step reachable (Step.publish v p g b k shadow guard), ?_, ?_⟩
    · intro new hn
      simp only [Option.some.injEq] at hn
      subst new
      simp [mapPut]
    · intro token view hp
      have old := pins token view hp
      have distinct : view.id ≠ v.id := by
        intro equal
        rw [equal, freshId] at old
        contradiction
      simpa [mapPut, distinct] using old
  | pin token v hv _ =>
    refine ⟨reachable, head, ?_⟩
    intro reader view hp
    by_cases equal : reader = token
    · have same : v = view := by simpa [mapPut, equal] using hp
      exact same ▸ head v hv
    · exact pins reader view (by simpa [mapPut, equal] using hp)
  | unpin token =>
    refine ⟨reachable, head, ?_⟩
    intro reader view hp
    by_cases equal : reader = token
    · simp [mapPut, equal] at hp
    · exact pins reader view (by simpa [mapPut, equal] using hp)
  | reclaim id _ allow =>
    refine ⟨reachable, ?_, ?_⟩
    · intro v hv
      have distinct : v.id ≠ id := fun equal => allow.2.1 ⟨v, hv, equal⟩
      simpa [mapPut, distinct] using head v hv
    · intro token v hv
      have distinct := reclaim_keeps_pin allow hv
      simpa [mapPut, distinct] using pins token v hv
  | skip => exact ⟨reachable, head, pins⟩

theorem reachable_live {V : Type} {s : Live V} (h : LiveReach s) : LiveInv s := by
  induction h with
  | init =>
    exact ⟨Reach.init, fun _ h => by contradiction, fun _ _ h => by contradiction⟩
  | step _ step ih => exact live_step ih step

theorem live_store_verified {V : Type} {s : Live V} (h : LiveReach s) :
    ∀ id v, s.store id = some v → v ∈ s.build.done := by
  induction h with
  | init => intro _ _ hv; contradiction
  | step reachable step ih =>
    intro id v hv
    cases step with
    | build change _ _ => exact done_monotone change v (ih id v hv)
    | install target p g b k shadow guard _ =>
      by_cases same : id = target.id
      · have exactTuple : target = v := by simpa [mapPut, same] using hv
        obtain ⟨_, _, verified, _⟩ := publish_all _ guard
        obtain ⟨_, _, built, stagedTuple, member⟩ := (reach_inv (reachable_live reachable).1).2.2 verified
        have exactStage : built = target := Option.some.inj (stagedTuple.symm.trans shadow)
        exact (exactStage.trans exactTuple) ▸ member
      · exact ih id v (by simpa [mapPut, same] using hv)
    | reclaim retired _ _ =>
      by_cases same : id = retired
      · simp [mapPut, same] at hv
      · exact ih id v (by simpa [mapPut, same] using hv)
    | _ => exact ih id v hv

inductive KeepsToken {V : Type} (token : Nat) : Live V → Live V → Prop
  | refl (s : Live V) : KeepsToken token s s
  | step {s t u : Live V} {release : Option Nat} : KeepsToken token s t →
      LiveStep t release u → release ≠ some token → KeepsToken token s u

theorem token_unchanged {V : Type} {s t : Live V} {token : Nat} {view : Verified V}
    (pin : s.pins token = some view) (h : KeepsToken token s t) :
    t.pins token = some view := by
  induction h with
  | refl => exact pin
  | step _ step different ih =>
    cases step with
    | pin token' v _ free =>
      have distinct : token ≠ token' := by
        intro equal
        rw [equal, free] at ih
        contradiction
      simpa [mapPut, distinct] using ih
    | unpin token' =>
      have distinct : token ≠ token' := fun equal => different (congrArg some equal.symm)
      simpa [mapPut, distinct] using ih
    | _ => exact ih

theorem pinned_tuple_retained {V : Type} {s t : Live V} {token : Nat} {view : Verified V}
    (reachable : LiveReach s) (pin : s.pins token = some view) (h : KeepsToken token s t) :
    t.pins token = some view ∧ t.store view.id = some view := by
  have endReach : LiveReach t := by
    induction h with
    | refl => exact reachable
    | step _ step _ ih => exact LiveReach.step ih step
  have pinEnd := token_unchanged pin h
  exact ⟨pinEnd, (reachable_live endReach).2.2 token view pinEnd⟩

private def staged {V : Type} (b : St (Verified V)) (v : Verified V) :
    St (Verified V) := ⟨b.head, b.last, some v, false, false, false, b.done⟩

private def installed {V : Type} (s : Live V) (v : Verified V) : Live V :=
  { s with build := ⟨some v, some v, none, false, false, false, v :: s.build.done⟩,
           store := mapPut s.store v.id (some v) }

private theorem install_fresh {V : Type} {s : Live V} (reachable : LiveReach s)
    (v : Verified V) (freshId : s.store v.id = none) : LiveReach (installed s v) := by
  have reserved : ∀ w, (staged s.build v).shadow = some w → s.store w.id = none := by
    intro w hw
    have same : v = w := Option.some.inj hw
    exact same ▸ freshId
  have r1 := LiveReach.step reachable (LiveStep.build (Step.stage v) rfl reserved)
  have r2 := LiveReach.step r1 (LiveStep.build (Step.buildLit v rfl) rfl reserved)
  have r3 := LiveReach.step r2 (LiveStep.build (Step.buildWord v rfl) rfl reserved)
  have r4 := LiveReach.step r3 (LiveStep.build (Step.verify v rfl rfl rfl) rfl reserved)
  exact LiveReach.step r4 (LiveStep.install v true true true false rfl rfl freshId)

theorem two_readers_last_release :
    ∃ held one released swept : Live Nat,
      LiveReach held ∧ LiveReach one ∧ LiveReach released ∧ LiveReach swept ∧
      held.build.head = some ⟨2, 42⟩ ∧
      held.store 1 = some ⟨1, 42⟩ ∧
      held.pins 10 = some ⟨1, 42⟩ ∧ held.pins 11 = some ⟨1, 42⟩ ∧
      referenced held 1 ∧ referenced one 1 ∧ ¬referenced released 1 ∧ swept.store 1 = none := by
  let first : Verified Nat := ⟨1, 42⟩
  let second : Verified Nat := ⟨2, 42⟩
  let a := installed Live.empty first
  have ra : LiveReach a := install_fresh LiveReach.init first rfl
  let b := { a with pins := mapPut a.pins 10 (some first) }
  have rb : LiveReach b := LiveReach.step ra (LiveStep.pin 10 first rfl rfl)
  let c := { b with pins := mapPut b.pins 11 (some first) }
  have rc : LiveReach c := LiveReach.step rb (LiveStep.pin 11 first rfl rfl)
  let held := installed c second
  have rh : LiveReach held := install_fresh rc second rfl
  -- The skipped reclaim with both pins, then with only token 11.
  have rhSkipped : LiveReach held := LiveReach.step rh LiveStep.skip
  let one := { held with pins := mapPut held.pins 10 none }
  have ro : LiveReach one := LiveReach.step rhSkipped (LiveStep.unpin 10)
  have roSkipped : LiveReach one := LiveReach.step ro LiveStep.skip
  let released := { one with pins := mapPut one.pins 11 none }
  have rr : LiveReach released := LiveReach.step roSkipped (LiveStep.unpin 11)
  have noPin : ¬referenced released 1 := by
    rintro ⟨token, v, hp, _⟩
    by_cases t11 : token = 11
    · simp [released, mapPut, t11] at hp
    · by_cases t10 : token = 10 <;>
        simp [released, one, held, installed, c, b, a, Live.empty, mapPut, t11, t10] at hp
  have nonHead : ¬isHead released 1 := by
    rintro ⟨v, hv, id⟩
    have same : second = v := Option.some.inj hv
    exact (by decide : second.id ≠ 1) (same ▸ id)
  let swept := { released with store := mapPut released.store 1 none }
  have rs : LiveReach swept := LiveReach.step rr (LiveStep.reclaim 1 true ⟨by decide, nonHead, noPin⟩)
  exact ⟨held, one, released, swept, rh, ro, rr, rs, rfl, rfl, rfl, rfl,
    ⟨10, first, rfl, rfl⟩, ⟨11, first, rfl, rfl⟩, noPin, rfl⟩

end Searchindex
