/-
Decisions of odin/approot: which location is used, what one directory walk step
does and what a whole walk does. This models the pure decisions only, not the
Odin code or the filesystem. The Odin table tests check the same tables.
-/
namespace AppRoot

inductive Choice where
  | explicit
  | default
  | noHome
  deriving DecidableEq, Repr

inductive Presence where
  | absent
  | unsafeEntry
  | isPrivate
  deriving DecidableEq, Repr

inductive Step where
  | enter
  | make
  | stopAbsent
  | refuse
  deriving DecidableEq, Repr

inductive Status where
  | ready
  | absent
  | unsafeEntry
  deriving DecidableEq, Repr

def choose (flagged : Bool) (homeSet : Bool) : Choice :=
  if flagged then .explicit else if homeSet then .default else .noHome

def componentStep : Presence → Bool → Step
  | .absent, true => .make
  | .absent, false => .stopAbsent
  | .unsafeEntry, _ => .refuse
  | .isPrivate, _ => .enter

/-- The walk result and the number of directories it makes. -/
def walk (create : Bool) : List Presence → Status × Nat
  | [] => (.ready, 0)
  | p :: rest =>
    match componentStep p create with
    | .enter => walk create rest
    | .make => ((walk create rest).1, (walk create rest).2 + 1)
    | .stopAbsent => (.absent, 0)
    | .refuse => (.unsafeEntry, 0)

theorem explicit_wins (homeSet : Bool) : choose true homeSet = .explicit := rfl

theorem read_never_makes (p : Presence) : componentStep p false ≠ .make := by
  cases p <;> decide

theorem unsafe_never_enters (create : Bool) : componentStep .unsafeEntry create = .refuse := by
  cases create <;> rfl

theorem walk_ready_all_private (ps : List Presence) :
    (walk false ps).1 = .ready → ∀ p ∈ ps, p = .isPrivate := by
  induction ps with
  | nil => intro _ p hp; cases hp
  | cons head rest ih =>
    intro h p hp
    cases head with
    | absent => simp [walk, componentStep] at h
    | unsafeEntry => simp [walk, componentStep] at h
    | isPrivate =>
      simp [walk, componentStep] at h
      cases List.mem_cons.mp hp with
      | inl eq => exact eq
      | inr mem => exact ih h p mem

theorem walk_read_makes_zero (ps : List Presence) : (walk false ps).2 = 0 := by
  induction ps with
  | nil => rfl
  | cons head rest ih =>
    cases head <;> simp [walk, componentStep, ih]

end AppRoot
