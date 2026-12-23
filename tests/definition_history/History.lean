/- Audit history selection of one workflow key. It models the pure decision of
odin/definitionedit/history.odin. It assumes keys, commits and versions were
already decoded within their signed widths. SQL integrity, stream reading,
projection and HTTP are covered by native tests only. -/
namespace DefinitionHistory

structure Event where
  key : Nat
  commit : Nat
  version : Nat
  operation : Nat

structure Row where
  commit : Nat
  version : Nat
  operation : Nat
  retained : Bool

def maxLimit : Nat := 1000

def row (branch : List Nat) (e : Event) : Row :=
  ⟨e.commit, e.version, e.operation, decide (e.version ∈ branch)⟩

def collect (key : Nat) (branch : List Nat) : Nat → List Event → List Row
  | 0, _ => []
  | _ + 1, [] => []
  | n + 1, e :: es =>
    if e.key = key then row branch e :: collect key branch n es
    else collect key branch (n + 1) es

def Descending (events : List Event) : Prop :=
  events.Pairwise (fun a b => b.commit < a.commit)

open Classical in
noncomputable def select (key : Nat) (branch : List Nat) (limit : Nat) (events : List Event) :
    Option (List Row) :=
  if limit ≤ maxLimit ∧ Descending events then some (collect key branch limit events) else none

theorem collect_prefix (key : Nat) (branch : List Nat) (limit : Nat) (events : List Event) :
    collect key branch limit events =
      ((events.filter (fun e => e.key = key)).take limit).map (row branch) := by
  induction events generalizing limit with
  | nil => cases limit <;> simp [collect]
  | cons e es ih =>
    cases limit with
    | zero => simp [collect]
    | succ n =>
      by_cases h : e.key = key
      · simp [collect, h, ih]
      · simp [collect, h, ih]

theorem select_exact_prefix (key : Nat) (branch : List Nat) (limit : Nat) (events : List Event)
    (rows : List Row) (h : select key branch limit events = some rows) :
    rows = ((events.filter (fun e => e.key = key)).take limit).map (row branch) := by
  simp only [select] at h
  split at h
  · rw [← collect_prefix]
    exact (Option.some.inj h).symm
  · cases h

theorem select_retained (key : Nat) (branch : List Nat) (limit : Nat) (events : List Event)
    (rows : List Row) (h : select key branch limit events = some rows) (r : Row) (hr : r ∈ rows) :
    r.retained = true ↔ r.version ∈ branch := by
  rw [select_exact_prefix key branch limit events rows h] at hr
  obtain ⟨e, _, he⟩ := List.mem_map.mp hr
  subst he
  simp [row]

theorem select_bounded (key : Nat) (branch : List Nat) (limit : Nat) (events : List Event)
    (rows : List Row) (h : select key branch limit events = some rows) :
    rows.length ≤ limit := by
  rw [select_exact_prefix key branch limit events rows h, List.length_map, List.length_take]
  exact Nat.min_le_left _ _

theorem select_descending (key : Nat) (branch : List Nat) (limit : Nat) (events : List Event)
    (rows : List Row) (h : select key branch limit events = some rows) :
    rows.Pairwise (fun a b => b.commit < a.commit) := by
  have ordered : Descending events := by
    simp only [select] at h
    split at h
    · rename_i valid
      exact valid.2
    · cases h
  rw [select_exact_prefix key branch limit events rows h, List.pairwise_map]
  have part : ((events.filter (fun e => e.key = key)).take limit).Sublist events :=
    (List.take_sublist _ _).trans (by simp)
  exact List.Pairwise.sublist part ordered

theorem select_refuses_limit (key : Nat) (branch : List Nat) (limit : Nat) (events : List Event)
    (h : maxLimit < limit) : select key branch limit events = none := by
  have over : ¬ limit ≤ maxLimit := by omega
  simp [select, over]

theorem select_refuses_order (key : Nat) (branch : List Nat) (limit : Nat) (events : List Event)
    (h : ¬ Descending events) : select key branch limit events = none := by
  simp [select, h]

end DefinitionHistory
