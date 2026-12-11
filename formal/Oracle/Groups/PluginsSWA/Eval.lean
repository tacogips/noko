import NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

namespace Oracle.Groups.PluginsSWA.SocialTierPolicy
open NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

-- Empty frontiers remain empty, regardless of the fuel supplied.
theorem reachable_empty (g : SocialCrateGraph) (n : Nat) : reachableInFuel g n [] = [] := by
  induction n with
  | zero => rfl
  | succ n ih => simp [reachableInFuel, ih]

def evalReachableInFuel (g : SocialCrateGraph) : Nat → List String → List String
  | _, [] => []
  | 0, starts => starts
  | n + 1, starts =>
    let next := starts.flatMap fun id =>
      match g.find? (fun node => node.id == id) with
      | some node => node.directDeps
      | none => []
    starts ++ evalReachableInFuel g n next

theorem evalReachableInFuel_eq (g : SocialCrateGraph) (n : Nat) (starts : List String) :
    evalReachableInFuel g n starts = reachableInFuel g n starts := by
  induction n generalizing starts with
  | zero => cases starts <;> rfl
  | succ n ih =>
    cases starts with
    | nil => simp [evalReachableInFuel, reachable_empty]
    | cons h t =>
      simp only [evalReachableInFuel, reachableInFuel]
      rw [ih]
      rfl
end Oracle.Groups.PluginsSWA.SocialTierPolicy
