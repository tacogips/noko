import NokoSpec.Runtime.PkgRegistryResolve
namespace Oracle.Groups.Runtime.PkgRegistryResolve
open NokoSpec.Runtime.PkgRegistryResolve

theorem peel_saturated (g : Graph) (fuel : Nat) (order : List String)
    (h : g.length ≤ fuel) : peel fuel g order = peel g.length g order := by
  induction n : g.length using Nat.strongRecOn generalizing g fuel order with
  | ind n ih =>
    cases g with
    | nil => simp only [List.length_nil] at n; subst_vars; cases fuel <;> rfl
    | cons x xs =>
      cases fuel with
      | zero => simp at h
      | succ f =>
        simp only [List.length_cons] at n h
        rw [← n]
        simp only [peel]
        cases hf : (x :: xs).find? (fun (_, deps) => deps.all order.contains) with
        | none => rfl
        | some node =>
          have hm : node ∈ x :: xs := List.mem_of_find?_eq_some hf
          have hl := List.length_erase_of_mem hm
          simp only [List.length_cons] at hl
          simp only
          rw [ih _ (by omega) _ f _ (by omega) rfl]
          congr 1

def evalPeel (fuel : Nat) (g : Graph) (order : List String) := peel (min fuel g.length) g order

theorem evalPeel_eq (fuel : Nat) (g : Graph) (order : List String) :
    evalPeel fuel g order = peel fuel g order := by
  unfold evalPeel
  by_cases h : fuel ≤ g.length
  · rw [Nat.min_eq_left h]
  · rw [Nat.min_eq_right (by omega)]
    exact (peel_saturated g fuel order (by omega)).symm
def evalTopoSort (g : Graph) : Except CycleError (List String) :=
  match evalPeel g.length g [] with
  | none => .error .cycleDetected
  | some order => if validOrder g order then .ok order else .error .cycleDetected

theorem evalTopoSort_eq (g : Graph) : evalTopoSort g = topoSort g := by
  unfold evalTopoSort topoSort
  rw [evalPeel_eq]
  rfl
end Oracle.Groups.Runtime.PkgRegistryResolve
