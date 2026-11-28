import NokoSpec.Common.ListLemmas

namespace NokoSpec.Protocol.GatewayKitTier

inductive OpKind where
  | query | mutation | command
  deriving DecidableEq, BEq
abbrev OpKey := OpKind × String

structure CrateSpec where
  name : String
  transitiveDeps : List String
  forbiddenCrates : List String

def isIsolated (spec : CrateSpec) : Prop :=
  ∀ c ∈ spec.forbiddenCrates, c ∉ spec.transitiveDeps

inductive Tier where
  | reader | writer | admin

def tierForbidden : Tier → List String
  | .reader => ["write", "admin"]
  | .writer => ["admin"]
  | .admin => []

theorem compile_time_isolation (spec : CrateSpec) (h : isIsolated spec)
    (c : String) (hc : c ∈ spec.forbiddenCrates) : c ∉ spec.transitiveDeps := h c hc

theorem linear_tier_isolation (spec : CrateSpec) (h : isIsolated spec)
    (reader : spec.forbiddenCrates = tierForbidden .reader) :
    "write" ∉ spec.transitiveDeps ∧ "admin" ∉ spec.transitiveDeps := by
  constructor <;> apply h <;> simp [reader, tierForbidden]

theorem writer_tier_isolation (spec : CrateSpec) (h : isIsolated spec)
    (writer : spec.forbiddenCrates = tierForbidden .writer) :
    "admin" ∉ spec.transitiveDeps := by
  apply h
  simp [writer, tierForbidden]

structure Catalog where
  operations : List OpKey
  isReadOnly : Bool

structure RuntimeConfig where
  fullCatalog : Catalog
  authorizedCatalog : Catalog
  resolvers : List OpKey

inductive ExecOutcome where
  | ok (invoked : List OpKey) (exitCode : Nat)
  | capabilityDenied (denied invoked : List OpKey) (data : Option String) (exitCode : Nat)
  | missingResolver (missing : OpKey)
  deriving DecidableEq

noncomputable def isAuthorized (cfg : RuntimeConfig) (op : OpKey) : Bool :=
  by
    classical
    exact decide (op ∈ cfg.authorizedCatalog.operations)

noncomputable def execute (cfg : RuntimeConfig) (roots : List OpKey) : ExecOutcome :=
  by
  classical
  let denied := roots.filter (fun op => !isAuthorized cfg op)
  exact if denied ≠ [] then .capabilityDenied denied [] none 1
  else match roots.find? (fun op => !(decide (op ∈ cfg.resolvers))) with
    | some op => .missingResolver op
    | none => .ok roots 0

def printedSchema (cfg : RuntimeConfig) : List OpKey := cfg.authorizedCatalog.operations

theorem kind_scoped_authorization (cfg : RuntimeConfig) (name : String)
    (h : cfg.authorizedCatalog.operations = [(.query, name)]) :
    isAuthorized cfg (.query, name) = true ∧ isAuthorized cfg (.mutation, name) = false := by
  simp [isAuthorized, h]

theorem all_or_nothing_pre_exec_denial (cfg : RuntimeConfig) (roots : List OpKey)
    (op : OpKey) (hr : op ∈ roots) (ha : op ∉ cfg.authorizedCatalog.operations) :
    ∃ denied, execute cfg roots = .capabilityDenied denied [] none 1 := by
  have hd : roots.filter (fun x => !isAuthorized cfg x) ≠ [] := by
    intro he
    have hm : op ∈ roots.filter (fun x => !isAuthorized cfg x) := by
      simp [hr, isAuthorized, ha]
    rw [he] at hm
    simp at hm
  exact ⟨roots.filter (fun x => !isAuthorized cfg x), by simp [execute, hd]⟩

theorem no_unauthorized_execution (cfg : RuntimeConfig) (roots invoked : List OpKey)
    (code : Nat) (h : execute cfg roots = .ok invoked code) :
    ∀ op ∈ invoked, op ∈ cfg.authorizedCatalog.operations := by
  simp only [execute] at h
  split at h
  · contradiction
  · rename_i hd
    split at h
    · contradiction
    · cases h
      intro op ho
      apply Classical.byContradiction
      intro ha
      have hm : op ∈ roots.filter (fun x => !isAuthorized cfg x) := by
        simp [ho, isAuthorized, ha]
      have he : roots.filter (fun x => !isAuthorized cfg x) = [] := by simpa using hd
      rw [he] at hm
      simp at hm

theorem authorized_resolver_completeness (cfg : RuntimeConfig) (roots : List OpKey)
    (complete : ∀ op ∈ cfg.authorizedCatalog.operations, op ∈ cfg.resolvers)
    (missing : OpKey) : execute cfg roots ≠ .missingResolver missing := by
  simp only [execute]
  split
  · simp
  · rename_i hd
    split
    · rename_i op hf
      have hm := List.find?_some hf
      have ha : op ∈ cfg.authorizedCatalog.operations := by
        apply Classical.byContradiction
        intro hn
        have hi : op ∈ roots.filter (fun x => !isAuthorized cfg x) := by
          simp [List.mem_of_find?_eq_some hf, isAuthorized, hn]
        have he : roots.filter (fun x => !isAuthorized cfg x) = [] := by simpa using hd
        rw [he] at hi
        simp at hi
      have := complete op ha
      simp [this] at hm
    · simp

theorem schema_no_capability_leak (cfg : RuntimeConfig) (op : OpKey)
    (h : op ∈ printedSchema cfg) : op ∈ cfg.authorizedCatalog.operations := h

def readOnlyWellFormed (catalog : Catalog) (destructive : OpKey → Prop) : Prop :=
  catalog.isReadOnly = true → ∀ op ∈ catalog.operations, op.1 ≠ .mutation ∧ ¬ destructive op

theorem readonly_tier_forbids_mutations (catalog : Catalog) (destructive : OpKey → Prop)
    (wellFormed : readOnlyWellFormed catalog destructive) (readonly : catalog.isReadOnly = true)
    (op : OpKey) (member : op ∈ catalog.operations) :
    op.1 ≠ .mutation ∧ ¬ destructive op := wellFormed readonly op member

end NokoSpec.Protocol.GatewayKitTier
