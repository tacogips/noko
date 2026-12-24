/-!
The batch rule of `workflow import`. The guard order mirrors
`odin/workflowcli/transfer.odin`. SQLite atomicity is not modelled.
-/
namespace WorkflowTransfer

structure Facts where
  repeated : Bool
  present : Bool
  live : Bool
  userOwned : Bool
  claimed : Bool

inductive Outcome where
  | repeated | ownership | deleted | exists_ | create | overwrite
deriving DecidableEq

def outcome (f : Facts) (ow : Bool) : Outcome :=
  if f.repeated then .repeated
  else if !f.present then .create
  else if !f.userOwned || f.claimed then .ownership
  else if !f.live then .deleted
  else if !ow then .exists_
  else .overwrite

def publishes : Outcome → Bool
  | .create => true
  | .overwrite => true
  | _ => false

/-- The index and facts of the first entry that satisfies `bad`. -/
def firstWith (bad : Facts → Bool) : List Facts → Option (Nat × Facts)
  | [] => none
  | f :: rest =>
    if bad f then some (0, f)
    else (firstWith bad rest).map (fun found => (found.1 + 1, found.2))

private theorem firstWith_none (bad : Facts → Bool) (fs : List Facts) :
    firstWith bad fs = none ↔ ∀ f ∈ fs, bad f = false := by
  induction fs with
  | nil => simp [firstWith]
  | cons head rest ih =>
    cases h : bad head <;> simp [firstWith, h, ih]

/-- The first refusal. A repeated ID anywhere is reported before any other. -/
def plan (fs : List Facts) (ow : Bool) : Option (Outcome × Nat) :=
  match firstWith (fun f => f.repeated) fs with
  | some (at_, _) => some (.repeated, at_)
  | none =>
    (firstWith (fun f => !publishes (outcome f ow)) fs).map (fun found => (outcome found.2 ow, found.1))

def admitted (fs : List Facts) (ow : Bool) : Bool :=
  !fs.isEmpty && (plan fs ow).isNone

theorem admitted_iff (fs : List Facts) (ow : Bool) :
    admitted fs ow = true ↔ fs ≠ [] ∧ ∀ f ∈ fs, publishes (outcome f ow) = true := by
  have key : plan fs ow = none ↔ ∀ f ∈ fs, publishes (outcome f ow) = true := by
    unfold plan
    constructor
    · intro h
      cases hr : firstWith (fun f => f.repeated) fs with
      | some found => simp [hr] at h
      | none =>
        simp [hr] at h
        have all := (firstWith_none _ fs).mp h
        intro f member
        simpa using all f member
    · intro h
      have none_repeated : firstWith (fun f => f.repeated) fs = none := by
        refine (firstWith_none _ fs).mpr (fun f member => ?_)
        cases hrep : f.repeated
        · rfl
        · have := h f member
          simp [outcome, hrep, publishes] at this
      have none_refused : firstWith (fun f => !publishes (outcome f ow)) fs = none :=
        (firstWith_none _ fs).mpr (fun f member => by simp [h f member])
      simp [none_repeated, none_refused]
  unfold admitted
  cases fs with
  | nil => simp
  | cons head rest => simp [Option.isNone_iff_eq_none, key]

structure Head where
  live : Bool
  userOwned : Bool
  claimed : Bool
  revision : Nat

abbrev Store := Nat → Option Head

def factsOf (s : Store) (seen : List Nat) (id : Nat) : Facts :=
  match s id with
  | none => ⟨seen.contains id, false, false, false, false⟩
  | some h => ⟨seen.contains id, true, h.live, h.userOwned, h.claimed⟩

def facts (s : Store) : List Nat → List Nat → List Facts
  | _, [] => []
  | seen, id :: rest => factsOf s seen id :: facts s (id :: seen) rest

private theorem facts_length (s : Store) (seen ids : List Nat) : (facts s seen ids).length = ids.length := by
  induction ids generalizing seen with
  | nil => rfl
  | cons head rest ih => simp [facts, ih]

def advance (s : Store) (id : Nat) : Store :=
  fun other =>
    if other = id then
      match s id with
      | none => some ⟨true, true, false, 1⟩
      | some h => some { h with revision := h.revision + 1 }
    else s other

/-- The new store and the entries that were published. -/
def publish (s : Store) (ids : List Nat) (ow : Bool) : Store × List Facts :=
  if admitted (facts s [] ids) ow then
    (ids.foldl advance s, (facts s [] ids).filter (fun f => publishes (outcome f ow)))
  else (s, [])

theorem refused_changes_nothing (s : Store) (ids : List Nat) (ow : Bool)
    (refused : admitted (facts s [] ids) ow = false) : (publish s ids ow).1 = s := by
  simp [publish, refused]

theorem admitted_publishes_every_entry (s : Store) (ids : List Nat) (ow : Bool)
    (ok : admitted (facts s [] ids) ow = true) : (publish s ids ow).2.length = ids.length := by
  have all := ((admitted_iff _ _).mp ok).2
  simp only [publish, ok, ite_true]
  rw [List.filter_eq_self.mpr all, facts_length]

theorem without_overwrite_only_absent (fs : List Facts) (ok : admitted fs false = true) :
    ∀ f ∈ fs, f.present = false := by
  intro f member
  have h := ((admitted_iff _ _).mp ok).2 f member
  rcases f with ⟨r, p, l, u, c⟩
  cases r <;> cases p <;> cases l <;> cases u <;> cases c <;> simp [outcome, publishes] at h ⊢

theorem never_touches_protected (fs : List Facts) (ow : Bool) (ok : admitted fs ow = true) :
    ∀ f ∈ fs, f.present = true → f.live = true ∧ f.userOwned = true ∧ f.claimed = false := by
  intro f member present
  have h := ((admitted_iff _ _).mp ok).2 f member
  rcases f with ⟨r, p, l, u, c⟩
  cases r <;> cases p <;> cases l <;> cases u <;> cases c <;> cases ow <;>
    simp [outcome, publishes] at h present ⊢

def absent : Facts := ⟨false, false, false, false, false⟩
def owned : Facts := ⟨false, true, true, true, false⟩

#guard plan [absent, owned] false == some (.exists_, 1)
#guard plan [owned, absent, { absent with repeated := true }] false == some (.repeated, 2)
#guard admitted [absent, owned] true
#guard !admitted [] true
#guard !admitted [{ owned with claimed := true }] true

end WorkflowTransfer
