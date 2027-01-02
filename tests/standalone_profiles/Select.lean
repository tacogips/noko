/-
  Standalone workflow provider selection.

  `select` is the pure decision of odin/flowrun/standalone.odin
  (standalone_select) over a finite list of operator offers and the node of
  every agent step of the effective plan. `Eligible` is the independent
  predicate. The theorems state that a route is selected exactly when one offer
  exists, agrees with every static fact and every agent node uses its node.
  Native tests establish paths, processes and lifetimes. This file covers the
  pure decision only.
-/
namespace SelectProof

inductive Route where
  | codex | agy | pi | cursor | kiro | openCode | muse
  deriving DecidableEq, Repr

-- The static facts are already reduced to booleans by the parser: every
-- required option present, the launcher equal to the profile, the model
-- accepted by the route's syntax rule and, for a protocol route, equal to the
-- grant model.
structure Offer where
  route : Route
  complete : Bool
  launcherOk : Bool
  modelOk : Bool
  node : Nat

def Eligible (nodes : List Nat) (o : Offer) : Prop :=
  o.complete = true ∧ o.launcherOk = true ∧ o.modelOk = true ∧ nodes ≠ [] ∧ ∀ n ∈ nodes, n = o.node

instance (nodes : List Nat) (o : Offer) : Decidable (Eligible nodes o) := by
  unfold Eligible
  infer_instance

def select (offers : List Offer) (nodes : List Nat) : Option Route :=
  match offers with
  | [o] => if Eligible nodes o then some o.route else none
  | _ => none

-- Exact selection: a route comes back iff exactly one offer exists and it is eligible.
theorem select_iff (offers : List Offer) (nodes : List Nat) (r : Route) :
    select offers nodes = some r ↔ ∃ o, offers = [o] ∧ o.route = r ∧ Eligible nodes o := by
  match offers with
  | [] => simp [select]
  | [o] =>
    by_cases h : Eligible nodes o
    · simp [select, h]
    · simp [select, h]
  | _ :: _ :: _ => simp [select]

-- Uniqueness: one decision, one route.
theorem select_unique (offers : List Offer) (nodes : List Nat) (r s : Route)
    (hr : select offers nodes = some r) (hs : select offers nodes = some s) : r = s := by
  rw [hr] at hs
  exact Option.some.inj hs

-- No offer, no grant.
theorem empty_denied (nodes : List Nat) : select [] nodes = none := by
  simp [select]

-- Two offers are never resolved by order: the first one does not win.
theorem conflict_denied (a b : Offer) (rest : List Offer) (nodes : List Nat) :
    select (a :: b :: rest) nodes = none := by
  simp [select]

-- A plan without an agent step selects nothing.
theorem no_agent_denied (o : Offer) : select [o] [] = none := by
  simp [select, Eligible]

-- A later step on another node denies, whatever else agrees.
theorem node_mismatch_denied (o : Offer) (nodes : List Nat) (n : Nat)
    (hn : n ∈ nodes) (hne : n ≠ o.node) : select [o] nodes = none := by
  by_cases h : Eligible nodes o
  · obtain ⟨_, _, _, _, hall⟩ := h
    exact absurd (hall n hn) hne
  · simp [select, h]

-- Each static fact is necessary.
theorem incomplete_denied (o : Offer) (nodes : List Nat) (h : o.complete = false) :
    select [o] nodes = none := by
  have hn : ¬ Eligible nodes o := by
    intro he
    obtain ⟨hc, _, _, _, _⟩ := he
    rw [h] at hc
    simp at hc
  simp [select, hn]

theorem launcher_mismatch_denied (o : Offer) (nodes : List Nat) (h : o.launcherOk = false) :
    select [o] nodes = none := by
  have hn : ¬ Eligible nodes o := by
    intro he
    obtain ⟨_, hc, _, _, _⟩ := he
    rw [h] at hc
    simp at hc
  simp [select, hn]

theorem model_mismatch_denied (o : Offer) (nodes : List Nat) (h : o.modelOk = false) :
    select [o] nodes = none := by
  have hn : ¬ Eligible nodes o := by
    intro he
    obtain ⟨_, _, hc, _, _⟩ := he
    rw [h] at hc
    simp at hc
  simp [select, hn]

-- A selected offer covers every agent step, so each dispatch has the bound node.
theorem selected_covers_plan (o : Offer) (nodes : List Nat) (r : Route)
    (h : select [o] nodes = some r) : ∀ n ∈ nodes, n = o.node := by
  obtain ⟨o', ho, _, hel⟩ := (select_iff [o] nodes r).mp h
  have hoo : o = o' := by simpa using ho
  subst hoo
  obtain ⟨_, _, _, _, hall⟩ := hel
  exact hall

-- The selected route is the offered route, never another.
theorem selected_route (o : Offer) (nodes : List Nat) (r : Route)
    (h : select [o] nodes = some r) : r = o.route := by
  obtain ⟨o', ho, hr, _⟩ := (select_iff [o] nodes r).mp h
  have hoo : o = o' := by simpa using ho
  subst hoo
  exact hr.symm

end SelectProof
