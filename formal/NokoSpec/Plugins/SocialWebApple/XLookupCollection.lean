namespace NokoSpec.Plugins.SocialWebApple.XLookupCollection

/-- The exact-ID collector's provider calls, with retries owned by the caller. -/
inductive ProviderCall where
  | accountMe
  | posts (ids : List String)
  deriving DecidableEq, Repr

inductive OwnerCheck where
  | verified
  | mismatch
  | unavailable
  deriving DecidableEq, Repr

/-- All static checks, including the response budget, precede either provider call.
`canLookup` accounts for cancellation or expiry after account verification. -/
def dispatches (admitted : Bool) (requested : List String)
    (owner : OwnerCheck) (canLookup : Bool) : List ProviderCall :=
  match admitted, requested, owner, canLookup with
  | false, _, _, _ | _, [], _, _ => []
  | true, first :: rest, .verified, true => [.accountMe, .posts (first :: rest)]
  | true, _ :: _, _, _ => [.accountMe]

theorem empty_does_not_dispatch (admitted : Bool) (owner : OwnerCheck) (ready : Bool) :
    dispatches admitted [] owner ready = [] := by
  cases admitted <;> rfl

theorem posts_requires_a_verified_owner (admitted : Bool) (requested ids : List String)
    (owner : OwnerCheck) (ready : Bool)
    (called : .posts ids ∈ dispatches admitted requested owner ready) :
    admitted = true ∧ requested ≠ [] ∧ owner = .verified ∧ ready = true ∧ ids = requested := by
  cases admitted <;> cases requested <;> cases owner <;> cases ready <;>
    simp_all [dispatches]

theorem at_most_two_provider_calls (admitted : Bool) (requested : List String)
    (owner : OwnerCheck) (ready : Bool) :
    (dispatches admitted requested owner ready).length ≤ 2 := by
  cases admitted <;> cases requested <;> cases owner <;> cases ready <;> simp [dispatches]

/-- `accepted` is the selected, validated response, after excluding bodies over budget. -/
def returnedIds (ids : List String) (limit : Nat) (accepted : List String) : List String :=
  (ids.take limit).filter fun id => accepted.contains id

def pendingIds (ids : List String) (limit : Nat) (accepted : List String) : List String :=
  let returned := returnedIds ids limit accepted
  ids.filter fun id => !returned.contains id

theorem returned_was_requested_and_accepted (ids accepted : List String) (limit : Nat)
    (id : String) (returned : id ∈ returnedIds ids limit accepted) :
    id ∈ ids.take limit ∧ id ∈ accepted := by
  simpa [returnedIds] using returned

theorem pending_and_returned_are_disjoint (ids accepted : List String) (limit : Nat)
    (id : String) (pending : id ∈ pendingIds ids limit accepted) :
    id ∉ returnedIds ids limit accepted := by
  simp [pendingIds] at pending
  exact pending.2

theorem missing_or_deferred_stays_pending (ids accepted : List String) (limit : Nat)
    (id : String) (input : id ∈ ids) (missing : id ∉ returnedIds ids limit accepted) :
    id ∈ pendingIds ids limit accepted := by
  simp [pendingIds, input, missing]

theorem unsuccessful_batch_keeps_all_ids (ids : List String) (limit : Nat) :
    pendingIds ids limit [] = ids := by
  simp [pendingIds, returnedIds]

#guard dispatches true ["101"] .mismatch true == [.accountMe]
#guard dispatches true ["101"] .verified true == [.accountMe, .posts ["101"]]
#guard pendingIds ["101", "102", "103"] 2 ["101", "103"] == ["102", "103"]

end NokoSpec.Plugins.SocialWebApple.XLookupCollection
