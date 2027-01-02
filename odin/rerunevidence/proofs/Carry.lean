-- Ordered carry obligations for odin/rerunevidence.
--
-- Scope: a list model of committed attempts of one logical instance, oldest
-- first. Theorems:
--   * appending a later failed attempt makes a carry decision impossible
--     regardless of earlier history,
--   * a carry decision returns exactly the latest attempt and it succeeded,
--   * the projection of slots preserves slot order and origin,
--   * imports add zero to the executed count.
-- This assumes verified records. It does not prove filesystem IO or that the
-- Odin code equals this model. The link to production is the native suite in
-- odin/rerunevidence. No `sorry`, no admits, no added axioms.

namespace RerunEvidence

inductive Outcome where
  | open | success | failure | revoked | uncertain
  deriving DecidableEq, Repr

/-- Attempt of one instance: attempt number and outcome. -/
abbrev Att := Nat × Outcome

/-- Latest attempt in an oldest-first history. -/
def latest : List Att → Option Att
  | [] => none
  | [a] => some a
  | _ :: t => latest t

/-- Carry succeeds only when the latest attempt is a success. -/
def carry (h : List Att) : Option Att :=
  match latest h with
  | some (n, .success) => some (n, .success)
  | _ => none

theorem latest_append_singleton (h : List Att) (a : Att) :
    latest (h ++ [a]) = some a := by
  induction h with
  | nil => rfl
  | cons x t ih =>
    cases t with
    | nil => rfl
    | cons y u => simpa [latest] using ih

/-- A later failed attempt makes carry impossible whatever came before. -/
theorem failure_shadows_success (h : List Att) (n : Nat) :
    carry (h ++ [(n, .failure)]) = none := by
  simp [carry, latest_append_singleton]

theorem open_shadows_success (h : List Att) (n : Nat) :
    carry (h ++ [(n, .open)]) = none := by
  simp [carry, latest_append_singleton]

theorem revoked_shadows_success (h : List Att) (n : Nat) :
    carry (h ++ [(n, .revoked)]) = none := by
  simp [carry, latest_append_singleton]

theorem uncertain_shadows_success (h : List Att) (n : Nat) :
    carry (h ++ [(n, .uncertain)]) = none := by
  simp [carry, latest_append_singleton]

/-- A carry result is the latest attempt and it succeeded. -/
theorem carry_is_latest_success (h : List Att) (a : Att) (e : carry h = some a) :
    latest h = some a ∧ a.2 = .success := by
  unfold carry at e
  cases hl : latest h with
  | none => simp [hl] at e
  | some p =>
    obtain ⟨n, o⟩ := p
    cases o <;> simp [hl] at e
    subst e
    exact ⟨rfl, rfl⟩

/-- A later success after any history restores the carry. -/
theorem success_after_failure (h : List Att) (n : Nat) :
    carry (h ++ [(n, .success)]) = some (n, .success) := by
  simp [carry, latest_append_singleton]

/-- Projection of required slots through a lookup preserves order and origin. -/
def project (look : Nat → Option Att) : List Nat → Option (List (Nat × Att))
  | [] => some []
  | s :: t =>
    match look s, project look t with
    | some a, some r => some ((s, a) :: r)
    | _, _ => none

theorem project_map_fst (look : Nat → Option Att) (slots : List Nat) (r : List (Nat × Att))
    (e : project look slots = some r) : r.map Prod.fst = slots := by
  induction slots generalizing r with
  | nil => simp [project] at e; subst e; rfl
  | cons s t ih =>
    unfold project at e
    cases hl : look s with
    | none => simp [hl] at e
    | some a =>
      cases hp : project look t with
      | none => simp [hl, hp] at e
      | some q =>
        simp [hl, hp] at e
        subst e
        simp [ih q hp]

theorem project_origin (look : Nat → Option Att) (slots : List Nat) (r : List (Nat × Att))
    (e : project look slots = some r) : ∀ p ∈ r, look p.1 = some p.2 := by
  induction slots generalizing r with
  | nil => simp [project] at e; subst e; simp
  | cons s t ih =>
    unfold project at e
    cases hl : look s with
    | none => simp [hl] at e
    | some a =>
      cases hp : project look t with
      | none => simp [hl, hp] at e
      | some q =>
        simp [hl, hp] at e
        subst e
        intro p hp'
        simp at hp'
        rcases hp' with h | h
        · subst h; exact hl
        · exact ih q hp p h

/-- Records: true is a dispatch, false is an import. -/
def executed (rs : List Bool) : Nat := (rs.filter id).length

theorem imports_add_zero (n : Nat) (rs : List Bool) :
    executed (List.replicate n false ++ rs) = executed rs := by
  induction n with
  | zero => rfl
  | succ k ih => simp [executed, List.replicate_succ]

/-! Blocker receipt. A history is a list of (instance, outcome) pairs, oldest
    first. Verified inputs and caller authority are assumptions here. -/

abbrev Hist := List (Nat × Outcome)

/-- Latest committed outcome of one instance. -/
def latestOf (h : Hist) (s : Nat) : Option Outcome :=
  h.foldl (fun acc a => if a.1 = s then some a.2 else acc) none

/-- Required slots in declaration order. A refusal holds only the first failing
    slot and its latest outcome, so it has no carried prefix. -/
def decideSlots (h : Hist) : List Nat → Except (Nat × Option Outcome) (List Nat)
  | [] => .ok []
  | s :: t =>
    if latestOf h s = some .success then
      match decideSlots h t with
      | .ok r => .ok (s :: r)
      | .error e => .error e
    else .error (s, latestOf h s)

def carried : Except (Nat × Option Outcome) (List Nat) → Nat
  | .ok l => l.length
  | .error _ => 0

/-- The projection a caller may publish. -/
def disclose (visible : Bool) : Except (Nat × Option Outcome) (List Nat) → Option (Nat × Outcome)
  | .error (s, some .failure) => if visible then some (s, .failure) else none
  | .error (s, some .revoked) => if visible then some (s, .revoked) else none
  | _ => none

theorem latestOf_append_same (h : Hist) (s : Nat) (o : Outcome) :
    latestOf (h ++ [(s, o)]) s = some o := by
  simp [latestOf, List.foldl_append]

theorem latestOf_append_other (h : Hist) (s t : Nat) (o : Outcome) (ne : s ≠ t) :
    latestOf (h ++ [(s, o)]) t = latestOf h t := by
  simp [latestOf, List.foldl_append, ne]

/-- A newer failure of the next required instance, after a successful prefix of
    distinct slots, is the exact blocker whatever succeeded before. -/
theorem newer_failure_blocks (h : Hist) (pre rest : List Nat) (s : Nat)
    (fresh : s ∉ pre) (ok : ∀ p ∈ pre, latestOf h p = some .success) :
    decideSlots (h ++ [(s, .failure)]) (pre ++ s :: rest) = .error (s, some .failure) := by
  induction pre with
  | nil => simp [decideSlots, latestOf_append_same]
  | cons p t ih =>
    simp at fresh
    have hp : latestOf (h ++ [(s, .failure)]) p = some .success := by
      rw [latestOf_append_other h s p .failure fresh.1]
      exact ok p (by simp)
    have tail := ih fresh.2 (fun q hq => ok q (by simp [hq]))
    simp [decideSlots, hp, tail]

theorem newer_failure_carries_nothing (h : Hist) (pre rest : List Nat) (s : Nat)
    (fresh : s ∉ pre) (ok : ∀ p ∈ pre, latestOf h p = some .success) :
    carried (decideSlots (h ++ [(s, .failure)]) (pre ++ s :: rest)) = 0 := by
  rw [newer_failure_blocks h pre rest s fresh ok]
  rfl

theorem disclosed_blocker_is_exact (h : Hist) (pre rest : List Nat) (s : Nat)
    (fresh : s ∉ pre) (ok : ∀ p ∈ pre, latestOf h p = some .success) :
    disclose true (decideSlots (h ++ [(s, .failure)]) (pre ++ s :: rest)) = some (s, .failure) := by
  rw [newer_failure_blocks h pre rest s fresh ok]
  rfl

theorem hidden_discloses_nothing (r : Except (Nat × Option Outcome) (List Nat)) :
    disclose false r = none := by
  unfold disclose
  split <;> simp

/-- An admitted linear route supplies a unique path and an in-range cut.
    Successful publishers are selected by the existing latest-attempt rule. -/
theorem accepted_prefix (history : Nat → List Att) (path : List Nat) (cut : Nat)
    (unique : path.Nodup) (rows : List (Nat × Att))
    (ok : project (fun step => carry (history step)) (path.take cut) = some rows) :
    rows.map Prod.fst = path.take cut ∧ (rows.map Prod.fst).Nodup ∧
    ∀ row ∈ rows, latest (history row.1) = some row.2 ∧ row.2.2 = .success := by
  have order := project_map_fst _ _ _ ok
  refine ⟨order, ?_, ?_⟩
  · rw [order]
    exact unique.sublist (List.take_sublist _ _)
  · intro row present
    exact carry_is_latest_success _ _ (project_origin _ _ _ ok row present)

def authorizedRows (eligible : Nat × Att → Bool) (rows : List (Nat × Att)) :=
  rows.filter eligible

theorem authorization_filters_exactly (eligible : Nat × Att → Bool)
    (rows : List (Nat × Att)) (row : Nat × Att) :
    row ∈ authorizedRows eligible rows ↔ row ∈ rows ∧ eligible row = true := by
  simp [authorizedRows]

structure Installed where
  ready : Option Nat
  used : Nat
  starts : Nat

def install (target base : Nat) (records : List Bool) : Installed :=
  records.foldl (fun state localStart =>
    if localStart then ⟨none, state.used + 1, state.starts + 1⟩ else state)
    ⟨some target, base, 0⟩

theorem install_counts (target base : Nat) (localRecords : List Bool) :
    (install target base localRecords).used = base + executed localRecords ∧
    (install target base localRecords).starts = executed localRecords := by
  have counts (state : Installed) (records : List Bool) :
      let result := records.foldl (fun state localStart =>
        if localStart then ⟨none, state.used + 1, state.starts + 1⟩ else state) state
      result.used = state.used + executed records ∧
      result.starts = state.starts + executed records := by
    induction records generalizing state with
    | nil => simp [executed]
    | cons start tail ih =>
      cases start
      · simpa [executed] using ih state
      · simpa [executed, Nat.add_assoc, Nat.add_comm 1] using
          ih ⟨none, state.used + 1, state.starts + 1⟩
  simpa [install] using counts ⟨some target, base, 0⟩ localRecords

theorem installed_prefix_counts (target base count : Nat) (localRecords : List Bool) :
    let state := install target base (List.replicate count false ++ localRecords)
    state.used = base + executed localRecords ∧ state.starts = executed localRecords := by
  simpa only [imports_add_zero] using install_counts target base (List.replicate count false ++ localRecords)

theorem installed_prefix_ready (target base count : Nat) :
    install target base (List.replicate count false) = ⟨some target, base, 0⟩ := by
  induction count with
  | zero => rfl
  | succ n ih => simpa [install, List.replicate_succ] using ih

-- Runnable boundary vectors, checked against the Odin tests.
#eval disclose true (decideSlots [(0, .success), (1, .success), (1, .failure)] [0, 1])
#eval disclose false (decideSlots [(0, .success), (1, .success), (1, .failure)] [0, 1])
#eval carried (decideSlots [(0, .success), (1, .success), (1, .failure)] [0, 1])
#eval carry [(1, .success), (2, .failure)]
#eval carry [(1, .failure), (2, .success)]
#eval carry []
#eval executed [false, true, false]

example : carry [(1, .success), (2, .failure)] = none := by decide
example : carry [(1, .failure), (2, .success)] = some (2, .success) := by decide
example : executed [false, true, false] = 1 := by decide

end RerunEvidence
