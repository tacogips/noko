-- Formal contract for `odin/pluginpolicy`
-- (docs/migration/noko-plugin-owner-policy.md).
--
-- Proved here over the same comparisons the Odin code makes. Rule text is
-- abstracted to an identity because only equality is used.
--   * merged denial membership is user or project;
--   * a project layer never removes a denial and never turns auto-install on;
--   * a repeated deny changes nothing;
--   * a refused or stale commit leaves the layer unchanged;
--   * the project scope admits only deny and off.
-- Filesystem identity, locking and durability are native test evidence and are
-- not proved here.

namespace PluginPolicy

structure Settings where
  rules : List Nat
  auto : Option Bool
  deriving DecidableEq, Repr

def addRule (rules : List Nat) (rule : Nat) : List Nat :=
  if rule ∈ rules then rules else rules ++ [rule]

def mergeRules (user project : List Nat) : List Nat :=
  project.foldl addRule user

def mergeAuto (user project : Option Bool) : Option Bool :=
  if project = some false then some false else user

def merge (user project : Settings) : Settings :=
  { rules := mergeRules user.rules project.rules, auto := mergeAuto user.auto project.auto }

theorem mem_addRule (rules : List Nat) (rule x : Nat) :
    x ∈ addRule rules rule ↔ x ∈ rules ∨ x = rule := by
  unfold addRule
  split
  · rename_i h
    constructor
    · intro hx
      exact Or.inl hx
    · intro hx
      cases hx with
      | inl hx => exact hx
      | inr hx => exact hx ▸ h
  · simp only [List.mem_append, List.mem_singleton]

theorem merge_membership (user project : List Nat) (x : Nat) :
    x ∈ mergeRules user project ↔ x ∈ user ∨ x ∈ project := by
  unfold mergeRules
  induction project generalizing user with
  | nil => simp only [List.foldl_nil, List.not_mem_nil, or_false]
  | cons head tail ih =>
    simp only [List.foldl_cons, ih, mem_addRule, List.mem_cons, or_assoc]

theorem project_keeps_user_denials (user project : Settings) (x : Nat)
    (h : x ∈ user.rules) : x ∈ (merge user project).rules :=
  (merge_membership user.rules project.rules x).mpr (Or.inl h)

theorem project_never_enables (user project : Option Bool)
    (h : mergeAuto user project = some true) : user = some true := by
  unfold mergeAuto at h
  split at h
  · cases h
  · exact h

theorem repeated_deny (rules : List Nat) (rule : Nat) :
    addRule (addRule rules rule) rule = addRule rules rule := by
  have h : rule ∈ addRule rules rule := (mem_addRule rules rule rule).mpr (Or.inr rfl)
  generalize addRule rules rule = merged at h ⊢
  unfold addRule
  split
  · rfl
  · contradiction

inductive Scope where
  | user
  | project
  deriving DecidableEq

inductive Edit where
  | deny (rule : Nat)
  | allow (rule : Nat)
  | auto (on : Bool)

def authorized : Scope → Edit → Bool
  | .user, _ => true
  | .project, .deny _ => true
  | .project, .allow _ => false
  | .project, .auto on => !on

def change (s : Settings) : Edit → Settings
  | .deny rule => { s with rules := addRule s.rules rule }
  | .allow rule => { s with rules := s.rules.filter (fun r => r != rule) }
  | .auto on => { s with auto := some on }

structure Stamp where
  present : Bool
  device : Nat
  inode : Nat
  content : Nat
  deriving DecidableEq

def stale (expected current : Stamp) : Bool :=
  if expected.present != current.present then true
  else if !expected.present then false
  else expected.device != current.device || expected.inode != current.inode
    || expected.content != current.content

def commit (scope : Scope) (edit : Edit) (expected current : Stamp) (s : Settings) : Settings :=
  if authorized scope edit && !stale expected current then change s edit else s

theorem unauthorized_unchanged (scope : Scope) (edit : Edit) (expected current : Stamp)
    (s : Settings) (h : authorized scope edit = false) :
    commit scope edit expected current s = s := by
  simp only [commit, h, Bool.false_and, Bool.false_eq_true, ite_false]

theorem stale_unchanged (scope : Scope) (edit : Edit) (expected current : Stamp)
    (s : Settings) (h : stale expected current = true) :
    commit scope edit expected current s = s := by
  simp only [commit, h, Bool.not_true, Bool.and_false, Bool.false_eq_true, ite_false]

theorem project_commit_keeps_denials (edit : Edit) (expected current : Stamp)
    (s : Settings) (x : Nat) (h : x ∈ s.rules) :
    x ∈ (commit .project edit expected current s).rules := by
  unfold commit
  split
  · rename_i admitted
    cases edit with
    | deny rule => exact (mem_addRule s.rules rule x).mpr (Or.inl h)
    | allow rule => simp only [authorized, Bool.false_and, Bool.false_eq_true] at admitted
    | auto on => exact h
  · exact h

-- Release consent (docs/migration/noko-durable-local-plugin-config.md). One
-- owner's receipts are a list. Evidence names the owner it was read for and is
-- proven only when the adapter's fresh installation checks all held. Those
-- filesystem checks are native test evidence.

structure Receipt where
  kind : Nat
  release : Nat
  origin : Nat
  deriving DecidableEq, Repr

structure Evidence where
  owner : Nat
  proven : Bool
  release : Nat
  origin : Nat

def sameKey (kind release : Nat) (r : Receipt) : Bool :=
  r.kind == kind && r.release == release

def others (kind release : Nat) (store : List Receipt) : List Receipt :=
  store.filter (fun r => !sameKey kind release r)

def admitted (owner kind release : Nat) (ev : Evidence) (store : List Receipt) : Bool :=
  ev.proven && ev.owner == owner && ev.release == release &&
    store.all (fun r => !sameKey kind release r || r.origin == ev.origin)

def grant (owner kind release : Nat) (ev : Evidence) (store : List Receipt) : List Receipt :=
  if admitted owner kind release ev store then
    others kind release store ++ [⟨kind, release, ev.origin⟩]
  else store

def revoke (kind release : Nat) (store : List Receipt) : List Receipt :=
  if (store.filter (sameKey kind release)).length = 1 then others kind release store else store

theorem mem_others (kind release : Nat) (store : List Receipt) (r : Receipt)
    (h : sameKey kind release r = false) : r ∈ others kind release store ↔ r ∈ store := by
  simp only [others, List.mem_filter, h, Bool.not_false, and_true]

theorem refused_grant_unchanged (owner kind release : Nat) (ev : Evidence) (store : List Receipt)
    (h : admitted owner kind release ev store = false) :
    grant owner kind release ev store = store := by
  simp only [grant, h, Bool.false_eq_true, ite_false]

theorem inserted_requires_evidence (owner kind release : Nat) (ev : Evidence)
    (store : List Receipt) (r : Receipt)
    (hin : r ∈ grant owner kind release ev store) (hnew : r ∉ store) :
    ev.proven = true ∧ ev.owner = owner ∧ ev.release = release
      ∧ r = ⟨kind, release, ev.origin⟩ := by
  unfold grant at hin
  split at hin
  · rename_i h
    unfold admitted at h
    simp only [Bool.and_eq_true, beq_iff_eq] at h
    rcases List.mem_append.mp hin with hold | hlast
    · exact absurd (List.mem_filter.mp hold).1 hnew
    · exact ⟨h.1.1.1, h.1.1.2, h.1.2, List.mem_singleton.mp hlast⟩
  · exact absurd hin hnew

theorem grant_keeps_others (owner kind release : Nat) (ev : Evidence) (store : List Receipt)
    (r : Receipt) (h : sameKey kind release r = false) :
    r ∈ grant owner kind release ev store ↔ r ∈ store := by
  unfold grant
  split
  · constructor
    · intro hin
      rcases List.mem_append.mp hin with hold | hlast
      · exact (mem_others kind release store r h).mp hold
      · have e := List.mem_singleton.mp hlast
        subst e
        simp [sameKey] at h
    · intro hin
      exact List.mem_append.mpr (Or.inl ((mem_others kind release store r h).mpr hin))
  · exact Iff.rfl

theorem revoke_keeps_others (kind release : Nat) (store : List Receipt) (r : Receipt)
    (h : sameKey kind release r = false) : r ∈ revoke kind release store ↔ r ∈ store := by
  unfold revoke
  split
  · exact mem_others kind release store r h
  · exact Iff.rfl

theorem revoke_removes_key (kind release : Nat) (store : List Receipt) (r : Receipt)
    (hone : (store.filter (sameKey kind release)).length = 1)
    (hin : r ∈ revoke kind release store) : sameKey kind release r = false := by
  unfold revoke at hin
  split at hin
  · have h := (List.mem_filter.mp hin).2
    simpa only [Bool.not_eq_true'] using h
  · contradiction

example : grant 1 0 7 ⟨2, true, 7, 1⟩ [] = [] := by decide
example : grant 1 0 7 ⟨1, false, 7, 1⟩ [] = [] := by decide
example : grant 1 0 7 ⟨1, true, 7, 1⟩ [] = [⟨0, 7, 1⟩] := by decide
example : revoke 0 7 [⟨0, 7, 1⟩, ⟨1, 7, 1⟩] = [⟨1, 7, 1⟩] := by decide

example : merge ⟨[], none⟩ ⟨[], none⟩ = ⟨[], none⟩ := by decide
example : merge ⟨[1], some false⟩ ⟨[1, 2], some true⟩ = ⟨[1, 2], some false⟩ := by decide
example : merge ⟨[], some true⟩ ⟨[], some false⟩ = ⟨[], some false⟩ := by decide
example : authorized .project (.auto true) = false := by decide
example : stale ⟨false, 0, 0, 0⟩ ⟨false, 0, 0, 0⟩ = false := by decide

end PluginPolicy
