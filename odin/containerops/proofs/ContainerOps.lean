/- Decisions of `noko storage container` and `noko setup container`.
   The production procedures are in odin/containerops. -/
namespace ContainerOps

inductive Engine where
  | none
  | appleNotAdmitted
  | unreachable
  | admitted
  deriving DecidableEq

inductive Probe where
  | notRun
  | supported
  | unsupported
  deriving DecidableEq

inductive Decision where
  | skipReadOnly
  | unavailable
  | skipNoBudget
  | probe
  | unsupported
  | prune
  deriving DecidableEq

/-- `budget` is `none` for both an absent and a cleared amount. -/
def decideReclaim (requested : Bool) (engine : Engine) (budget : Option Nat) (p : Probe) : Decision :=
  if requested = false then .skipReadOnly
  else if engine = .admitted then
    match budget with
    | Option.none => .skipNoBudget
    | some _ =>
      match p with
      | .notRun => .probe
      | .unsupported => .unsupported
      | .supported => .prune
  else .unavailable

theorem read_only_safe (engine : Engine) (budget : Option Nat) (p : Probe) :
    decideReclaim false engine budget p = .skipReadOnly := by
  simp [decideReclaim]

theorem prune_iff (requested : Bool) (engine : Engine) (budget : Option Nat) (p : Probe) :
    decideReclaim requested engine budget p = .prune ↔
      requested = true ∧ engine = .admitted ∧ budget.isSome = true ∧ p = .supported := by
  cases requested <;> cases engine <;> cases budget <;> cases p <;> simp [decideReclaim]

inductive Status where
  | ok
  | unknown
  | low
  deriving DecidableEq

def worst : Status → Status → Status
  | .low, _ => .low
  | _, .low => .low
  | .unknown, _ => .unknown
  | _, .unknown => .unknown
  | .ok, .ok => .ok

def volumeStatus (available : Nat) : Option Nat → Status
  | Option.none => .ok
  | some minimum => if available < minimum * 1048576 then .low else .ok

theorem below_threshold_is_low (available minimum : Nat) (h : available < minimum * 1048576) :
    volumeStatus available (some minimum) = .low := by
  simp [volumeStatus, h]

theorem low_is_never_downgraded (other : Status) :
    worst .low other = .low ∧ worst other .low = .low := by
  cases other <;> decide

theorem any_low_volume_forces_low (observed : List Status) :
    ∀ start : Status, (start = .low ∨ Status.low ∈ observed) → observed.foldl worst start = .low := by
  induction observed with
  | nil =>
    intro start h
    cases h with
    | inl h => exact h
    | inr h => cases h
  | cons first rest ih =>
    intro start h
    rw [List.foldl_cons]
    apply ih
    cases h with
    | inl h =>
      left
      subst h
      cases first <;> rfl
    | inr h =>
      cases List.mem_cons.mp h with
      | inl h =>
        left
        subst h
        cases start <;> rfl
      | inr h => exact Or.inr h

def exitCode (status : Status) (requested succeeded : Bool) : Nat :=
  if status = .low then 3 else if requested && !succeeded then 1 else 0

theorem low_exits_three (requested succeeded : Bool) : exitCode .low requested succeeded = 3 := by
  cases requested <;> cases succeeded <;> decide

theorem failed_reclaim_is_nonzero (status : Status) : exitCode status true false ≠ 0 := by
  cases status <;> decide

structure Modes where
  dryRun : Bool
  printScript : Bool
  assumeYes : Bool
  openInstaller : Bool
  deriving DecidableEq

def Modes.count (m : Modes) : Nat :=
  m.dryRun.toNat + m.printScript.toNat + m.assumeYes.toNat + m.openInstaller.toNat

inductive Action where
  | conflict
  | renderPlan
  | printScript
  | refuseNoPinnedInstaller
  | launchOpener
  deriving DecidableEq

def decideSetup (m : Modes) : Action :=
  if m.count > 1 then .conflict
  else if m.assumeYes then .refuseNoPinnedInstaller
  else if m.openInstaller then .launchOpener
  else if m.printScript then .printScript
  else .renderPlan

def setupExit : Action → Bool → Nat
  | .conflict, _ => 2
  | .refuseNoPinnedInstaller, _ => 1
  | .launchOpener, opened => if opened then 0 else 1
  | .renderPlan, _ => 0
  | .printScript, _ => 0

theorem valid_setup_has_one_mode (m : Modes) : decideSetup m ≠ .conflict ↔ m.count ≤ 1 := by
  cases m with
  | mk dry raw yes opener =>
    cases dry <;> cases raw <;> cases yes <;> cases opener <;> decide

theorem yes_alone_refuses (opened : Bool) :
    decideSetup ⟨false, false, true, false⟩ = .refuseNoPinnedInstaller ∧
      setupExit (decideSetup ⟨false, false, true, false⟩) opened = 1 := by
  cases opened <;> decide

theorem only_open_installer_launches (m : Modes) :
    decideSetup m = .launchOpener ↔ m = ⟨false, false, false, true⟩ := by
  cases m with
  | mk dry raw yes opener =>
    cases dry <;> cases raw <;> cases yes <;> cases opener <;> decide

end ContainerOps
