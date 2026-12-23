-- Arithmetic and folding of the session activity reports
-- (docs/migration/noko-session-activity.md). The observation path, the store
-- and the transport are tested separately by the Odin and loopback gates.

namespace SessionActivity

def timeMax : Nat := 9223372036854775807

-- The maximum of the present times.
def fold : Option Nat → Option Nat → Option Nat
  | none, b => b
  | some a, none => some a
  | some a, some b => some (max a b)

def foldAll (s : Option Nat) : List (Option Nat) → Option Nat
  | [] => s
  | x :: xs => foldAll (fold s x) xs

theorem fold_comm (a b : Option Nat) : fold a b = fold b a := by
  cases a with
  | none =>
    cases b with
    | none => rfl
    | some y => rfl
  | some x =>
    cases b with
    | none => rfl
    | some y => exact congrArg some (Nat.max_comm x y)

theorem fold_assoc (a b c : Option Nat) : fold (fold a b) c = fold a (fold b c) := by
  cases a <;> cases b <;> cases c <;> first | rfl | exact congrArg some (Nat.max_assoc _ _ _)

theorem fold_right_comm (s x y : Option Nat) : fold (fold s x) y = fold (fold s y) x := by
  rw [fold_assoc, fold_comm x y, ← fold_assoc]

-- Arrival order never changes the result.
theorem foldAll_perm {xs ys : List (Option Nat)} (h : xs.Perm ys) :
    ∀ s, foldAll s xs = foldAll s ys := by
  induction h with
  | nil => intro s; rfl
  | cons x _ ih => intro s; exact ih (fold s x)
  | swap x y l =>
    intro s
    show foldAll (fold (fold s y) x) l = foldAll (fold (fold s x) y) l
    rw [fold_right_comm s y x]
  | trans _ _ first second => intro s; exact (first s).trans (second s)

theorem fold_keeps (a b : Option Nat) (x : Nat) (h : a = some x ∨ b = some x) :
    ∃ m, fold a b = some m ∧ x ≤ m := by
  cases a with
  | none =>
    cases b with
    | none =>
      cases h with
      | inl h => exact nomatch h
      | inr h => exact nomatch h
    | some v =>
      cases h with
      | inl h => exact nomatch h
      | inr h =>
        have e : v = x := Option.some.inj h
        exact ⟨v, rfl, by omega⟩
  | some u =>
    cases b with
    | none =>
      cases h with
      | inl h =>
        have e : u = x := Option.some.inj h
        exact ⟨u, rfl, by omega⟩
      | inr h => exact nomatch h
    | some v =>
      refine ⟨max u v, rfl, ?_⟩
      cases h with
      | inl h =>
        have e : u = x := Option.some.inj h
        omega
      | inr h =>
        have e : v = x := Option.some.inj h
        omega

theorem fold_choice (a b : Option Nat) : fold a b = a ∨ fold a b = b := by
  cases a with
  | none => exact Or.inr rfl
  | some u =>
    cases b with
    | none => exact Or.inl rfl
    | some v =>
      cases Nat.le_total u v with
      | inl h => exact Or.inr (congrArg some (Nat.max_eq_right h))
      | inr h => exact Or.inl (congrArg some (Nat.max_eq_left h))

-- The result bounds the seed and every present member.
theorem foldAll_keeps (xs : List (Option Nat)) :
    ∀ s x, s = some x ∨ some x ∈ xs → ∃ m, foldAll s xs = some m ∧ x ≤ m := by
  induction xs with
  | nil =>
    intro s x h
    cases h with
    | inl h => exact ⟨x, h, Nat.le_refl x⟩
    | inr h => cases h
  | cons y ys ih =>
    intro s x h
    have split_member : (s = some x ∨ y = some x) ∨ some x ∈ ys := by
      cases h with
      | inl h => exact Or.inl (Or.inl h)
      | inr h =>
        cases List.mem_cons.mp h with
        | inl h => exact Or.inl (Or.inr h.symm)
        | inr h => exact Or.inr h
    cases split_member with
    | inr h => exact ih (fold s y) x (Or.inr h)
    | inl h =>
      obtain ⟨m, hm, hle⟩ := fold_keeps s y x h
      obtain ⟨n, hn, hmn⟩ := ih (fold s y) m (Or.inl hm)
      exact ⟨n, hn, Nat.le_trans hle hmn⟩

-- The result is the seed or a member, so together with the bound it is the
-- maximum.
theorem foldAll_from (xs : List (Option Nat)) :
    ∀ s, foldAll s xs = s ∨ foldAll s xs ∈ xs := by
  induction xs with
  | nil => intro s; exact Or.inl rfl
  | cons y ys ih =>
    intro s
    show foldAll (fold s y) ys = s ∨ foldAll (fold s y) ys ∈ y :: ys
    cases ih (fold s y) with
    | inr h => exact Or.inr (List.mem_cons_of_mem y h)
    | inl h =>
      rw [h]
      cases fold_choice s y with
      | inl c => exact Or.inl c
      | inr c =>
        rw [c]
        exact Or.inr (List.mem_cons.mpr (Or.inl rfl))

-- Natural subtraction gives age zero to a future event.
def age : Option Nat → Option Nat → Option Nat
  | some l, some n => if l ≤ timeMax ∧ n ≤ timeMax then some (n - l) else none
  | _, _ => none

-- 1 active, 2 quiet, 3 stalled-suspect. 0 is unknown.
def classOfAge (a : Nat) : Nat :=
  if a ≤ 30000 then 1 else if a ≤ 180000 then 2 else 3

def classify : Option Nat → Nat
  | none => 0
  | some a => classOfAge a

theorem active_range (a : Nat) : classOfAge a = 1 ↔ a ≤ 30000 := by
  unfold classOfAge
  repeat' split
  all_goals (constructor <;> intro h <;> omega)

theorem quiet_range (a : Nat) : classOfAge a = 2 ↔ 30000 < a ∧ a ≤ 180000 := by
  unfold classOfAge
  repeat' split
  all_goals (constructor <;> intro h <;> omega)

theorem stalled_range (a : Nat) : classOfAge a = 3 ↔ 180000 < a := by
  unfold classOfAge
  repeat' split
  all_goals (constructor <;> intro h <;> omega)

theorem unknown_only_without_age (x : Option Nat) : classify x = 0 ↔ x = none := by
  cases x with
  | none => exact ⟨fun _ => rfl, fun _ => rfl⟩
  | some a =>
    constructor
    · intro h
      change classOfAge a = 0 at h
      unfold classOfAge at h
      repeat' split at h
      all_goals omega
    · intro h
      exact nomatch h

theorem missing_event_unknown (now : Option Nat) : age none now = none := by
  cases now <;> rfl

theorem missing_clock_unknown (last : Option Nat) : age last none = none := by
  cases last <;> rfl

theorem future_age_zero (l n : Nat) (order : n ≤ l) (hl : l ≤ timeMax) (hn : n ≤ timeMax) :
    age (some l) (some n) = some 0 := by
  show (if l ≤ timeMax ∧ n ≤ timeMax then some (n - l) else none) = some 0
  split
  · exact congrArg some (by omega)
  · rename_i h
    exact absurd ⟨hl, hn⟩ h

theorem age_bounded (l n d : Nat) (h : age (some l) (some n) = some d) : d ≤ timeMax := by
  change (if l ≤ timeMax ∧ n ≤ timeMax then some (n - l) else none) = some d at h
  split at h
  · rename_i hc
    have e : n - l = d := Option.some.inj h
    have bound : n ≤ timeMax := hc.2
    omega
  · exact nomatch h

theorem above_bound_unknown (l n : Nat) (h : timeMax < l ∨ timeMax < n) :
    age (some l) (some n) = none := by
  show (if l ≤ timeMax ∧ n ≤ timeMax then some (n - l) else none) = none
  split
  · rename_i hc
    have hl : l ≤ timeMax := hc.1
    have hn : n ≤ timeMax := hc.2
    omega
  · rfl

example : classify (age (some 0) (some 0)) = 1 := by decide
example : classify (age (some 0) (some 30000)) = 1 := by decide
example : classify (age (some 0) (some 30001)) = 2 := by decide
example : classify (age (some 0) (some 180000)) = 2 := by decide
example : classify (age (some 0) (some 180001)) = 3 := by decide
example : classify (age (some 0) (some 9223372036854775807)) = 3 := by decide
example : classify (age (some 0) (some 9223372036854775808)) = 0 := by decide
example : classify (age none (some 1)) = 0 := by decide

-- Wire forms of the committed entries. A single entry is the evidence alone and
-- a paired entry wraps that evidence with a header, a Usage step and a second
-- commitment (odin/runstore/monitor.odin and monitor_pair.odin).
inductive Shape where
  | single
  | pair

def commitBytes : Nat := 32
def evidenceBody : Nat := 300
def timeSuffix : Nat := 12
def pairHeader : Nat := 12
def pairUsage : Nat := 196

def evidenceLen (timed : Bool) : Nat :=
  evidenceBody + (if timed then timeSuffix else 0) + commitBytes

def wireLen : Shape → Bool → Nat
  | .single, timed => evidenceLen timed
  | .pair, timed => pairHeader + evidenceLen timed + pairUsage + commitBytes

def wireVersion : Shape → Bool → Bool → Nat
  | .single, false, timed => if timed then 2 else 1
  | .single, true, timed => if timed then 4 else 3
  | .pair, _, timed => if timed then 2 else 1

theorem wire_lengths :
    wireLen .single false = 332 ∧ wireLen .single true = 344 ∧
    wireLen .pair false = 572 ∧ wireLen .pair true = 584 :=
  ⟨rfl, rfl, rfl, rfl⟩

theorem wireLen_injective (k k' : Shape) (t t' : Bool) (h : wireLen k t = wireLen k' t') :
    k = k' ∧ t = t' := by
  cases k <;> cases k' <;> cases t <;> cases t' <;> first | exact ⟨rfl, rfl⟩ | exact absurd h (by decide)

theorem wireVersion_timed (k : Shape) (logged t t' : Bool)
    (h : wireVersion k logged t = wireVersion k logged t') : t = t' := by
  cases k <;> cases logged <;> cases t <;> cases t' <;> first | rfl | exact absurd h (by decide)

def bounded : Option Nat → Bool
  | none => true
  | some t => decide (t ≤ timeMax)

structure Entry where
  shape : Shape
  logged : Bool
  time : Option Nat

structure Frame where
  shape : Shape
  logged : Bool
  version : Nat
  length : Nat
  time : Option Nat

def publish (e : Entry) : Option Frame :=
  if bounded e.time then
    some ⟨e.shape, e.logged, wireVersion e.shape e.logged e.time.isSome, wireLen e.shape e.time.isSome, e.time⟩
  else none

def recover (f : Frame) : Option (Option Nat) :=
  if f.version = wireVersion f.shape f.logged f.time.isSome ∧
      f.length = wireLen f.shape f.time.isSome ∧ bounded f.time = true then
    some f.time
  else none

theorem mismatched_version_refused (f : Frame)
    (h : f.version ≠ wireVersion f.shape f.logged f.time.isSome) : recover f = none := by
  simp [recover, h]

theorem mismatched_length_refused (f : Frame)
    (h : f.length ≠ wireLen f.shape f.time.isSome) : recover f = none := by
  simp [recover, h]

theorem above_bound_refused (k : Shape) (logged : Bool) (t : Nat) (h : timeMax < t) :
    publish ⟨k, logged, some t⟩ = none := by
  have n : ¬ t ≤ timeMax := by omega
  simp [publish, bounded, n]

theorem publish_recovers (e : Entry) (f : Frame) (h : publish e = some f) : recover f = some e.time := by
  unfold publish at h
  split at h
  · rename_i hb
    cases h
    simp [recover, hb]
  · exact nomatch h

def publishAll : List Entry → Option (List Frame)
  | [] => some []
  | e :: es =>
    match publish e, publishAll es with
    | some f, some fs => some (f :: fs)
    | _, _ => none

def liveMax (s : Option Nat) (es : List Entry) : Option Nat :=
  foldAll s (es.map (fun e => e.time))

def reopenMax (s : Option Nat) (fs : List Frame) : Option Nat :=
  foldAll s (fs.map (fun f => (recover f).getD none))

theorem reopen_matches_live (es : List Entry) :
    ∀ fs s, publishAll es = some fs → reopenMax s fs = liveMax s es := by
  induction es with
  | nil =>
    intro fs s h
    cases h
    rfl
  | cons e es ih =>
    intro fs s h
    cases hf : publish e with
    | none => simp [publishAll, hf] at h
    | some f =>
      cases hr : publishAll es with
      | none => simp [publishAll, hf, hr] at h
      | some rest =>
        simp [publishAll, hf, hr] at h
        subst h
        have r := publish_recovers e f hf
        show foldAll (fold s ((recover f).getD none)) (rest.map (fun f => (recover f).getD none))
          = foldAll (fold s e.time) (es.map (fun e => e.time))
        rw [r]
        exact ih rest (fold s e.time) hr

theorem publishAll_take (es : List Entry) :
    ∀ fs n, publishAll es = some fs → publishAll (es.take n) = some (fs.take n) := by
  induction es with
  | nil =>
    intro fs n h
    cases h
    cases n <;> rfl
  | cons e es ih =>
    intro fs n h
    cases n with
    | zero => rfl
    | succ n =>
      cases hf : publish e with
      | none => simp [publishAll, hf] at h
      | some f =>
        cases hr : publishAll es with
        | none => simp [publishAll, hf, hr] at h
        | some rest =>
          simp [publishAll, hf, hr] at h
          subst h
          show publishAll (e :: es.take n) = some (f :: rest.take n)
          simp [publishAll, hf, ih rest n hr]

-- Every confirmed prefix of single and paired entries reopens to the live maximum.
theorem confirmed_prefix_reopen_matches_live (es : List Entry) (fs : List Frame) (n : Nat) (s : Option Nat)
    (h : publishAll es = some fs) : reopenMax s (fs.take n) = liveMax s (es.take n) :=
  reopen_matches_live (es.take n) (fs.take n) s (publishAll_take es fs n h)

example : liveMax none [⟨.single, false, some 400⟩, ⟨.pair, false, some 500⟩, ⟨.single, false, none⟩] = some 500 := by
  decide
-- A pair that drops its time would reopen to a different maximum.
example : liveMax none [⟨.pair, false, some 500⟩] ≠ liveMax none [⟨.pair, false, none⟩] := by decide

end SessionActivity
