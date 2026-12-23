/- Independent model of the public workflow catalog rules of
docs/migration/noko-legacy-graphql-public-catalog.md. The Quint replay checks
the production Odin decisions; this file proves the properties of the rules. -/
namespace PublicCatalog

inductive Code where
  | ok | notFound | immutable | forbidden | conflict
  deriving DecidableEq

inductive Partition where
  | project | user
  deriving DecidableEq

inductive Retire where
  | deactivate | delete
  deriving DecidableEq

def resolve (project user : Bool) : Option Partition :=
  if project then some .project else if user then some .user else none

def revisionCheck (supplied : Option Nat) (live : Nat) : Code :=
  match supplied with
  | none => .ok
  | some value => if value = live then .ok else .conflict

def mutationDecide (authorized mutableUser : Bool) (supplied : Option Nat) (live : Nat) : Code :=
  if !authorized then .forbidden
  else if !mutableUser then .immutable
  else revisionCheck supplied live

structure Workflow where
  live : Bool
  active : Bool

def retireOne (mode : Retire) (w : Workflow) : Workflow :=
  match mode with
  | .deactivate => { w with active := false }
  | .delete => { live := false, active := false }

def consolidate (code : Code) (mode : Retire) (sources : List Workflow) : List Workflow :=
  if code = .ok then sources.map (retireOne mode) else sources

def commit (code : Code) (before after : Nat) : Nat :=
  if code = .ok then after else before

theorem project_precedes_user (user : Bool) : resolve true user = some .project := rfl

theorem user_resolves_without_project : resolve false true = some .user := rfl

theorem publish_iff (authorized mutableUser : Bool) (supplied : Option Nat) (live : Nat) :
    mutationDecide authorized mutableUser supplied live = .ok ↔
      authorized = true ∧ mutableUser = true ∧ (supplied = none ∨ supplied = some live) := by
  cases authorized
  · simp [mutationDecide]
  · cases mutableUser
    · simp [mutationDecide]
    · cases supplied with
      | none => simp [mutationDecide, revisionCheck]
      | some value =>
        by_cases h : value = live
        · simp [mutationDecide, revisionCheck, h]
        · simp [mutationDecide, revisionCheck, h]

theorem immutable_never_publishes (authorized : Bool) (supplied : Option Nat) (live : Nat) :
    mutationDecide authorized false supplied live ≠ .ok := by
  intro h
  have facts := (publish_iff authorized false supplied live).mp h
  exact absurd facts.2.1 (by decide)

theorem refusal_writes_nothing (code : Code) (before after : Nat) (h : code ≠ .ok) :
    commit code before after = before := by
  simp only [commit, h, ite_false]

theorem refused_consolidation_retires_nothing (code : Code) (mode : Retire) (sources : List Workflow)
    (h : code ≠ .ok) : consolidate code mode sources = sources := by
  simp only [consolidate, h, ite_false]

theorem committed_retirement_is_total (mode : Retire) (sources : List Workflow) :
    ∀ w ∈ consolidate .ok mode sources, w.active = false := by
  intro w hw
  simp only [consolidate, ite_true, List.mem_map] at hw
  obtain ⟨source, _, rfl⟩ := hw
  cases mode <;> rfl

theorem delete_removes_every_source (sources : List Workflow) :
    ∀ w ∈ consolidate .ok .delete sources, w.live = false := by
  intro w hw
  simp only [consolidate, ite_true, List.mem_map] at hw
  obtain ⟨source, _, rfl⟩ := hw
  rfl

theorem deactivate_keeps_liveness (w : Workflow) : (retireOne .deactivate w).live = w.live := rfl

end PublicCatalog
