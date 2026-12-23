/- Abstract branch cleanup of local definition histories. It covers the pure
decision only, not storage, fences or authorization. -/
namespace DefinitionRetention

structure State where
  branch : List Nat
  index : Nat
  revision : Nat

/-- Base, recent entry, cursor or explicit pin. -/
def protectedAt (s : State) (pins : List Nat) (keep position value : Nat) : Bool :=
  position == 0 || Nat.ble (s.branch.length - keep) position || position == s.index ||
    pins.contains value

/-- Stable filter by position and value. -/
def filterAt (p : Nat → Nat → Bool) : Nat → List Nat → List Nat
  | _, [] => []
  | i, x :: xs => if p i x then x :: filterAt p (i + 1) xs else filterAt p (i + 1) xs

/-- Order preserving subsequence. -/
inductive Subseq : List Nat → List Nat → Prop
  | nil : Subseq [] []
  | keep (x : Nat) {a b : List Nat} : Subseq a b → Subseq (x :: a) (x :: b)
  | drop (x : Nat) {a b : List Nat} : Subseq a b → Subseq a (x :: b)

def cleanup (s : State) (pins : List Nat) (keep version revision : Nat) : Option State :=
  if revision = s.revision ∧ s.branch[s.index]? = some version then
    let p := protectedAt s pins keep
    let next := filterAt p 0 s.branch
    some ⟨next, (filterAt p 0 (s.branch.take s.index)).length,
      if next.length < s.branch.length then s.revision + 1 else s.revision⟩
  else none

def step (s : State) (pins : List Nat) (keep version revision : Nat) : State :=
  (cleanup s pins keep version revision).getD s

theorem filterAt_subseq (p : Nat → Nat → Bool) (xs : List Nat) :
    ∀ start, Subseq (filterAt p start xs) xs := by
  induction xs with
  | nil => intro _; exact Subseq.nil
  | cons x xs ih =>
    intro start
    cases h : p start x
    · simp [filterAt, h]; exact Subseq.drop x (ih (start + 1))
    · simp [filterAt, h]; exact Subseq.keep x (ih (start + 1))

/-- A protected entry sits at the rank of the survivors before it. -/
theorem cursor_rank (p : Nat → Nat → Bool) (xs : List Nat) :
    ∀ (start k v : Nat), xs[k]? = some v → p (start + k) v = true →
      (filterAt p start xs)[(filterAt p start (xs.take k)).length]? = some v := by
  induction xs with
  | nil => intro start k v h _; simp at h
  | cons x xs ih =>
    intro start k v h hp
    cases k with
    | zero =>
      have hx : x = v := by simpa using h
      subst hx
      have hk : p start x = true := by simpa using hp
      simp [filterAt, hk]
    | succ k =>
      have h' : xs[k]? = some v := by simpa using h
      have hp' : p (start + 1 + k) v = true := by
        have e : start + 1 + k = start + (k + 1) := by omega
        rw [e]; exact hp
      have r := ih (start + 1) k v h' hp'
      cases hx : p start x <;> simp [filterAt, hx, r]

theorem protected_kept (p : Nat → Nat → Bool) (xs : List Nat) (start k v : Nat)
    (h : xs[k]? = some v) (hp : p (start + k) v = true) : v ∈ filterAt p start xs :=
  List.mem_of_getElem? (cursor_rank p xs start k v h hp)

/-- Removed entries are exactly the complement of the survivors. -/
theorem partition_length (p : Nat → Nat → Bool) (xs : List Nat) :
    ∀ start, (filterAt p start xs).length + (filterAt (fun i x => !p i x) start xs).length
      = xs.length := by
  induction xs with
  | nil => intro _; rfl
  | cons x xs ih =>
    intro start
    have rest := ih (start + 1)
    cases h : p start x <;> simp [filterAt, h] <;> omega

theorem cleanup_preserves_order (s t : State) (pins : List Nat) (keep v r : Nat)
    (h : cleanup s pins keep v r = some t) : Subseq t.branch s.branch := by
  simp only [cleanup] at h
  split at h
  · cases h
    exact filterAt_subseq _ _ 0
  · cases h

theorem cleanup_keeps_version (s t : State) (pins : List Nat) (keep v r : Nat)
    (h : cleanup s pins keep v r = some t) : t.branch[t.index]? = s.branch[s.index]? := by
  simp only [cleanup] at h
  split at h
  · rename_i fence
    cases h
    have hit : protectedAt s pins keep (0 + s.index) v = true := by simp [protectedAt]
    have kept := cursor_rank (protectedAt s pins keep) s.branch 0 s.index v fence.2 hit
    rw [fence.2]; exact kept
  · cases h

theorem refused_preserves (s : State) (pins : List Nat) (keep v r : Nat)
    (h : cleanup s pins keep v r = none) : step s pins keep v r = s := by
  simp [step, h]

theorem stale_rejected (s : State) (pins : List Nat) (keep v r : Nat) (h : r ≠ s.revision) :
    cleanup s pins keep v r = none := by
  simp [cleanup, h]

-- Boundary vectors.
#guard (cleanup ⟨[1, 2, 3, 4, 5], 4, 5⟩ [2] 2 5 5).map (fun t => (t.branch, t.index, t.revision))
  = some ([1, 2, 4, 5], 3, 6)
#guard (cleanup ⟨[1, 2, 3], 1, 4⟩ [] 0 2 4).map (fun t => (t.branch, t.index, t.revision))
  = some ([1, 2], 1, 5)
#guard (cleanup ⟨[1, 2], 1, 2⟩ [] 0 2 2).map (fun t => (t.branch, t.index, t.revision))
  = some ([1, 2], 1, 2)
#guard (cleanup ⟨[1, 2], 1, 2⟩ [] 0 2 1).isNone
#guard (cleanup ⟨[1, 2], 0, 3⟩ [] 0 2 3).isNone

end DefinitionRetention
