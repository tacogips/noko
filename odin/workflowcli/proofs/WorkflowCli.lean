/-!
Admission model of the direct workflow commands. The guard order mirrors
`odin/workflowcli/decide.odin`.
-/
namespace WorkflowCli

inductive Scope where
  | auto | user | project
deriving DecidableEq

inductive Kind where
  | user | package
deriving DecidableEq

inductive PackageScope where
  | unknown | user | project
deriving DecidableEq

inductive Refusal where
  | admitted | removedFlag | forbidden | idMismatch | missing | ownership | staleRevision
deriving DecidableEq

structure Record where
  id : List Char
  present : Bool
  live : Bool
  ownAuthority : Bool
  kind : Kind
  packageScope : PackageScope
  root : String
  package : String
  userOwned : Bool
  claimed : Bool
  active : Bool
  revision : Nat
  description : Option (List Char)

structure Caller where
  read : Bool
  source : Bool
  author : Bool
  delete : Bool
  root : String

structure Filter where
  scope : Scope
  source : Option Kind
  package : Option String
  activation : Option Bool
  query : Option (List Char)
  description : Option (List Char)

def gate (ok : Bool) (refusal next : Refusal) : Refusal :=
  match ok with
  | true => next
  | false => refusal

theorem gate_admitted (ok : Bool) (refusal next : Refusal) (h : refusal ≠ .admitted) :
    gate ok refusal next = .admitted ↔ ok = true ∧ next = .admitted := by
  cases ok <;> simp [gate, h]

def removedFlags : List String :=
  ["--workflow-definition-dir", "--session-store", "--mutable", "--exclude-mutable"]

def screen (flags : List String) (lookup : Refusal) : Refusal :=
  gate (!flags.any (fun flag => decide (flag ∈ removedFlags))) .removedFlag lookup

theorem removed_flag_rejected (flags : List String) (flag : String) (lookup : Refusal)
    (known : flag ∈ removedFlags) (listed : flag ∈ flags) : screen flags lookup = .removedFlag := by
  have found : flags.any (fun item => decide (item ∈ removedFlags)) = true :=
    List.any_eq_true.mpr ⟨flag, listed, decide_eq_true known⟩
  unfold screen
  rw [found]
  rfl

def presentRecord (r : Record) : Bool :=
  r.present && r.live && r.ownAuthority

def isVisible (r : Record) (s : Scope) (c : Caller) : Bool :=
  presentRecord r &&
    match r.kind with
    | .user => decide (s = .auto)
    | .package =>
      match r.packageScope with
      | .user => decide (s = .auto ∨ s = .user)
      | .project => decide ((s = .auto ∨ s = .project) ∧ r.root ≠ "" ∧ r.root = c.root)
      | .unknown => false

theorem visibility_iff (r : Record) (s : Scope) (c : Caller) :
    isVisible r s c = true ↔
      (r.present = true ∧ r.live = true ∧ r.ownAuthority = true) ∧
      ((r.kind = .user ∧ s = .auto) ∨
       (r.kind = .package ∧ r.packageScope = .user ∧ (s = .auto ∨ s = .user)) ∨
       (r.kind = .package ∧ r.packageScope = .project ∧
          (s = .auto ∨ s = .project) ∧ r.root ≠ "" ∧ r.root = c.root)) := by
  unfold isVisible presentRecord
  cases r.kind <;> cases r.packageScope <;> simp [and_assoc]

def occurs : List Char → List Char → Bool
  | [], part => part.isEmpty
  | head :: rest, part => part.isPrefixOf (head :: rest) || occurs rest part

def lowered (text : List Char) : List Char :=
  text.map Char.toLower

def supplied {α : Type} (value : Option α) (holds : α → Bool) : Bool :=
  match value with
  | none => true
  | some v => holds v

def matchesListFilter (r : Record) (f : Filter) (c : Caller) : Bool :=
  c.read && supplied f.description (fun _ => c.source) && isVisible r f.scope c &&
  supplied f.source (fun k => decide (r.kind = k)) &&
  supplied f.package (fun p => decide (r.package = p)) &&
  supplied f.activation (fun b => decide (r.active = b)) &&
  supplied f.query (fun q => occurs (lowered r.id) (lowered q)) &&
  supplied f.description (fun d => supplied r.description (fun t => occurs t d) && r.description.isSome)

theorem list_filter_sound (r : Record) (f : Filter) (c : Caller) :
    matchesListFilter r f c = true ↔
      c.read = true ∧
      (∀ d, f.description = some d → c.source = true) ∧
      isVisible r f.scope c = true ∧
      (∀ k, f.source = some k → r.kind = k) ∧
      (∀ p, f.package = some p → r.package = p) ∧
      (∀ b, f.activation = some b → r.active = b) ∧
      (∀ q, f.query = some q → occurs (lowered r.id) (lowered q) = true) ∧
      (∀ d, f.description = some d → ∃ t, r.description = some t ∧ occurs t d = true) := by
  unfold matchesListFilter
  cases f.source <;> cases f.package <;> cases f.activation <;> cases f.query <;>
    cases f.description <;> cases r.description <;> simp [supplied, and_assoc]

def userMutable (r : Record) : Bool :=
  decide (r.kind = .user) && r.userOwned && !r.claimed

def fresh (expected : Option Nat) (revision : Nat) : Bool :=
  supplied expected (fun n => decide (n = revision))

def decideUpdate (r : Record) (expected : Option Nat) (authored target : String) (c : Caller) : Refusal :=
  gate (c.read && c.source && c.author) .forbidden
    (gate (decide (authored = target)) .idMismatch
      (gate (presentRecord r) .missing
        (gate (userMutable r) .ownership
          (gate (fresh expected r.revision) .staleRevision .admitted))))

theorem update_fence_and_ownership (r : Record) (expected : Option Nat) (authored target : String)
    (c : Caller) :
    decideUpdate r expected authored target c = .admitted ↔
      (c.read = true ∧ c.source = true ∧ c.author = true) ∧
      authored = target ∧
      (r.present = true ∧ r.live = true ∧ r.ownAuthority = true) ∧
      (r.kind = .user ∧ r.userOwned = true ∧ r.claimed = false) ∧
      (∀ n, expected = some n → n = r.revision) := by
  cases expected <;>
    simp [decideUpdate, gate_admitted, presentRecord, userMutable, fresh, supplied, and_assoc]

def decideDelete (r : Record) (c : Caller) : Refusal :=
  gate (c.read && c.delete) .forbidden
    (gate (presentRecord r) .missing
      (gate (userMutable r) .ownership .admitted))

theorem delete_ownership (r : Record) (c : Caller) :
    decideDelete r c = .admitted ↔
      (c.read = true ∧ c.delete = true) ∧
      (r.present = true ∧ r.live = true ∧ r.ownAuthority = true) ∧
      (r.kind = .user ∧ r.userOwned = true ∧ r.claimed = false) := by
  simp [decideDelete, gate_admitted, presentRecord, userMutable, and_assoc]

/- Checks in the guard order of production, admitted and refused. -/
def sample : Record :=
  { id := "Demo".toList, present := true, live := true, ownAuthority := true, kind := .user,
    packageScope := .unknown, root := "", package := "", userOwned := true, claimed := false,
    active := true, revision := 2, description := none }

def writer : Caller := { read := true, source := true, author := true, delete := true, root := "/p" }

def reader : Caller := { writer with source := false, author := false, delete := false }

#guard isVisible sample .auto writer
#guard !isVisible sample .user writer
#guard decideUpdate sample (some 2) "Demo" "Demo" writer == .admitted
#guard decideUpdate sample (some 1) "Demo" "Demo" writer == .staleRevision
#guard decideUpdate { sample with claimed := true } (some 1) "Demo" "Demo" writer == .ownership
#guard decideUpdate { sample with live := false } (some 1) "Demo" "Demo" writer == .missing
#guard decideUpdate { sample with live := false } none "other" "Demo" writer == .idMismatch
#guard decideUpdate { sample with live := false } none "other" "Demo" reader == .forbidden
#guard decideDelete sample writer == .admitted
#guard decideDelete sample reader == .forbidden
#guard screen ["--mutable"] .admitted == .removedFlag
#guard screen ["--scope"] .admitted == .admitted

end WorkflowCli
