namespace HomeAssistant

inductive Operation where
  | state | states | config | service
  deriving DecidableEq

structure Binding where
  snapshot : Nat
  revision : Nat
  instanceId : Nat
  policy : Nat
  deriving DecidableEq

structure Authority where
  selected : Binding
  current : Binding
  owner : Bool
  ticket : Bool
  inBudget : Bool
  revoked : Bool
  config : Bool
  entities : List Nat
  services : List Nat

def live (a : Authority) : Prop :=
  a.selected = a.current ∧ a.owner = true ∧ a.ticket = true ∧
    a.inBudget = true ∧ a.revoked = false

def authorized (a : Authority) (op : Operation) (service : Nat) (ids : List Nat) : Prop :=
  live a ∧ match op with
  | .state => ids.length = 1 ∧ ∀ id ∈ ids, id ∈ a.entities
  | .states => ∀ id ∈ ids, id ∈ a.entities
  | .config => a.config = true
  | .service => service ∈ a.services ∧ ids ≠ [] ∧ ∀ id ∈ ids, id ∈ a.entities

theorem no_service_without_membership (a : Authority) (service : Nat) (ids : List Nat)
    (missing : service ∉ a.services) : ¬ authorized a .service service ids := by
  intro permitted
  exact missing permitted.2.1

theorem no_service_with_unlisted_entity (a : Authority) (service id : Nat) (ids : List Nat)
    (requested : id ∈ ids) (missing : id ∉ a.entities) : ¬ authorized a .service service ids := by
  intro permitted
  exact missing (permitted.2.2.2 id requested)

theorem no_config_without_explicit_permission (a : Authority) (ids : List Nat) (service : Nat)
    (missing : a.config = false) : ¬ authorized a .config service ids := by
  intro permitted
  simp [authorized, missing] at permitted

theorem changed_binding_refuses (a : Authority) (op : Operation) (service : Nat) (ids : List Nat)
    (changed : a.current ≠ a.selected) : ¬ authorized a op service ids := by
  intro permitted
  exact changed permitted.1.1.symm

inductive Receipt where
  | fresh | started | confirmed | lost
  deriving DecidableEq

def canPost (r : Receipt) : Prop := r = .fresh

def reopen (r : Receipt) : Receipt :=
  match r with
  | .started => .lost
  | other => other

theorem consumed_start_not_replayed (r : Receipt) (consumed : r ≠ .fresh) :
    ¬ canPost (reopen r) := by
  cases r <;> simp_all [canPost, reopen]

theorem bound_publication (used written limit : Nat) (existsRoom : written ≤ limit - used)
    (fits : used ≤ limit) : used + written ≤ limit := by omega

end HomeAssistant
