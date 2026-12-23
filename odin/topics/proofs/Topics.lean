-- Proofs for the pure decisions of `odin/topics` (see design.md):
--   1. A revision bump is exactly +1 below the cap and refuses at the cap.
--   2. An edit gate refuses a stale key without changing anything and a
--      matching key advances the revision exactly once.
--   3. Admission authority: granted exactly when the key matches the current
--      revision and the topic is Active; stale and inactive keys are denied.
--   4. Any later revision revokes an earlier receipt, permanently.
--   5. Reorder is a stable permutation: the moved topic is inserted at an
--      index and every other topic keeps its relative order.
--   6. Snooze duration is 1..86400 and resume is allowed exactly when
--      now >= deadline (deadline-1 refused, equal and later allowed).
-- Out of scope: Odin compilation, file I/O and faults, which are exercised
-- against real files. No holes, no new axioms.

namespace Topics

/-! ## 1. Revision increments -/

def bump (cap rev : Nat) : Option Nat :=
  if rev < cap then some (rev + 1) else none

theorem bump_exact (cap rev : Nat) (h : rev < cap) : bump cap rev = some (rev + 1) := by
  simp [bump, h]

theorem bump_refused_at_cap (cap rev : Nat) (h : cap ≤ rev) : bump cap rev = none := by
  have h' : ¬ rev < cap := by omega
  simp [bump, h']

theorem bump_bounded (cap rev rev' : Nat) (h : bump cap rev = some rev') :
    rev' = rev + 1 ∧ rev' ≤ cap := by
  unfold bump at h
  split at h
  · rename_i hc
    injection h with h
    subst h
    exact ⟨rfl, by omega⟩
  · cases h

/-! ## 2. Edit gate: stale keys preserve the topic -/

structure T where
  life : Nat
  rev : Nat

def gate (t : T) (key cap : Nat) : Option T :=
  if t.rev = key ∧ t.rev < cap then some { t with rev := t.rev + 1 } else none

theorem gate_stale (t : T) (key cap : Nat) (h : t.rev ≠ key) : gate t key cap = none := by
  simp [gate, h]

theorem gate_inc (t t' : T) (key cap : Nat) (h : gate t key cap = some t') :
    t'.rev = t.rev + 1 ∧ t.rev = key := by
  unfold gate at h
  split at h
  · rename_i hc
    injection h with h
    subst h
    exact ⟨rfl, hc.1⟩
  · cases h

theorem gate_keeps_life (t t' : T) (key cap : Nat) (h : gate t key cap = some t') :
    t'.life = t.life := by
  unfold gate at h
  split at h
  · injection h with h
    subst h
    rfl
  · cases h

/-! ## 3. Exact admission authority -/

def admits (t : T) (key : Nat) : Bool :=
  decide (t.rev = key) && decide (t.life = 0)

theorem admits_iff (t : T) (k : Nat) : admits t k = true ↔ t.rev = k ∧ t.life = 0 := by
  simp [admits]

theorem admit_stale_denied (t : T) (k : Nat) (h : t.rev ≠ k) : admits t k = false := by
  simp [admits, h]

theorem admit_inactive_denied (t : T) (k : Nat) (h : t.life ≠ 0) : admits t k = false := by
  simp [admits, h]

/-! ## 4. Receipts are revoked by any later revision -/

def current (receiptRev topicRev : Nat) : Bool := decide (receiptRev = topicRev)

theorem revoked_after_edit (r rev : Nat) (h : r ≤ rev) : current r (rev + 1) = false := by
  have h' : r ≠ rev + 1 := by omega
  simp [current, h']

theorem revoked_stays (r rev later : Nat) (h : r ≤ rev) (hl : rev < later) :
    current r later = false := by
  have h' : r ≠ later := by omega
  simp [current, h']

/-! ## 5. Reorder is a stable permutation -/

def ins : List Nat → Nat → Nat → List Nat
  | l, 0, x => x :: l
  | [], _ + 1, x => [x]
  | y :: ys, n + 1, x => y :: ins ys n x

def moveTo (l : List Nat) (x k : Nat) : List Nat := ins (l.erase x) k x

theorem ins_perm (l : List Nat) (k x : Nat) : (ins l k x).Perm (x :: l) := by
  induction l generalizing k with
  | nil => cases k <;> exact List.Perm.refl _
  | cons y ys ih =>
    cases k with
    | zero => exact List.Perm.refl _
    | succ n => exact ((ih n).cons y).trans (List.Perm.swap x y ys)

theorem move_perm (l : List Nat) (x k : Nat) (h : x ∈ l) : (moveTo l x k).Perm l :=
  (ins_perm (l.erase x) k x).trans (List.perm_cons_erase h).symm

theorem ins_others_stable (l : List Nat) (k x : Nat) :
    (ins l k x).filter (fun y => y != x) = l.filter (fun y => y != x) := by
  induction l generalizing k with
  | nil => cases k <;> simp [ins]
  | cons y ys ih =>
    cases k with
    | zero => simp [ins]
    | succ n => simp [ins, List.filter_cons, ih]

/-! ## 6. Snooze bound and the resume boundary -/

def durationOk (now stop : Nat) : Bool :=
  decide (now < stop) && decide (stop - now ≤ 86400)

theorem duration_iff (now stop : Nat) :
    durationOk now stop = true ↔ now < stop ∧ stop - now ≤ 86400 := by
  simp [durationOk]

def resumeOk (now deadline : Nat) : Bool := decide (deadline ≤ now)

theorem resume_equal (d : Nat) : resumeOk d d = true := by
  simp [resumeOk]

theorem resume_before (d : Nat) (h : 0 < d) : resumeOk (d - 1) d = false := by
  have h' : ¬ d ≤ d - 1 := by omega
  simp [resumeOk, h']

theorem resume_after (d : Nat) : resumeOk (d + 1) d = true := by
  have h' : d ≤ d + 1 := by omega
  simp [resumeOk, h']

/-! ## 7. Settings replacement fences every earlier revision -/

structure Settings where
  tags : List String
  nodes : Option (List String)
  workflows : List String
deriving DecidableEq

structure Scoped where
  bot : Nat
  topic : Nat
  rev : Nat
  settings : Settings

def replace (s : Scoped) (key cap : Nat) (next : Settings) : Option Scoped :=
  if s.rev = key ∧ s.rev < cap ∧ s.settings ≠ next then
    some { s with rev := s.rev + 1, settings := next }
  else none

theorem replace_exact (s s' : Scoped) (key cap : Nat) (next : Settings)
    (h : replace s key cap next = some s') :
    s'.settings = next ∧ s'.bot = s.bot ∧ s'.topic = s.topic ∧ s'.rev = s.rev + 1 := by
  unfold replace at h
  split at h
  · injection h with h
    subst h
    exact ⟨rfl, rfl, rfl, rfl⟩
  · cases h

theorem replace_stale (s : Scoped) (key cap : Nat) (next : Settings) (h : s.rev ≠ key) :
    replace s key cap next = none := by
  simp [replace, h]

def attempt (cap : Nat) (s : Scoped) (edit : Nat × Settings) : Scoped :=
  match replace s edit.1 cap edit.2 with
  | some s' => s'
  | none => s

theorem refusal_preserves (cap : Nat) (s : Scoped) (edit : Nat × Settings)
    (h : replace s edit.1 cap edit.2 = none) : attempt cap s edit = s := by
  simp [attempt, h]

theorem attempt_monotone (cap : Nat) (s : Scoped) (edit : Nat × Settings) :
    s.rev ≤ (attempt cap s edit).rev := by
  unfold attempt
  split
  · rename_i s' h
    have hx := (replace_exact s s' edit.1 cap edit.2 h).2.2.2
    omega
  · exact Nat.le_refl _

theorem attempts_monotone (cap : Nat) (edits : List (Nat × Settings)) :
    ∀ s : Scoped, s.rev ≤ (edits.foldl (attempt cap) s).rev := by
  induction edits with
  | nil => intro s; exact Nat.le_refl _
  | cons e rest ih =>
    intro s
    exact Nat.le_trans (attempt_monotone cap s e) (ih (attempt cap s e))

theorem old_revision_never_returns (s s' : Scoped) (key cap : Nat) (next : Settings)
    (h : replace s key cap next = some s') (edits : List (Nat × Settings)) :
    (edits.foldl (attempt cap) s').rev ≠ s.rev := by
  have h1 := (replace_exact s s' key cap next h).2.2.2
  have h2 := attempts_monotone cap edits s'
  omega

def defaults : Settings := { tags := [], nodes := none, workflows := [] }
def localOnly : Settings := { tags := [], nodes := some [], workflows := [] }

example : (replace { bot := 1, topic := 1, rev := 1, settings := defaults } 1 9 localOnly).isSome = true := by
  decide

example : (replace { bot := 1, topic := 1, rev := 1, settings := defaults } 1 9 defaults).isSome = false := by
  decide

example : (replace { bot := 1, topic := 1, rev := 2, settings := localOnly } 1 9 defaults).isSome = false := by
  decide

#print axioms replace_exact
#print axioms old_revision_never_returns

end Topics
