-- Repository topic policy. For arbitrary states an accepted replacement keeps
-- identity, kind and root, projects the requested mode and lists and advances
-- the revision once. A refusal changes nothing and an old key never works again.
-- Filesystem, parser and locking evidence belongs to the native checks.

namespace TopicPolicy

inductive Kind | legacy | general | project | gitRepo
deriving DecidableEq

inductive Mode | absent | bundle | presynced
deriving DecidableEq

inductive Request | omitted | bundle | presynced | remoteRef
deriving DecidableEq

structure Lists where
  tags : List Nat
  nodes : Option (List Nat)
  workflows : List Nat
deriving DecidableEq

structure Topic where
  bot : Nat
  topic : Nat
  rev : Nat
  kind : Kind
  root : Nat
  mode : Mode
  lists : Lists

def nextMode (kind : Kind) (mode : Mode) : Request → Option Mode
  | .omitted => some mode
  | .bundle => if kind = .gitRepo then some .bundle else none
  | .presynced => if kind = .gitRepo then some .presynced else none
  | .remoteRef => none

def replace (t : Topic) (key cap : Nat) (lists : Lists) (req : Request) : Option Topic :=
  if t.rev = key ∧ t.rev < cap then
    match nextMode t.kind t.mode req with
    | some m =>
      if m = t.mode ∧ lists = t.lists then none
      else some { t with rev := t.rev + 1, mode := m, lists := lists }
    | none => none
  else none

theorem accepted_exact (t t' : Topic) (key cap : Nat) (lists : Lists) (req : Request)
    (h : replace t key cap lists req = some t') :
    t'.bot = t.bot ∧ t'.topic = t.topic ∧ t'.kind = t.kind ∧ t'.root = t.root ∧
      t'.lists = lists ∧ t'.rev = t.rev + 1 ∧ t.rev = key ∧ nextMode t.kind t.mode req = some t'.mode := by
  unfold replace at h
  split at h
  · rename_i hkey
    split at h
    · rename_i m hm
      split at h
      · cases h
      · injection h with h
        subst h
        exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, hkey.1, hm⟩
    · cases h
  · cases h

theorem omitted_keeps_mode (t t' : Topic) (key cap : Nat) (lists : Lists)
    (h : replace t key cap lists .omitted = some t') : t'.mode = t.mode := by
  have hm := (accepted_exact t t' key cap lists .omitted h).2.2.2.2.2.2.2
  simp only [nextMode, Option.some.injEq] at hm
  exact hm.symm

theorem named_mode_needs_repository (kind : Kind) (mode : Mode) (h : kind ≠ .gitRepo) :
    nextMode kind mode .bundle = none ∧ nextMode kind mode .presynced = none := by
  simp [nextMode, h]

theorem remote_ref_refused (kind : Kind) (mode : Mode) : nextMode kind mode .remoteRef = none := rfl

/-- Only a repository has a mode, and it always has one. -/
def WellFormed (kind : Kind) (mode : Mode) : Prop := kind = .gitRepo ↔ mode ≠ .absent

theorem next_mode_well_formed (kind : Kind) (mode next : Mode) (req : Request)
    (w : WellFormed kind mode) (h : nextMode kind mode req = some next) : WellFormed kind next := by
  unfold WellFormed at *
  -- Every request, kind and mode is closed once the next mode is substituted.
  cases req <;> cases kind <;> cases mode <;> simp [nextMode] at h w <;> subst next <;> decide

theorem accepted_well_formed (t t' : Topic) (key cap : Nat) (lists : Lists) (req : Request)
    (w : WellFormed t.kind t.mode) (h : replace t key cap lists req = some t') :
    WellFormed t'.kind t'.mode := by
  have x := accepted_exact t t' key cap lists req h
  rw [x.2.2.1]
  exact next_mode_well_formed t.kind t.mode t'.mode req w x.2.2.2.2.2.2.2

structure Edit where
  key : Nat
  lists : Lists
  req : Request

def attempt (cap : Nat) (t : Topic) (e : Edit) : Topic :=
  match replace t e.key cap e.lists e.req with
  | some t' => t'
  | none => t

theorem refusal_identity (cap : Nat) (t : Topic) (e : Edit)
    (h : replace t e.key cap e.lists e.req = none) : attempt cap t e = t := by
  simp [attempt, h]

theorem attempt_monotone (cap : Nat) (t : Topic) (e : Edit) : t.rev ≤ (attempt cap t e).rev := by
  unfold attempt
  split
  · rename_i t' h
    have hx := (accepted_exact t t' e.key cap e.lists e.req h).2.2.2.2.2.1
    omega
  · exact Nat.le_refl _

theorem attempts_monotone (cap : Nat) (edits : List Edit) :
    ∀ t : Topic, t.rev ≤ (edits.foldl (attempt cap) t).rev := by
  induction edits with
  | nil => intro t; exact Nat.le_refl _
  | cons e rest ih =>
    intro t
    exact Nat.le_trans (attempt_monotone cap t e) (ih (attempt cap t e))

theorem old_key_excluded (t t' : Topic) (key cap : Nat) (lists : Lists) (req : Request)
    (h : replace t key cap lists req = some t') (edits : List Edit) (later : Lists) (again : Request) :
    replace (edits.foldl (attempt cap) t') key cap later again = none := by
  have x := accepted_exact t t' key cap lists req h
  have h1 := x.2.2.2.2.2.1
  have h2 := x.2.2.2.2.2.2.1
  have h3 := attempts_monotone cap edits t'
  have stale : ¬ ((edits.foldl (attempt cap) t').rev = key ∧ (edits.foldl (attempt cap) t').rev < cap) := by
    intro c
    have c1 := c.1
    omega
  simp only [replace, stale, ite_false]

def plain : Lists := { tags := [], nodes := none, workflows := [] }
def localOnly : Lists := { tags := [], nodes := some [], workflows := [] }
def repo : Topic := { bot := 1, topic := 1, rev := 1, kind := .gitRepo, root := 1, mode := .presynced, lists := plain }

example : (replace repo 1 9 localOnly .omitted).map (·.mode) = some .presynced := by decide
example : (replace repo 1 9 plain .bundle).map (·.mode) = some .bundle := by decide
example : (replace repo 1 9 plain .omitted).isSome = false := by decide
example : (replace repo 1 9 localOnly .remoteRef).isSome = false := by decide
example : (replace { repo with kind := .project, mode := .absent } 1 9 localOnly .bundle).isSome = false := by decide

#print axioms accepted_exact
#print axioms accepted_well_formed
#print axioms old_key_excluded

end TopicPolicy
