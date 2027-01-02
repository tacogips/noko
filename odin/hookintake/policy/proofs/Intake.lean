-- Intake safety for odin/hookintake/policy.
--
-- Scope: one source of the hook ledger beside the R5 delivery cursor. A state
-- holds the replay key bindings, the relay ID bindings, the stored content
-- digest and dead flag of each intake row, the intake sequence, the key count,
-- the dead letter count, the R5 delivery cursor, the one unsettled row and the
-- derived checkpoint. Quotas are fixed parameters of the state. The actions are
--   * take      one request that reached the locked decision, with its replay
--               key, relay ID, content digest, kind support and cancellation,
--   * crashBefore  the same request when the process dies before the commit,
--   * ack       the R5 delivery ack of the unsettled row,
--   * lag       a stale checkpoint, as left by an older writer,
--   * repair    checkpoint reconstruction from the stored evidence,
--   * other     every refusal, read-only open and request that never reached
--               the store.
-- Theorems, all over histories reachable from an empty ledger:
--   * one outcome per scoped relay ID, and no hole in the intake sequence,
--   * a replay key binding and the stored content of a row never change,
--   * a refusal (existing key, cancellation, full quota, unsettled row,
--     exhausted sequence, zero quota) inserts nothing,
--   * intake never moves the delivery cursor, and only ack does,
--   * an alias adds one key and no outcome, a dead letter adds one outcome and
--     no unsettled row, and no dead letter is ever unsettled,
--   * a crash before the commit is the identity, and a retry after a lost
--     reply is the identity,
--   * the checkpoint never passes the intake sequence, and repair makes it
--     equal without touching anything else,
--   * counts stay within quotas and the signed 64-bit maximum.
-- This assumes atomic commits, truthful authentication facts and a truthful
-- content comparison. The native tests own those assumptions. The link to
-- production is the policy replay in odin/hookintake/policy/replay. Every
-- theorem is fully proved and the file adds nothing to the trusted base.

namespace HookIntake

/-- The largest signed 64-bit value. -/
def MAX : Nat := 9223372036854775807

structure St where
  kq : Nat
  oq : Nat
  keyOut : Nat → Option Nat
  relOut : Nat → Option Nat
  cont : Nat → Nat
  dead : Nat → Bool
  n : Nat
  kc : Nat
  dd : Nat
  cursor : Nat
  pend : Option Nat
  ck : Nat

def pc : Option Nat → Nat
  | none => 0
  | some _ => 1

def upd {α : Type} (f : Nat → α) (k : Nat) (v : α) (x : Nat) : α :=
  if x = k then v else f x

theorem upd_eq {α : Type} (f : Nat → α) (k : Nat) (v : α) (x : Nat) (h : x = k) :
    upd f k v x = v := by
  unfold upd
  split <;> first | rfl | contradiction

theorem upd_ne {α : Type} (f : Nat → α) (k : Nat) (v : α) (x : Nat) (h : x ≠ k) :
    upd f k v x = f x := by
  unfold upd
  split <;> first | rfl | contradiction

theorem upd_some_cases (f : Nat → Option Nat) (r v x y : Nat) (h : upd f r (some v) x = some y) :
    (x = r ∧ y = v) ∨ (x ≠ r ∧ f x = some y) := by
  by_cases hx : x = r
  · left
    refine ⟨hx, ?_⟩
    rw [upd_eq f r (some v) x hx] at h
    exact (Option.some.inj h).symm
  · right
    refine ⟨hx, ?_⟩
    rw [upd_ne f r (some v) x hx] at h
    exact h

theorem keep_after_upd (f : Nat → Option Nat) (k0 : Nat) (v : Option Nat) (hk0 : f k0 = none)
    (x y : Nat) (h : f x = some y) : upd f k0 v x = some y := by
  by_cases hx : x = k0
  · rw [hx] at h
    rw [hk0] at h
    cases h
  · rw [upd_ne f k0 v x hx]
    exact h

theorem opt_cases (o : Option Nat) : o = none ∨ ∃ j, o = some j := by
  cases o with
  | none => exact Or.inl rfl
  | some j => exact Or.inr ⟨j, rfl⟩

-- ---------------------------------------------------------------------------
-- The atomic writes
-- ---------------------------------------------------------------------------

/-- A new replay key for an existing relay outcome. -/
def aliasKey (s : St) (k j : Nat) : St :=
  { s with keyOut := upd s.keyOut k (some j), kc := s.kc + 1 }

/-- A new terminal dead letter. No unsettled row, no R5 position. -/
def newDead (s : St) (k r d : Nat) : St :=
  { s with
    keyOut := upd s.keyOut k (some (s.n + 1)),
    relOut := upd s.relOut r (some (s.n + 1)),
    cont := upd s.cont (s.n + 1) d,
    dead := upd s.dead (s.n + 1) true,
    n := s.n + 1, kc := s.kc + 1, dd := s.dd + 1, ck := s.n + 1 }

/-- A new pending outcome with its one unsettled R5 row. -/
def newPending (s : St) (k r d : Nat) : St :=
  { s with
    keyOut := upd s.keyOut k (some (s.n + 1)),
    relOut := upd s.relOut r (some (s.n + 1)),
    cont := upd s.cont (s.n + 1) d,
    dead := upd s.dead (s.n + 1) false,
    n := s.n + 1, kc := s.kc + 1, pend := some (s.n + 1), ck := s.n + 1 }

-- ---------------------------------------------------------------------------
-- The locked decision, in the order of the policy: replay key, relay ID, then
-- capacity. A refusal returns the state unchanged.
-- ---------------------------------------------------------------------------

def takeKnown (s : St) (k d j : Nat) (canc : Bool) : St :=
  if s.cont j = d ∧ s.kc < s.kq ∧ canc = false then aliasKey s k j else s

def takeNew (s : St) (k r d : Nat) (sup canc : Bool) : St :=
  if canc = false ∧ s.kc < s.kq ∧ s.n < s.oq ∧ s.n < MAX then
    (if sup = false then newDead s k r d
     else if s.pend = none ∧ s.cursor < MAX then newPending s k r d else s)
  else s

def takeRel (s : St) (k r d : Nat) (sup canc : Bool) : Option Nat → St
  | some j => takeKnown s k d j canc
  | none => takeNew s k r d sup canc

def takeKey (s : St) (k r d : Nat) (sup canc : Bool) : Option Nat → St
  | some _ => s
  | none => takeRel s k r d sup canc (s.relOut r)

def intake (s : St) (k r d : Nat) (sup canc : Bool) : St :=
  takeKey s k r d sup canc (s.keyOut k)

-- Delivery ack of the one unsettled row.
def ackWith (s : St) : Option Nat → St
  | some _ => { s with cursor := s.cursor + 1, pend := none }
  | none => s

def ack (s : St) : St := ackWith s s.pend

-- A stale checkpoint and its reconstruction from the stored evidence.
def lag (s : St) (m : Nat) : St := if m ≤ s.ck then { s with ck := m } else s

def repair (s : St) : St := { s with ck := s.n }

inductive Act where
  | take (k r d : Nat) (sup canc : Bool)
  | crashBefore (k r d : Nat) (sup canc : Bool)
  | ack
  | lag (m : Nat)
  | repair
  | other

def step (s : St) : Act → St
  | .take k r d sup canc => intake s k r d sup canc
  | .crashBefore _ _ _ _ _ => s
  | .ack => ack s
  | .lag m => lag s m
  | .repair => repair s
  | .other => s

def init (kq oq : Nat) : St :=
  { kq := kq, oq := oq, keyOut := fun _ => none, relOut := fun _ => none,
    cont := fun _ => 0, dead := fun _ => false, n := 0, kc := 0, dd := 0,
    cursor := 0, pend := none, ck := 0 }

-- ---------------------------------------------------------------------------
-- Case analysis of the decision
-- ---------------------------------------------------------------------------

theorem takeKey_some (s : St) (k r d : Nat) (sup canc : Bool) (j : Nat) :
    takeKey s k r d sup canc (some j) = s := rfl

theorem takeKey_none (s : St) (k r d : Nat) (sup canc : Bool) :
    takeKey s k r d sup canc none = takeRel s k r d sup canc (s.relOut r) := rfl

theorem takeRel_some (s : St) (k r d : Nat) (sup canc : Bool) (j : Nat) :
    takeRel s k r d sup canc (some j) = takeKnown s k d j canc := rfl

theorem takeRel_none (s : St) (k r d : Nat) (sup canc : Bool) :
    takeRel s k r d sup canc none = takeNew s k r d sup canc := rfl

theorem intake_some (s : St) (k r d : Nat) (sup canc : Bool) (j0 : Nat)
    (h : s.keyOut k = some j0) : intake s k r d sup canc = s := by
  unfold intake
  rw [h] <;> exact takeKey_some s k r d sup canc j0

theorem intake_known (s : St) (k r d : Nat) (sup canc : Bool) (j : Nat)
    (hk : s.keyOut k = none) (hr : s.relOut r = some j) :
    intake s k r d sup canc = takeKnown s k d j canc := by
  unfold intake
  rw [hk, takeKey_none, hr] <;> exact takeRel_some s k r d sup canc j

theorem intake_new (s : St) (k r d : Nat) (sup canc : Bool)
    (hk : s.keyOut k = none) (hr : s.relOut r = none) :
    intake s k r d sup canc = takeNew s k r d sup canc := by
  unfold intake
  rw [hk, takeKey_none, hr] <;> exact takeRel_none s k r d sup canc

theorem takeKnown_cases (s : St) (k d j : Nat) (canc : Bool) :
    takeKnown s k d j canc = s ∨
    (s.kc < s.kq ∧ canc = false ∧ takeKnown s k d j canc = aliasKey s k j) := by
  by_cases hc : s.cont j = d ∧ s.kc < s.kq ∧ canc = false
  · right
    refine ⟨hc.2.1, hc.2.2, ?_⟩
    unfold takeKnown
    split <;> first | rfl | contradiction
  · left
    unfold takeKnown
    split <;> first | rfl | contradiction

theorem takeNew_cases (s : St) (k r d : Nat) (sup canc : Bool) :
    takeNew s k r d sup canc = s ∨
    (s.kc < s.kq ∧ s.n < s.oq ∧ s.n < MAX ∧ canc = false ∧ sup = false ∧
        takeNew s k r d sup canc = newDead s k r d) ∨
    (s.kc < s.kq ∧ s.n < s.oq ∧ s.n < MAX ∧ canc = false ∧ s.pend = none ∧ s.cursor < MAX ∧
        takeNew s k r d sup canc = newPending s k r d) := by
  by_cases hc : canc = false ∧ s.kc < s.kq ∧ s.n < s.oq ∧ s.n < MAX
  · by_cases hs : sup = false
    · right
      left
      refine ⟨hc.2.1, hc.2.2.1, hc.2.2.2, hc.1, hs, ?_⟩
      unfold takeNew
      repeat' split
      all_goals first | rfl | contradiction
    · by_cases hp : s.pend = none ∧ s.cursor < MAX
      · right
        right
        refine ⟨hc.2.1, hc.2.2.1, hc.2.2.2, hc.1, hp.1, hp.2, ?_⟩
        unfold takeNew
        repeat' split
        all_goals first | rfl | contradiction
      · left
        unfold takeNew
        repeat' split
        all_goals first | rfl | contradiction
  · left
    unfold takeNew
    repeat' split
    all_goals first | rfl | contradiction

/-- The five things a request can do. A refusal is the first. An alias adds a
key. A dead letter and a pending outcome add one outcome. -/
theorem intake_cases (s : St) (k r d : Nat) (sup canc : Bool) :
    intake s k r d sup canc = s ∨
    (∃ j, s.keyOut k = none ∧ s.relOut r = some j ∧ s.kc < s.kq ∧ canc = false ∧
        intake s k r d sup canc = aliasKey s k j) ∨
    (s.keyOut k = none ∧ s.relOut r = none ∧ s.kc < s.kq ∧ s.n < s.oq ∧ s.n < MAX ∧
        canc = false ∧ sup = false ∧ intake s k r d sup canc = newDead s k r d) ∨
    (s.keyOut k = none ∧ s.relOut r = none ∧ s.kc < s.kq ∧ s.n < s.oq ∧ s.n < MAX ∧
        canc = false ∧ s.pend = none ∧ s.cursor < MAX ∧
        intake s k r d sup canc = newPending s k r d) := by
  rcases opt_cases (s.keyOut k) with hk | ⟨j0, hk⟩
  · rcases opt_cases (s.relOut r) with hr | ⟨j, hr⟩
    · rcases takeNew_cases s k r d sup canc with h1 | ⟨a1, a2, a3, a4, a5, h1⟩ |
          ⟨a1, a2, a3, a4, a5, a6, h1⟩
      · left
        rw [intake_new s k r d sup canc hk hr]
        exact h1
      · right
        right
        left
        refine ⟨hk, hr, a1, a2, a3, a4, a5, ?_⟩
        rw [intake_new s k r d sup canc hk hr]
        exact h1
      · right
        right
        right
        refine ⟨hk, hr, a1, a2, a3, a4, a5, a6, ?_⟩
        rw [intake_new s k r d sup canc hk hr]
        exact h1
    · rcases takeKnown_cases s k d j canc with h1 | ⟨a1, a2, h1⟩
      · left
        rw [intake_known s k r d sup canc j hk hr]
        exact h1
      · right
        left
        refine ⟨j, hk, hr, a1, a2, ?_⟩
        rw [intake_known s k r d sup canc j hk hr]
        exact h1
  · left
    exact intake_some s k r d sup canc j0 hk

theorem ack_cases (s : St) :
    ack s = s ∨ (∃ j, s.pend = some j ∧ ack s = { s with cursor := s.cursor + 1, pend := none }) := by
  rcases opt_cases s.pend with hp | ⟨j, hp⟩
  · left
    unfold ack
    rw [hp] <;> rfl
  · right
    refine ⟨j, hp, ?_⟩
    unfold ack
    rw [hp] <;> rfl

-- ---------------------------------------------------------------------------
-- The invariant
-- ---------------------------------------------------------------------------

structure Inv (s : St) : Prop where
  counts : s.n ≤ s.kc ∧ s.kc ≤ s.kq ∧ s.n ≤ s.oq ∧ s.n ≤ MAX ∧ s.cursor ≤ MAX
  keys : ∀ k j, s.keyOut k = some j → 1 ≤ j ∧ j ≤ s.n
  rels : ∀ r j, s.relOut r = some j → 1 ≤ j ∧ j ≤ s.n
  onto : ∀ j, 1 ≤ j → j ≤ s.n → ∃ r, s.relOut r = some j
  inj : ∀ r1 r2 j, s.relOut r1 = some j → s.relOut r2 = some j → r1 = r2
  flow : s.cursor + pc s.pend + s.dd = s.n
  pending : ∀ j, s.pend = some j → 1 ≤ j ∧ j ≤ s.n ∧ s.dead j = false ∧ s.cursor < MAX
  ckle : s.ck ≤ s.n

theorem init_inv (kq oq : Nat) : Inv (init kq oq) := by
  refine { counts := ?_, keys := ?_, rels := ?_, onto := ?_, inj := ?_, flow := ?_,
           pending := ?_, ckle := ?_ }
  · exact ⟨Nat.le_refl _, Nat.zero_le _, Nat.zero_le _, Nat.zero_le _, Nat.zero_le _⟩
  · intro k j h
    have h' : (none : Option Nat) = some j := h
    cases h'
  · intro r j h
    have h' : (none : Option Nat) = some j := h
    cases h'
  · intro j h1 h2
    have h3 : j ≤ 0 := h2
    exfalso
    omega
  · intro r1 r2 j h1 h2
    have h' : (none : Option Nat) = some j := h1
    cases h'
  · rfl
  · intro j h
    have h' : (none : Option Nat) = some j := h
    cases h'
  · exact Nat.le_refl _

theorem aliasKey_inv (s : St) (k r j : Nat) (h : Inv s) (hr : s.relOut r = some j)
    (hkc : s.kc < s.kq) : Inv (aliasKey s k j) := by
  obtain ⟨c1, c2, c3, c4, c5⟩ := h.counts
  have hj := h.rels r j hr
  refine { counts := ?_, keys := ?_, rels := h.rels, onto := h.onto, inj := h.inj,
           flow := h.flow, pending := h.pending, ckle := h.ckle }
  · show s.n ≤ s.kc + 1 ∧ s.kc + 1 ≤ s.kq ∧ s.n ≤ s.oq ∧ s.n ≤ MAX ∧ s.cursor ≤ MAX
    omega
  · intro k' j' hk'
    rcases upd_some_cases s.keyOut k j k' j' hk' with ⟨_, hy⟩ | ⟨_, hy⟩
    · show 1 ≤ j' ∧ j' ≤ s.n
      omega
    · exact h.keys k' j' hy

theorem newDead_inv (s : St) (k r d : Nat) (h : Inv s) (hr : s.relOut r = none)
    (hkc : s.kc < s.kq) (hn : s.n < s.oq) (hm : s.n < MAX) : Inv (newDead s k r d) := by
  obtain ⟨c1, c2, c3, c4, c5⟩ := h.counts
  have hf := h.flow
  refine { counts := ?_, keys := ?_, rels := ?_, onto := ?_, inj := ?_, flow := ?_,
           pending := ?_, ckle := ?_ }
  · show s.n + 1 ≤ s.kc + 1 ∧ s.kc + 1 ≤ s.kq ∧ s.n + 1 ≤ s.oq ∧ s.n + 1 ≤ MAX ∧
        s.cursor ≤ MAX
    omega
  · intro k' j hk'
    rcases upd_some_cases s.keyOut k (s.n + 1) k' j hk' with ⟨_, hy⟩ | ⟨_, hy⟩
    · show 1 ≤ j ∧ j ≤ s.n + 1
      omega
    · have hb := h.keys k' j hy
      show 1 ≤ j ∧ j ≤ s.n + 1
      omega
  · intro r' j hr'
    rcases upd_some_cases s.relOut r (s.n + 1) r' j hr' with ⟨_, hy⟩ | ⟨_, hy⟩
    · show 1 ≤ j ∧ j ≤ s.n + 1
      omega
    · have hb := h.rels r' j hy
      show 1 ≤ j ∧ j ≤ s.n + 1
      omega
  · intro j hj1 hj2
    have hj2' : j ≤ s.n + 1 := hj2
    by_cases hjn : j = s.n + 1
    · refine ⟨r, ?_⟩
      show upd s.relOut r (some (s.n + 1)) r = some j
      rw [upd_eq s.relOut r (some (s.n + 1)) r rfl, hjn]
    · have hjle : j ≤ s.n := by omega
      obtain ⟨r', hr'⟩ := h.onto j hj1 hjle
      have hne : r' ≠ r := by
        intro hh
        rw [hh, hr] at hr'
        cases hr'
      refine ⟨r', ?_⟩
      show upd s.relOut r (some (s.n + 1)) r' = some j
      rw [upd_ne s.relOut r (some (s.n + 1)) r' hne]
      exact hr'
  · intro r1 r2 j hj1 hj2
    rcases upd_some_cases s.relOut r (s.n + 1) r1 j hj1 with ⟨e1, y1⟩ | ⟨e1, y1⟩
    · rcases upd_some_cases s.relOut r (s.n + 1) r2 j hj2 with ⟨e2, y2⟩ | ⟨e2, y2⟩
      · exact e1.trans e2.symm
      · have hb := (h.rels r2 j y2).2
        exfalso
        omega
    · rcases upd_some_cases s.relOut r (s.n + 1) r2 j hj2 with ⟨e2, y2⟩ | ⟨e2, y2⟩
      · have hb := (h.rels r1 j y1).2
        exfalso
        omega
      · exact h.inj r1 r2 j y1 y2
  · show s.cursor + pc s.pend + (s.dd + 1) = s.n + 1
    omega
  · intro j hj
    have hj' : s.pend = some j := hj
    obtain ⟨a1, a2, a3, a4⟩ := h.pending j hj'
    refine ⟨a1, ?_, ?_, a4⟩
    · show j ≤ s.n + 1
      omega
    · show upd s.dead (s.n + 1) true j = false
      rw [upd_ne s.dead (s.n + 1) true j (by omega)]
      exact a3
  · show s.n + 1 ≤ s.n + 1
    exact Nat.le_refl _

theorem newPending_inv (s : St) (k r d : Nat) (h : Inv s) (hr : s.relOut r = none)
    (hkc : s.kc < s.kq) (hn : s.n < s.oq) (hm : s.n < MAX) (hp : s.pend = none)
    (hc : s.cursor < MAX) : Inv (newPending s k r d) := by
  obtain ⟨c1, c2, c3, c4, c5⟩ := h.counts
  have hf := h.flow
  refine { counts := ?_, keys := ?_, rels := ?_, onto := ?_, inj := ?_, flow := ?_,
           pending := ?_, ckle := ?_ }
  · show s.n + 1 ≤ s.kc + 1 ∧ s.kc + 1 ≤ s.kq ∧ s.n + 1 ≤ s.oq ∧ s.n + 1 ≤ MAX ∧
        s.cursor ≤ MAX
    omega
  · intro k' j hk'
    rcases upd_some_cases s.keyOut k (s.n + 1) k' j hk' with ⟨_, hy⟩ | ⟨_, hy⟩
    · show 1 ≤ j ∧ j ≤ s.n + 1
      omega
    · have hb := h.keys k' j hy
      show 1 ≤ j ∧ j ≤ s.n + 1
      omega
  · intro r' j hr'
    rcases upd_some_cases s.relOut r (s.n + 1) r' j hr' with ⟨_, hy⟩ | ⟨_, hy⟩
    · show 1 ≤ j ∧ j ≤ s.n + 1
      omega
    · have hb := h.rels r' j hy
      show 1 ≤ j ∧ j ≤ s.n + 1
      omega
  · intro j hj1 hj2
    have hj2' : j ≤ s.n + 1 := hj2
    by_cases hjn : j = s.n + 1
    · refine ⟨r, ?_⟩
      show upd s.relOut r (some (s.n + 1)) r = some j
      rw [upd_eq s.relOut r (some (s.n + 1)) r rfl, hjn]
    · have hjle : j ≤ s.n := by omega
      obtain ⟨r', hr'⟩ := h.onto j hj1 hjle
      have hne : r' ≠ r := by
        intro hh
        rw [hh, hr] at hr'
        cases hr'
      refine ⟨r', ?_⟩
      show upd s.relOut r (some (s.n + 1)) r' = some j
      rw [upd_ne s.relOut r (some (s.n + 1)) r' hne]
      exact hr'
  · intro r1 r2 j hj1 hj2
    rcases upd_some_cases s.relOut r (s.n + 1) r1 j hj1 with ⟨e1, y1⟩ | ⟨e1, y1⟩
    · rcases upd_some_cases s.relOut r (s.n + 1) r2 j hj2 with ⟨e2, y2⟩ | ⟨e2, y2⟩
      · exact e1.trans e2.symm
      · have hb := (h.rels r2 j y2).2
        exfalso
        omega
    · rcases upd_some_cases s.relOut r (s.n + 1) r2 j hj2 with ⟨e2, y2⟩ | ⟨e2, y2⟩
      · have hb := (h.rels r1 j y1).2
        exfalso
        omega
      · exact h.inj r1 r2 j y1 y2
  · show s.cursor + pc (some (s.n + 1)) + s.dd = s.n + 1
    have h1 : pc (some (s.n + 1)) = 1 := rfl
    have h0 : pc s.pend = 0 := by
      rw [hp] <;> rfl
    omega
  · intro j hj
    have hj' : some (s.n + 1) = some j := hj
    have hjj : s.n + 1 = j := Option.some.inj hj'
    subst hjj
    refine ⟨?_, ?_, ?_, hc⟩
    · omega
    · show s.n + 1 ≤ s.n + 1
      exact Nat.le_refl _
    · show upd s.dead (s.n + 1) false (s.n + 1) = false
      exact upd_eq s.dead (s.n + 1) false (s.n + 1) rfl
  · show s.n + 1 ≤ s.n + 1
    exact Nat.le_refl _

theorem intake_inv (s : St) (k r d : Nat) (sup canc : Bool) (h : Inv s) :
    Inv (intake s k r d sup canc) := by
  rcases intake_cases s k r d sup canc with e | ⟨j, hk, hr, hkc, hcanc, e⟩ |
      ⟨hk, hr, hkc, hn, hm, hcanc, hsup, e⟩ | ⟨hk, hr, hkc, hn, hm, hcanc, hp, hc, e⟩
  · rw [e]
    exact h
  · rw [e]
    exact aliasKey_inv s k r j h hr hkc
  · rw [e]
    exact newDead_inv s k r d h hr hkc hn hm
  · rw [e]
    exact newPending_inv s k r d h hr hkc hn hm hp hc

theorem ack_inv (s : St) (h : Inv s) : Inv (ack s) := by
  rcases ack_cases s with e | ⟨j, hp, e⟩
  · rw [e]
    exact h
  · rw [e]
    obtain ⟨c1, c2, c3, c4, c5⟩ := h.counts
    obtain ⟨p1, p2, p3, p4⟩ := h.pending j hp
    have hf := h.flow
    rw [hp] at hf
    have h1 : pc (some j) = 1 := rfl
    have h0 : pc none = 0 := rfl
    refine { counts := ?_, keys := h.keys, rels := h.rels, onto := h.onto, inj := h.inj,
             flow := ?_, pending := ?_, ckle := h.ckle }
    · show s.n ≤ s.kc ∧ s.kc ≤ s.kq ∧ s.n ≤ s.oq ∧ s.n ≤ MAX ∧ s.cursor + 1 ≤ MAX
      omega
    · show s.cursor + 1 + pc none + s.dd = s.n
      omega
    · intro j' hj'
      have hj'' : (none : Option Nat) = some j' := hj'
      cases hj''

theorem lag_inv (s : St) (m : Nat) (h : Inv s) : Inv (lag s m) := by
  by_cases hm : m ≤ s.ck
  · have e : lag s m = { s with ck := m } := by
      unfold lag
      split <;> first | rfl | contradiction
    rw [e]
    refine { counts := h.counts, keys := h.keys, rels := h.rels, onto := h.onto, inj := h.inj,
             flow := h.flow, pending := h.pending, ckle := ?_ }
    show m ≤ s.n
    have hc := h.ckle
    omega
  · have e : lag s m = s := by
      unfold lag
      split <;> first | rfl | contradiction
    rw [e]
    exact h

theorem repair_inv (s : St) (h : Inv s) : Inv (repair s) := by
  refine { counts := h.counts, keys := h.keys, rels := h.rels, onto := h.onto, inj := h.inj,
           flow := h.flow, pending := h.pending, ckle := ?_ }
  show s.n ≤ s.n
  exact Nat.le_refl _

theorem step_inv (s : St) (a : Act) (h : Inv s) : Inv (step s a) := by
  cases a with
  | take k r d sup canc => exact intake_inv s k r d sup canc h
  | crashBefore k r d sup canc => exact h
  | ack => exact ack_inv s h
  | lag m => exact lag_inv s m h
  | repair => exact repair_inv s h
  | other => exact h

inductive Reach : St → Prop
  | start (kq oq : Nat) : Reach (init kq oq)
  | next {s : St} (a : Act) : Reach s → Reach (step s a)

/-- Every reachable ledger state satisfies the invariant. -/
theorem reach_inv {s : St} (h : Reach s) : Inv s := by
  induction h with
  | start kq oq => exact init_inv kq oq
  | next a _ ih => exact step_inv _ a ih

/-- One outcome per scoped relay ID. -/
theorem unique_outcome_per_relay_key {s : St} (h : Reach s) (r1 r2 j : Nat)
    (h1 : s.relOut r1 = some j) (h2 : s.relOut r2 = some j) : r1 = r2 :=
  (reach_inv h).inj r1 r2 j h1 h2

/-- The intake sequence is contiguous from 1. Every row has a relay ID. -/
theorem intake_sequence_has_no_holes {s : St} (h : Reach s) (j : Nat) (h1 : 1 ≤ j)
    (h2 : j ≤ s.n) : ∃ r, s.relOut r = some j :=
  (reach_inv h).onto j h1 h2

/-- Every replay key points to one stored intake row. -/
theorem every_key_points_to_a_row {s : St} (h : Reach s) (k j : Nat)
    (h1 : s.keyOut k = some j) : 1 ≤ j ∧ j ≤ s.n :=
  (reach_inv h).keys k j h1

/-- Counts stay within quotas and the signed 64-bit maximum. -/
theorem counts_bounded {s : St} (h : Reach s) :
    s.n ≤ s.kc ∧ s.kc ≤ s.kq ∧ s.n ≤ s.oq ∧ s.n ≤ MAX ∧ s.cursor ≤ MAX :=
  (reach_inv h).counts

/-- A dead letter is never the unsettled row. -/
theorem dead_letter_has_no_unsettled_row {s : St} (h : Reach s) (j : Nat)
    (hp : s.pend = some j) : s.dead j = false :=
  ((reach_inv h).pending j hp).2.2.1

/-- Rows, confirmed rows, the unsettled row and dead letters add up. -/
theorem cursor_pending_and_dead_cover_the_sequence {s : St} (h : Reach s) :
    s.cursor + pc s.pend + s.dd = s.n :=
  (reach_inv h).flow

-- ---------------------------------------------------------------------------
-- Stability, refusal and the delivery cursor
-- ---------------------------------------------------------------------------

theorem intake_cursor (s : St) (k r d : Nat) (sup canc : Bool) :
    (intake s k r d sup canc).cursor = s.cursor := by
  rcases intake_cases s k r d sup canc with e | ⟨j, _, _, _, _, e⟩ | ⟨_, _, _, _, _, _, _, e⟩ |
      ⟨_, _, _, _, _, _, _, _, e⟩
  · exact (congrArg (fun t : St => t.cursor) e).trans rfl
  · exact (congrArg (fun t : St => t.cursor) e).trans rfl
  · exact (congrArg (fun t : St => t.cursor) e).trans rfl
  · exact (congrArg (fun t : St => t.cursor) e).trans rfl

/-- Intake never moves the delivery cursor. -/
theorem intake_never_moves_the_cursor (s : St) (k r d : Nat) (sup canc : Bool) :
    (step s (Act.take k r d sup canc)).cursor = s.cursor :=
  intake_cursor s k r d sup canc

theorem lag_cursor (s : St) (m : Nat) : (lag s m).cursor = s.cursor := by
  unfold lag
  split <;> rfl

/-- The delivery cursor moves only through one ack of an unsettled row. -/
theorem delivery_cursor_moves_only_by_ack (s : St) (a : Act)
    (h : (step s a).cursor ≠ s.cursor) : a = Act.ack ∧ s.pend ≠ none := by
  cases a with
  | take k r d sup canc => exact absurd (intake_cursor s k r d sup canc) h
  | crashBefore k r d sup canc => exact (h rfl).elim
  | ack =>
    refine ⟨rfl, ?_⟩
    rcases ack_cases s with e | ⟨j, hp, _⟩
    · exfalso
      apply h
      show (ack s).cursor = s.cursor
      rw [e]
    · rw [hp]
      simp
  | lag m => exact absurd (lag_cursor s m) h
  | repair => exact (h rfl).elim
  | other => exact (h rfl).elim

/-- A replay key binding never changes once made. -/
theorem replay_binding_stable (s : St) (a : Act) (k j : Nat) (h : s.keyOut k = some j) :
    (step s a).keyOut k = some j := by
  cases a with
  | take k0 r d sup canc =>
    show (intake s k0 r d sup canc).keyOut k = some j
    rcases intake_cases s k0 r d sup canc with e | ⟨j', hk, _, _, _, e⟩ |
        ⟨hk, _, _, _, _, _, _, e⟩ | ⟨hk, _, _, _, _, _, _, _, e⟩
    · rw [e]
      exact h
    · rw [e]
      exact keep_after_upd s.keyOut k0 (some j') hk k j h
    · rw [e]
      exact keep_after_upd s.keyOut k0 (some (s.n + 1)) hk k j h
    · rw [e]
      exact keep_after_upd s.keyOut k0 (some (s.n + 1)) hk k j h
  | crashBefore k0 r d sup canc => exact h
  | ack =>
    show (ack s).keyOut k = some j
    rcases ack_cases s with e | ⟨j1, _, e⟩
    · rw [e]
      exact h
    · rw [e]
      exact h
  | lag m =>
    show (lag s m).keyOut k = some j
    unfold lag
    split <;> exact h
  | repair => exact h
  | other => exact h

/-- The stored content of an existing row never changes. -/
theorem outcome_content_immutable (s : St) (a : Act) (j : Nat) (hj : j ≤ s.n) :
    (step s a).cont j = s.cont j := by
  cases a with
  | take k r d sup canc =>
    show (intake s k r d sup canc).cont j = s.cont j
    rcases intake_cases s k r d sup canc with e | ⟨j', _, _, _, _, e⟩ |
        ⟨_, _, _, _, _, _, _, e⟩ | ⟨_, _, _, _, _, _, _, _, e⟩
    · exact (congrArg (fun t : St => t.cont j) e).trans rfl
    · exact (congrArg (fun t : St => t.cont j) e).trans rfl
    · exact (congrArg (fun t : St => t.cont j) e).trans
        (upd_ne s.cont (s.n + 1) d j (by omega))
    · exact (congrArg (fun t : St => t.cont j) e).trans
        (upd_ne s.cont (s.n + 1) d j (by omega))
  | crashBefore k r d sup canc => rfl
  | ack =>
    show (ack s).cont j = s.cont j
    rcases ack_cases s with e | ⟨j1, _, e⟩
    · rw [e]
    · exact (congrArg (fun t : St => t.cont j) e).trans rfl
  | lag m =>
    show (lag s m).cont j = s.cont j
    unfold lag
    split <;> rfl
  | repair => rfl
  | other => rfl

/-- An exact retry or a conflict on a bound replay key inserts nothing. -/
theorem bound_key_inserts_nothing (s : St) (k r d : Nat) (sup canc : Bool) (j : Nat)
    (h : s.keyOut k = some j) : intake s k r d sup canc = s :=
  intake_some s k r d sup canc j h

/-- A cancelled request inserts nothing. -/
theorem cancelled_request_inserts_nothing (s : St) (k r d : Nat) (sup : Bool) :
    intake s k r d sup true = s := by
  rcases intake_cases s k r d sup true with e | ⟨j, _, _, _, hc, _⟩ |
      ⟨_, _, _, _, _, hc, _, _⟩ | ⟨_, _, _, _, _, hc, _, _, _⟩
  · exact e
  · cases hc
  · cases hc
  · cases hc

/-- A full outcome quota inserts nothing for a new relay ID. -/
theorem full_outcome_quota_inserts_nothing (s : St) (k r d : Nat) (sup canc : Bool)
    (hk : s.keyOut k = none) (hr : s.relOut r = none) (hq : s.oq ≤ s.n) :
    intake s k r d sup canc = s := by
  rw [intake_new s k r d sup canc hk hr]
  rcases takeNew_cases s k r d sup canc with e | ⟨_, hn, _, _, _, _⟩ |
      ⟨_, hn, _, _, _, _, _⟩
  · exact e
  · exfalso
    omega
  · exfalso
    omega

/-- A full key quota inserts nothing, not even an alias. -/
theorem full_key_quota_inserts_nothing (s : St) (k r d : Nat) (sup canc : Bool)
    (hq : s.kq ≤ s.kc) : intake s k r d sup canc = s := by
  rcases intake_cases s k r d sup canc with e | ⟨j, _, _, hkc, _, _⟩ |
      ⟨_, _, hkc, _, _, _, _, _⟩ | ⟨_, _, hkc, _, _, _, _, _, _⟩
  · exact e
  · exfalso
    omega
  · exfalso
    omega
  · exfalso
    omega

/-- One unsettled row blocks a new supported outcome. -/
theorem unsettled_row_blocks_new_work (s : St) (k r d : Nat) (canc : Bool)
    (hk : s.keyOut k = none) (hr : s.relOut r = none) (hp : s.pend ≠ none) :
    intake s k r d true canc = s := by
  rw [intake_new s k r d true canc hk hr]
  rcases takeNew_cases s k r d true canc with e | ⟨_, _, _, _, hs, _⟩ |
      ⟨_, _, _, _, hp2, _, _⟩
  · exact e
  · cases hs
  · exact (hp hp2).elim

/-- A dead letter needs an unsupported kind. -/
theorem dead_letter_needs_unsupported_kind (s : St) (k r d : Nat) (sup canc : Bool)
    (e : intake s k r d sup canc = newDead s k r d) (hne : newDead s k r d ≠ s) : sup = false := by
  rcases intake_cases s k r d sup canc with e2 | ⟨j, _, _, _, _, e3⟩ |
      ⟨_, _, _, _, _, _, hs, _⟩ | ⟨_, _, _, _, _, _, _, _, e4⟩
  · exact (hne (e.symm.trans e2)).elim
  · exfalso
    have hx := congrArg (fun t : St => t.n) (e.symm.trans e3)
    have hy : s.n + 1 = s.n := hx
    omega
  · exact hs
  · exfalso
    have hx := congrArg (fun t : St => t.dd) (e.symm.trans e4)
    have hy : s.dd + 1 = s.dd := hx
    omega

-- ---------------------------------------------------------------------------
-- Alias, dead letter, crash and lost reply
-- ---------------------------------------------------------------------------

/-- An alias adds one key and no outcome and moves no cursor. -/
theorem alias_adds_one_key_only (s : St) (k j : Nat) :
    (aliasKey s k j).n = s.n ∧ (aliasKey s k j).kc = s.kc + 1 ∧
    (aliasKey s k j).pend = s.pend ∧ (aliasKey s k j).cursor = s.cursor ∧
    (aliasKey s k j).dd = s.dd ∧ (aliasKey s k j).ck = s.ck :=
  ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩

/-- An alias binds the new key to the existing outcome. -/
theorem alias_binds_the_existing_outcome (s : St) (k r d : Nat) (sup canc : Bool) (j : Nat)
    (hk : s.keyOut k = none) (hr : s.relOut r = some j) (hkc : s.kc < s.kq)
    (hc : s.cont j = d) (hcanc : canc = false) :
    (intake s k r d sup canc).keyOut k = some j := by
  rw [intake_known s k r d sup canc j hk hr]
  have hcond : s.cont j = d ∧ s.kc < s.kq ∧ canc = false := ⟨hc, hkc, hcanc⟩
  have e : takeKnown s k d j canc = aliasKey s k j := by
    unfold takeKnown
    split <;> first | rfl | contradiction
  rw [e]
  exact upd_eq s.keyOut k (some j) k rfl

/-- A dead letter adds one outcome and no unsettled row, moves no cursor and
marks its row dead. -/
theorem dead_letter_adds_one_terminal_row (s : St) (k r d : Nat) :
    (newDead s k r d).n = s.n + 1 ∧ (newDead s k r d).pend = s.pend ∧
    (newDead s k r d).cursor = s.cursor ∧ (newDead s k r d).dd = s.dd + 1 ∧
    (newDead s k r d).dead (s.n + 1) = true := by
  refine ⟨rfl, rfl, rfl, rfl, ?_⟩
  exact upd_eq s.dead (s.n + 1) true (s.n + 1) rfl

/-- A crash before the commit is the identity. -/
theorem crash_before_commit_is_identity (s : St) (k r d : Nat) (sup canc : Bool) :
    step s (Act.crashBefore k r d sup canc) = s := rfl

theorem intake_binds (s : St) (k r d : Nat) (sup canc : Bool) :
    intake s k r d sup canc = s ∨ ∃ j, (intake s k r d sup canc).keyOut k = some j := by
  rcases intake_cases s k r d sup canc with e | ⟨j, _, _, _, _, e⟩ |
      ⟨_, _, _, _, _, _, _, e⟩ | ⟨_, _, _, _, _, _, _, _, e⟩
  · left
    exact e
  · right
    refine ⟨j, ?_⟩
    rw [e]
    exact upd_eq s.keyOut k (some j) k rfl
  · right
    refine ⟨s.n + 1, ?_⟩
    rw [e]
    exact upd_eq s.keyOut k (some (s.n + 1)) k rfl
  · right
    refine ⟨s.n + 1, ?_⟩
    rw [e]
    exact upd_eq s.keyOut k (some (s.n + 1)) k rfl

/-- A fresh retry after a commit whose reply was lost changes nothing more. -/
theorem lost_reply_retry_is_identity (s : St) (k r d : Nat) (sup canc : Bool) :
    intake (intake s k r d sup canc) k r d sup canc = intake s k r d sup canc := by
  rcases intake_binds s k r d sup canc with e | ⟨j, hj⟩
  · rw [e]
    exact e
  · exact intake_some (intake s k r d sup canc) k r d sup canc j hj

-- ---------------------------------------------------------------------------
-- Checkpoint
-- ---------------------------------------------------------------------------

/-- The checkpoint never passes the intake sequence on a reachable state. An
ahead value is therefore evidence of corruption. -/
theorem checkpoint_never_ahead {s : St} (h : Reach s) : s.ck ≤ s.n :=
  (reach_inv h).ckle

/-- A commit moves the checkpoint with the new intake row. -/
theorem commit_makes_checkpoint_equal (s : St) (k r d : Nat) :
    (newDead s k r d).ck = (newDead s k r d).n ∧
    (newPending s k r d).ck = (newPending s k r d).n := ⟨rfl, rfl⟩

/-- Reconstruction sets the checkpoint to the stored evidence and touches
nothing else. -/
theorem repair_reconstructs_the_checkpoint (s : St) :
    (repair s).ck = (repair s).n ∧ (repair s).cursor = s.cursor ∧ (repair s).pend = s.pend ∧
    (repair s).n = s.n ∧ (repair s).kc = s.kc ∧ (repair s).dd = s.dd := ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩

theorem repair_keeps_every_binding (s : St) :
    (repair s).keyOut = s.keyOut ∧ (repair s).relOut = s.relOut ∧ (repair s).cont = s.cont ∧
    (repair s).dead = s.dead := ⟨rfl, rfl, rfl, rfl⟩

theorem repair_is_idempotent (s : St) : repair (repair s) = repair s := rfl

-- ---------------------------------------------------------------------------
-- Zero and maximum bounds
-- ---------------------------------------------------------------------------

theorem intake_n (s : St) (k r d : Nat) (sup canc : Bool) :
    (intake s k r d sup canc).n = s.n ∨
    ((intake s k r d sup canc).n = s.n + 1 ∧ s.n < s.oq ∧ s.n < MAX) := by
  rcases intake_cases s k r d sup canc with e | ⟨j, _, _, _, _, e⟩ |
      ⟨_, _, _, hn, hm, _, _, e⟩ | ⟨_, _, _, hn, hm, _, _, _, e⟩
  · exact Or.inl ((congrArg (fun t : St => t.n) e).trans rfl)
  · exact Or.inl ((congrArg (fun t : St => t.n) e).trans rfl)
  · exact Or.inr ⟨(congrArg (fun t : St => t.n) e).trans rfl, hn, hm⟩
  · exact Or.inr ⟨(congrArg (fun t : St => t.n) e).trans rfl, hn, hm⟩

/-- A zero outcome quota allocates no outcome. -/
theorem zero_outcome_quota_allocates_nothing (s : St) (k r d : Nat) (sup canc : Bool)
    (hq : s.oq = 0) : (intake s k r d sup canc).n = s.n := by
  rcases intake_n s k r d sup canc with h | ⟨_, h2, _⟩
  · exact h
  · exfalso
    omega

/-- A zero key quota inserts nothing at all. -/
theorem zero_key_quota_inserts_nothing (s : St) (k r d : Nat) (sup canc : Bool)
    (hq : s.kq = 0) : intake s k r d sup canc = s :=
  full_key_quota_inserts_nothing s k r d sup canc (by omega)

/-- At the signed 64-bit maximum the intake sequence cannot grow or wrap. -/
theorem exhausted_sequence_allocates_nothing (s : St) (k r d : Nat) (sup canc : Bool)
    (hm : s.n = MAX) : (intake s k r d sup canc).n = s.n := by
  rcases intake_n s k r d sup canc with h | ⟨_, _, h3⟩
  · exact h
  · exfalso
    omega

/-- At the signed 64-bit maximum cursor no new unsettled row is created. -/
theorem exhausted_cursor_creates_no_unsettled_row (s : St) (k r d : Nat) (sup canc : Bool)
    (hc : s.cursor = MAX) : (intake s k r d sup canc).pend = s.pend := by
  rcases intake_cases s k r d sup canc with e | ⟨j, _, _, _, _, e⟩ |
      ⟨_, _, _, _, _, _, _, e⟩ | ⟨_, _, _, _, _, _, _, hc2, e⟩
  · exact (congrArg (fun t : St => t.pend) e).trans rfl
  · exact (congrArg (fun t : St => t.pend) e).trans rfl
  · exact (congrArg (fun t : St => t.pend) e).trans rfl
  · exfalso
    omega

end HookIntake
