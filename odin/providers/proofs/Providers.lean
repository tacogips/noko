-- Formal contract for `odin/providers`
-- (see docs/migration/noko-providers-graphql.md).
--
-- Proved here (core Lean only, no axioms):
--   * `stableUnique (D ++ C)` has exactly the members of `D ++ C`, has no
--     repeats and is ordered by first index in the concatenation;
--   * by induction over any command trace, a rejected command preserves the
--     whole state, reads preserve it, an accepted write had authority, the
--     current revision and a satisfied operation guard, advances the head by
--     exactly one below the bound, and never touches another namespace.
-- Storage, transport and allocation are native test obligations.

namespace Providers

variable {α : Type} [DecidableEq α]

def go (seen : List α) : List α → List α
  | [] => []
  | x :: xs => if x ∈ seen then go seen xs else x :: go (x :: seen) xs

def stableUnique (l : List α) : List α := go [] l

def firstIdx (a : α) : List α → Nat
  | [] => 0
  | x :: xs => if x = a then 0 else firstIdx a xs + 1

theorem go_seen (seen : List α) (x : α) (xs : List α) (h : x ∈ seen) :
    go seen (x :: xs) = go seen xs := by
  simp [go, h]

theorem go_new (seen : List α) (x : α) (xs : List α) (h : x ∉ seen) :
    go seen (x :: xs) = x :: go (x :: seen) xs := by
  simp [go, h]

theorem mem_go (a : α) : ∀ (l seen : List α), a ∈ go seen l ↔ a ∈ l ∧ a ∉ seen
  | [], seen => by simp [go]
  | x :: xs, seen => by
    by_cases h : x ∈ seen
    · rw [go_seen seen x xs h, mem_go a xs seen, List.mem_cons]
      constructor
      · intro ⟨hm, hn⟩
        exact ⟨Or.inr hm, hn⟩
      · intro ⟨hm, hn⟩
        cases hm with
        | inl heq => exact absurd (show a ∈ seen from heq ▸ h) hn
        | inr hm => exact ⟨hm, hn⟩
    · rw [go_new seen x xs h, List.mem_cons, mem_go a xs (x :: seen), List.mem_cons, List.mem_cons, not_or]
      constructor
      · intro hh
        cases hh with
        | inl heq => exact ⟨Or.inl heq, heq ▸ h⟩
        | inr hr => exact ⟨Or.inr hr.1, hr.2.2⟩
      · intro ⟨hm, hn⟩
        by_cases heq : a = x
        · exact Or.inl heq
        · cases hm with
          | inl h1 => exact absurd h1 heq
          | inr h1 => exact Or.inr ⟨h1, heq, hn⟩

theorem nodup_go : ∀ (l seen : List α), (go seen l).Nodup
  | [], _ => by simp [go]
  | x :: xs, seen => by
    by_cases h : x ∈ seen
    · rw [go_seen seen x xs h]
      exact nodup_go xs seen
    · rw [go_new seen x xs h, List.nodup_cons]
      refine ⟨?_, nodup_go xs (x :: seen)⟩
      intro hm
      exact ((mem_go x xs (x :: seen)).1 hm).2 (List.mem_cons.2 (Or.inl rfl))

theorem order_go : ∀ (l seen : List α),
    (go seen l).Pairwise (fun a b => firstIdx a l < firstIdx b l)
  | [], _ => by simp [go]
  | x :: xs, seen => by
    by_cases h : x ∈ seen
    · rw [go_seen seen x xs h]
      refine List.Pairwise.imp_of_mem ?_ (order_go xs seen)
      intro a b ha hb hlt
      have na : x ≠ a := fun q => ((mem_go a xs seen).1 ha).2 (q ▸ h)
      have nb : x ≠ b := fun q => ((mem_go b xs seen).1 hb).2 (q ▸ h)
      simp only [firstIdx, na, nb, ↓reduceIte]
      omega
    · rw [go_new seen x xs h, List.pairwise_cons]
      constructor
      · intro b hb
        have nb : x ≠ b := fun q =>
          ((mem_go b xs (x :: seen)).1 hb).2 (List.mem_cons.2 (Or.inl q.symm))
        simp only [firstIdx, nb, ↓reduceIte]
        omega
      · refine List.Pairwise.imp_of_mem ?_ (order_go xs (x :: seen))
        intro a b ha hb hlt
        have na : x ≠ a := fun q =>
          ((mem_go a xs (x :: seen)).1 ha).2 (List.mem_cons.2 (Or.inl q.symm))
        have nb : x ≠ b := fun q =>
          ((mem_go b xs (x :: seen)).1 hb).2 (List.mem_cons.2 (Or.inl q.symm))
        simp only [firstIdx, na, nb, ↓reduceIte]
        omega

theorem stableUnique_mem (d c : List α) (a : α) :
    a ∈ stableUnique (d ++ c) ↔ a ∈ d ∨ a ∈ c := by
  simp [stableUnique, mem_go]

theorem stableUnique_nodup (d c : List α) : (stableUnique (d ++ c)).Nodup :=
  nodup_go (d ++ c) []

theorem stableUnique_order (d c : List α) :
    (stableUnique (d ++ c)).Pairwise (fun a b => firstIdx a (d ++ c) < firstIdx b (d ++ c)) :=
  order_go (d ++ c) []

-- Transitions. Ids below `builtins` are reserved built-ins.
def builtins : Nat := 13

structure Head where
  rev : Nat
  ids : List Nat

inductive Op where
  | read
  | add (id : Nat)
  | update (id : Nat)
  | refresh
  | remove (id : Nat)

structure Cmd where
  ns : Nat
  op : Op
  auth : Bool
  expected : Nat

def guardOk (s : Head) : Op → Bool
  | .read => true
  | .add id => decide (builtins ≤ id) && !(s.ids.contains id)
  | .update id => decide (builtins ≤ id) && s.ids.contains id
  | .refresh => true
  | .remove id => decide (builtins ≤ id) && s.ids.contains id

def isWrite : Op → Bool
  | .read => false
  | _ => true

def effect (s : Head) : Op → List Nat
  | .add id => id :: s.ids
  | .remove id => s.ids.filter (fun x => x != id)
  | _ => s.ids

def admitted (M : Nat) (s : Head) (c : Cmd) : Bool :=
  isWrite c.op && c.auth && decide (c.expected = s.rev) && decide (s.rev < M) && guardOk s c.op

def stepHead (M : Nat) (s : Head) (c : Cmd) : Head :=
  if admitted M s c = true then { rev := s.rev + 1, ids := effect s c.op } else s

abbrev World := Nat → Head

def step (M : Nat) (w : World) (c : Cmd) : World :=
  fun n => if n = c.ns then stepHead M (w n) c else w n

def run (M : Nat) : World → List Cmd → World
  | w, [] => w
  | w, c :: cs => run M (step M w c) cs

theorem rejected_preserves (M : Nat) (s : Head) (c : Cmd) (h : admitted M s c = false) :
    stepHead M s c = s := by
  simp [stepHead, h]

theorem read_preserves (M : Nat) (s : Head) (c : Cmd) (h : c.op = .read) :
    stepHead M s c = s := by
  apply rejected_preserves
  simp [admitted, isWrite, h]

theorem accepted_guards (M : Nat) (s : Head) (c : Cmd) (h : admitted M s c = true) :
    c.auth = true ∧ c.expected = s.rev ∧ s.rev < M ∧ guardOk s c.op = true ∧
      (stepHead M s c).rev = s.rev + 1 := by
  have h' := h
  simp only [admitted, Bool.and_eq_true, decide_eq_true_eq] at h'
  exact ⟨h'.1.1.1.2, h'.1.1.2, h'.1.2, h'.2, by simp [stepHead, h]⟩

theorem builtin_not_removed (s : Head) (id : Nat) (h : id < builtins) :
    guardOk s (.remove id) = false := by
  have n : ¬ builtins ≤ id := by omega
  simp [guardOk, n]

theorem head_bounded (M : Nat) (s : Head) (c : Cmd) (h : s.rev ≤ M) :
    (stepHead M s c).rev ≤ M ∧ s.rev ≤ (stepHead M s c).rev := by
  by_cases a : admitted M s c = true
  · have g := accepted_guards M s c a
    have below := g.2.2.1
    have next := g.2.2.2.2
    constructor <;> omega
  · have e : stepHead M s c = s := rejected_preserves M s c (by simpa using a)
    rw [e]
    exact ⟨h, Nat.le_refl _⟩

theorem other_namespace (M : Nat) (w : World) (c : Cmd) (n : Nat) (h : n ≠ c.ns) :
    step M w c n = w n := by
  simp [step, h]

theorem run_bounded (M : Nat) (n : Nat) : ∀ (cs : List Cmd) (w : World),
    (w n).rev ≤ M → (run M w cs n).rev ≤ M ∧ (w n).rev ≤ (run M w cs n).rev
  | [], w, h => by
    simp only [run]
    exact ⟨h, Nat.le_refl _⟩
  | c :: cs, w, h => by
    have one : (step M w c n).rev ≤ M ∧ (w n).rev ≤ (step M w c n).rev := by
      by_cases e : n = c.ns
      · have f : step M w c n = stepHead M (w n) c := by simp [step, e]
        rw [f]
        exact head_bounded M (w n) c h
      · rw [other_namespace M w c n e]
        exact ⟨h, Nat.le_refl _⟩
    have rest := run_bounded M n cs (step M w c) one.1
    simp only [run]
    have first := one.2
    have later := rest.2
    exact ⟨rest.1, Nat.le_trans first later⟩

theorem run_unrelated (M : Nat) (n : Nat) : ∀ (cs : List Cmd) (w : World),
    (∀ c ∈ cs, c.ns ≠ n) → run M w cs n = w n
  | [], _, _ => rfl
  | c :: cs, w, h => by
    have hc : n ≠ c.ns := fun q => h c (List.mem_cons.2 (Or.inl rfl)) q.symm
    have rest := run_unrelated M n cs (step M w c) (fun d hd => h d (List.mem_cons.2 (Or.inr hd)))
    simp only [run]
    rw [rest, other_namespace M w c n hc]

end Providers
