namespace TopicMemory

structure Head where
  selected : Nat
  revision : Nat
  deriving DecidableEq

inductive Origin where
  | user | correction | review
  deriving DecidableEq

structure Request where
  policy : Nat
  owner : Nat
  delivery : Nat
  origin : Origin
  action : Nat
  base : Head
  document : List Nat
  deriving DecidableEq

structure Receipt where
  request : Request
  result : Head
  deriving DecidableEq

inductive Decision where
  | denied | stale | conflict | replay (head : Head) | append (head : Head)
  deriving DecidableEq

def decide (live : Bool) (policy owner : Nat) (current : Head)
    (saved : Option Receipt) (input : Request) (selected : Nat)
    (before after : List Nat) : Decision :=
  if !live || policy != input.policy || owner != input.owner then .denied
  else match saved with
    | some prior => if prior.request = input then .replay prior.result else .conflict
    | none =>
      if current ≠ input.base then .stale
      else if input.origin = .review ∧ before ≠ after then .denied
      else .append ⟨selected, current.revision + 1⟩

theorem revoked_denies_even_receipt (policy owner : Nat) (h : Head)
    (r : Option Receipt) (i : Request) (next : Nat) (before after : List Nat) :
    decide false policy owner h r i next before after = .denied := by
  simp [decide]

theorem exact_delivery_replays_after_movement (i : Request) (r h : Head) (next : Nat)
    (before after : List Nat) :
    decide true i.policy i.owner h (some ⟨i, r⟩) i next before after = .replay r := by
  simp [decide, bne]

theorem changed_delivery_conflicts (i previous : Request) (r h : Head)
    (different : previous ≠ i) (next : Nat) (before after : List Nat) :
    decide true i.policy i.owner h (some ⟨previous, r⟩) i next before after = .conflict := by
  simp [decide, different, bne]

theorem reused_head_does_not_reuse_revision (i : Request) (h : Head)
    (different : h.revision ≠ i.base.revision) (next : Nat) (before after : List Nat) :
    decide true i.policy i.owner h none i next before after = .stale := by
  have hne : h ≠ i.base := fun same => different (congrArg Head.revision same)
  simp [decide, hne, bne]

theorem review_preserves_instructions (i : Request) (o : i.origin = .review)
    (different : before ≠ after) (next : Nat) :
    decide true i.policy i.owner i.base none i next before after = .denied := by
  simp [decide, o, different, bne]

theorem append_advances_once (i : Request) (before after : List Nat) (next : Nat)
    (instructions : i.origin = .review → before = after) :
    decide true i.policy i.owner i.base none i next before after =
      .append ⟨next, i.base.revision + 1⟩ := by
  have preserves : ¬ (i.origin = .review ∧ before ≠ after) :=
    fun ⟨review, different⟩ => different (instructions review)
  simp [decide, preserves, bne]

end TopicMemory
