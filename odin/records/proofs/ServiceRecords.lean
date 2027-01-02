-- Checked record transition of odin/records/records.odin (`decide`) over the
-- R5 memory decision (`memory.decide` with an empty receipt).
--
-- One stream is a head: present, live and a revision. Absence reads as
-- revision zero. A deleted head keeps its positive revision as a fence.
-- The theorems cover, by induction over arbitrary call traces:
--   * an accepted change advances exactly one stream by exactly one,
--   * every other stream stays equal,
--   * a refusal (noop, conflict, overflow) changes nothing,
--   * revisions never decrease and never exceed the signed maximum,
--   * no expectation below a committed delete can ever append there.
-- Filesystem durability stays a native check. No admit, no added axiom.

namespace ServiceRecords

-- Versions fit a signed 64 bit column (memory.MAX_VERSION).
def MAX : Nat := 9223372036854775807

inductive Op where
  | set
  | del
  deriving DecidableEq

inductive Verdict where
  | applied
  | noop
  | conflict
  | overflow
  deriving DecidableEq

-- The memory verb after records.decide maps a set to Put or Update.
inductive Verb where
  | put
  | update
  | delete
  deriving DecidableEq

structure Head where
  present : Bool
  live : Bool
  rev : Nat

def absent : Head := ⟨false, false, 0⟩

def verbOf (op : Op) (h : Head) : Verb :=
  match op with
  | .del => Verb.delete
  | .set => if h.live = true then Verb.update else Verb.put

-- memory.live_head: a row exists and is live.
def liveHead (h : Head) : Bool := h.present && h.live

-- Put needs a missing or deleted head. Update and delete need a live head.
def stateBad (v : Verb) (h : Head) : Bool :=
  match v with
  | .put => liveHead h
  | .update => !liveHead h
  | .delete => !liveHead h

-- memory.decide with an empty receipt: expectation, state, exhaustion.
def memVerdict (v : Verb) (h : Head) (e : Nat) : Verdict :=
  if e ≠ h.rev then Verdict.conflict
  else if stateBad v h = true then Verdict.conflict
  else if MAX ≤ h.rev then Verdict.overflow
  else Verdict.applied

-- records.decide: a matching delete of a missing or deleted head is a noop.
def verdictOf (op : Op) (h : Head) (e : Nat) : Verdict :=
  if op = Op.del ∧ h.rev = e ∧ h.live = false then Verdict.noop
  else memVerdict (verbOf op h) h e

def revAfter (op : Op) (h : Head) (e : Nat) : Nat :=
  if verdictOf op h e = Verdict.applied then h.rev + 1 else h.rev

def liveAfter (op : Op) : Bool :=
  match op with
  | .set => true
  | .del => false

/-! ## One head -/

theorem memVerdict_applied (v : Verb) (h : Head) (e : Nat)
    (hv : memVerdict v h e = Verdict.applied) : e = h.rev ∧ h.rev < MAX := by
  unfold memVerdict at hv
  split at hv
  · cases hv
  · split at hv
    · cases hv
    · split at hv
      · cases hv
      · constructor <;> omega

-- An accepted call carries the exact expectation and leaves room to advance.
theorem verdict_applied (op : Op) (h : Head) (e : Nat)
    (hv : verdictOf op h e = Verdict.applied) : e = h.rev ∧ h.rev < MAX := by
  unfold verdictOf at hv
  split at hv
  · cases hv
  · exact memVerdict_applied _ _ _ hv

theorem revAfter_applied (op : Op) (h : Head) (e : Nat)
    (hv : verdictOf op h e = Verdict.applied) : revAfter op h e = h.rev + 1 := by
  simp [revAfter, hv]

theorem revAfter_refused (op : Op) (h : Head) (e : Nat)
    (hv : verdictOf op h e ≠ Verdict.applied) : revAfter op h e = h.rev := by
  simp [revAfter, hv]

/-! ## Many streams -/

variable {S : Type} [DecidableEq S]

def put (st : S → Head) (s : S) (h : Head) : S → Head :=
  fun t => if t = s then h else st t

-- One call on stream s: the head changes only for an accepted change.
def applyCall (st : S → Head) (s : S) (op : Op) (e : Nat) : S → Head :=
  if verdictOf op (st s) e = Verdict.applied then
    put st s ⟨true, liveAfter op, (st s).rev + 1⟩
  else st

theorem put_same (st : S → Head) (s : S) (h : Head) : put st s h s = h := by
  simp [put]

theorem put_other (st : S → Head) (s t : S) (h : Head) (ht : t ≠ s) :
    put st s h t = st t := by
  simp [put, ht]

theorem applyCall_refused (st : S → Head) (s : S) (op : Op) (e : Nat)
    (hv : verdictOf op (st s) e ≠ Verdict.applied) : applyCall st s op e = st := by
  simp [applyCall, hv]

theorem applyCall_head (st : S → Head) (s : S) (op : Op) (e : Nat)
    (hv : verdictOf op (st s) e = Verdict.applied) :
    applyCall st s op e s = ⟨true, liveAfter op, (st s).rev + 1⟩ := by
  simp [applyCall, put, hv]

theorem applyCall_rev (st : S → Head) (s : S) (op : Op) (e : Nat)
    (hv : verdictOf op (st s) e = Verdict.applied) :
    (applyCall st s op e s).rev = (st s).rev + 1 := by
  simp [applyCall, put, hv]

theorem applyCall_applied_other (st : S → Head) (s : S) (op : Op) (e : Nat)
    (hv : verdictOf op (st s) e = Verdict.applied) (t : S) (ht : t ≠ s) :
    applyCall st s op e t = st t := by
  simp [applyCall, put, hv, ht]

-- Any call leaves every other stream equal, accepted or refused.
theorem applyCall_other (st : S → Head) (s : S) (op : Op) (e : Nat) (t : S)
    (ht : t ≠ s) : applyCall st s op e t = st t := by
  by_cases hv : verdictOf op (st s) e = Verdict.applied
  · exact applyCall_applied_other st s op e hv t ht
  · rw [applyCall_refused st s op e hv]

-- An accepted change strictly advances one stream by one and no other.
theorem accepted_advances_exactly_one (st : S → Head) (s : S) (op : Op) (e : Nat)
    (hv : verdictOf op (st s) e = Verdict.applied) :
    e = (st s).rev ∧ (st s).rev < MAX ∧
      (applyCall st s op e s).rev = (st s).rev + 1 ∧
      (∀ t, t ≠ s → applyCall st s op e t = st t) := by
  obtain ⟨h1, h2⟩ := verdict_applied op (st s) e hv
  exact ⟨h1, h2, applyCall_rev st s op e hv, fun t ht => applyCall_applied_other st s op e hv t ht⟩

-- A refusal (noop, conflict or overflow) changes nothing at all.
theorem refusal_changes_nothing (st : S → Head) (s : S) (op : Op) (e : Nat)
    (hv : verdictOf op (st s) e ≠ Verdict.applied) : applyCall st s op e = st :=
  applyCall_refused st s op e hv

-- A wrong expectation is refused.
theorem stale_refused (st : S → Head) (s : S) (op : Op) (e : Nat)
    (hne : e ≠ (st s).rev) : applyCall st s op e = st := by
  apply applyCall_refused
  intro hv
  exact hne (verdict_applied op (st s) e hv).1

-- Exhaustion: a stream at the signed maximum never accepts a change.
theorem exhausted_refused (st : S → Head) (s : S) (op : Op) (e : Nat)
    (hmax : MAX ≤ (st s).rev) : applyCall st s op e = st := by
  apply applyCall_refused
  intro hv
  have h := (verdict_applied op (st s) e hv).2
  omega

theorem applyCall_mono (st : S → Head) (s : S) (op : Op) (e : Nat) (t : S) :
    (st t).rev ≤ (applyCall st s op e t).rev := by
  by_cases hv : verdictOf op (st s) e = Verdict.applied
  · by_cases ht : t = s
    · rw [ht]
      have h1 := applyCall_rev st s op e hv
      omega
    · have h2 := applyCall_applied_other st s op e hv t ht
      have h3 : (applyCall st s op e t).rev = (st t).rev := by rw [h2]
      omega
  · have h2 := applyCall_refused st s op e hv
    have h3 : (applyCall st s op e t).rev = (st t).rev := by rw [h2]
    omega

def Bounded (st : S → Head) : Prop := ∀ t, (st t).rev ≤ MAX

theorem applyCall_bounded (st : S → Head) (s : S) (op : Op) (e : Nat)
    (hb : Bounded st) : Bounded (applyCall st s op e) := by
  intro t
  by_cases hv : verdictOf op (st s) e = Verdict.applied
  · by_cases ht : t = s
    · rw [ht]
      have h1 := applyCall_rev st s op e hv
      have h2 := (verdict_applied op (st s) e hv).2
      omega
    · have h2 := applyCall_applied_other st s op e hv t ht
      have h3 : (applyCall st s op e t).rev = (st t).rev := by rw [h2]
      have h4 := hb t
      omega
  · have h2 := applyCall_refused st s op e hv
    have h3 : (applyCall st s op e t).rev = (st t).rev := by rw [h2]
    have h4 := hb t
    omega

/-! ## Traces -/

structure Call (S : Type) where
  s : S
  op : Op
  e : Nat

def run (st : S → Head) : List (Call S) → (S → Head)
  | [] => st
  | c :: cs => run (applyCall st c.s c.op c.e) cs

-- Induction: no trace lowers a revision of any stream.
theorem run_mono (cs : List (Call S)) :
    ∀ (st : S → Head) (t : S), (st t).rev ≤ (run st cs t).rev := by
  induction cs with
  | nil =>
    intro st t
    show (st t).rev ≤ (st t).rev
    exact Nat.le_refl _
  | cons c cs ih =>
    intro st t
    have h1 := applyCall_mono st c.s c.op c.e t
    have h2 := ih (applyCall st c.s c.op c.e) t
    show (st t).rev ≤ (run (applyCall st c.s c.op c.e) cs t).rev
    omega

-- Induction: every trace keeps every revision within the signed maximum.
theorem run_bounded (cs : List (Call S)) :
    ∀ (st : S → Head), Bounded st → Bounded (run st cs) := by
  induction cs with
  | nil =>
    intro st hb
    exact hb
  | cons c cs ih =>
    intro st hb
    exact ih (applyCall st c.s c.op c.e) (applyCall_bounded st c.s c.op c.e hb)

/-! ## The deletion fence -/

-- A committed delete leaves a deleted head with the next revision.
theorem committed_delete_is_a_fence (st : S → Head) (s : S) (e : Nat)
    (hv : verdictOf Op.del (st s) e = Verdict.applied) :
    (applyCall st s Op.del e s).present = true ∧
      (applyCall st s Op.del e s).live = false ∧
      (applyCall st s Op.del e s).rev = (st s).rev + 1 := by
  rw [applyCall_head st s Op.del e hv]
  simp [liveAfter]

-- No expectation below the head can append.
theorem below_head_never_appends (st : S → Head) (s : S) (op : Op) (e r : Nat)
    (hr : r ≤ (st s).rev) (he : e < r) : applyCall st s op e = st := by
  apply stale_refused
  omega

-- Recreation of a deleted stream needs the exact fence.
omit [DecidableEq S] in
theorem recreation_needs_the_exact_fence (st : S → Head) (s : S) (e : Nat)
    (_hdel : (st s).live = false)
    (hv : verdictOf Op.set (st s) e = Verdict.applied) : e = (st s).rev :=
  (verdict_applied Op.set (st s) e hv).1

-- One step keeps a fence at s and leaves s unchanged when it expects below it.
theorem step_below_fence (st : S → Head) (s : S) (r : Nat) (c : Call S)
    (hr : r ≤ (st s).rev) (hc : c.s = s → c.e < r) :
    applyCall st c.s c.op c.e s = st s ∧ r ≤ (applyCall st c.s c.op c.e s).rev := by
  by_cases hcs : c.s = s
  · have he := hc hcs
    have hne : c.e ≠ (st c.s).rev := by
      rw [hcs]
      omega
    have h := stale_refused st c.s c.op c.e hne
    rw [h]
    exact ⟨rfl, hr⟩
  · have hne : s ≠ c.s := fun h => hcs h.symm
    have h := applyCall_other st c.s c.op c.e s hne
    rw [h]
    exact ⟨rfl, hr⟩

-- Induction over any trace: while every call at s expects below the fence r,
-- stream s stays exactly as it was. Nothing below the fence appends there.
theorem run_below_fence (s : S) (r : Nat) (cs : List (Call S)) :
    ∀ st : S → Head, r ≤ (st s).rev → (∀ c ∈ cs, c.s = s → c.e < r) →
      run st cs s = st s := by
  induction cs with
  | nil =>
    intro st _ _
    rfl
  | cons c cs ih =>
    intro st hr hcs
    have hc : c.s = s → c.e < r := hcs c (by simp)
    have hrest : ∀ d ∈ cs, d.s = s → d.e < r := fun d hd => hcs d (by simp [hd])
    obtain ⟨h1, h2⟩ := step_below_fence st s r c hr hc
    have h3 := ih (applyCall st c.s c.op c.e) h2 hrest
    show run (applyCall st c.s c.op c.e) cs s = st s
    rw [h3]
    exact h1

-- After a committed delete at revision (old + 1), every trace whose calls at s
-- all expect below that fence leaves the tombstone exactly in place.
theorem committed_delete_fence_holds (st : S → Head) (s : S) (e : Nat)
    (hv : verdictOf Op.del (st s) e = Verdict.applied) (cs : List (Call S))
    (hcs : ∀ c ∈ cs, c.s = s → c.e < (st s).rev + 1) :
    run (applyCall st s Op.del e) cs s = applyCall st s Op.del e s := by
  have h1 := applyCall_rev st s Op.del e hv
  have hr : (st s).rev + 1 ≤ ((applyCall st s Op.del e) s).rev := by omega
  exact run_below_fence s ((st s).rev + 1) cs (applyCall st s Op.del e) hr hcs

-- Whatever the trace does, the fence revision is never lost either.
theorem committed_delete_fence_survives (st : S → Head) (s : S) (e : Nat)
    (hv : verdictOf Op.del (st s) e = Verdict.applied) (cs : List (Call S)) :
    (st s).rev + 1 ≤ (run (applyCall st s Op.del e) cs s).rev := by
  have h1 := applyCall_rev st s Op.del e hv
  have h2 := run_mono cs (applyCall st s Op.del e) s
  omega

/-! ## Decision vectors against the native decisions -/

-- Zero: absence accepts a set expecting zero and nothing else.
example : verdictOf Op.set absent 0 = Verdict.applied := by decide
example : revAfter Op.set absent 0 = 1 := by decide
example : verdictOf Op.set absent 1 = Verdict.conflict := by decide
-- A delete of a missing stream is a noop only at zero.
example : verdictOf Op.del absent 0 = Verdict.noop := by decide
example : revAfter Op.del absent 0 = 0 := by decide
example : verdictOf Op.del absent 1 = Verdict.conflict := by decide
-- Update and stale writer on a live head.
example : verdictOf Op.set ⟨true, true, 1⟩ 1 = Verdict.applied := by decide
example : verdictOf Op.set ⟨true, true, 1⟩ 0 = Verdict.conflict := by decide
-- Delete advances once, a second matching delete is a noop that keeps the fence.
example : verdictOf Op.del ⟨true, true, 1⟩ 1 = Verdict.applied := by decide
example : revAfter Op.del ⟨true, true, 1⟩ 1 = 2 := by decide
example : verdictOf Op.del ⟨true, false, 2⟩ 2 = Verdict.noop := by decide
example : revAfter Op.del ⟨true, false, 2⟩ 2 = 2 := by decide
example : verdictOf Op.del ⟨true, false, 2⟩ 1 = Verdict.conflict := by decide
-- Recreation: stale and zero fail, the exact fence appends at fence + 1.
example : verdictOf Op.set ⟨true, false, 2⟩ 0 = Verdict.conflict := by decide
example : verdictOf Op.set ⟨true, false, 2⟩ 1 = Verdict.conflict := by decide
example : verdictOf Op.set ⟨true, false, 2⟩ 2 = Verdict.applied := by decide
example : revAfter Op.set ⟨true, false, 2⟩ 2 = 3 := by decide
-- Maximum: the last revision is reachable, exhaustion is refused unchanged.
example : verdictOf Op.set ⟨true, true, 9223372036854775806⟩ 9223372036854775806 = Verdict.applied := by decide
example : revAfter Op.set ⟨true, true, 9223372036854775806⟩ 9223372036854775806 = MAX := by decide
example : verdictOf Op.set ⟨true, true, MAX⟩ MAX = Verdict.overflow := by decide
example : verdictOf Op.del ⟨true, true, MAX⟩ MAX = Verdict.overflow := by decide
example : revAfter Op.set ⟨true, true, MAX⟩ MAX = MAX := by decide
example : verdictOf Op.set ⟨true, false, MAX⟩ MAX = Verdict.overflow := by decide

end ServiceRecords
