/- The native key uses a 12-bit row. Create admits just row zero, with a
   representable nonzero profile stamp. The queue copies the bounded value and
   length together. The catalog below abstracts the order-preserving insertion
   as append; membership and identity do not depend on presentation order. -/

def createKey (stamp : Nat) : Nat := stamp * 4096

theorem canonical_create_key (key stamp : Nat)
    (live : 0 < stamp ∧ stamp < 2^44) (canonical : key = createKey stamp) :
    key / 4096 = stamp ∧ key % 4096 = 0 ∧ 0 < key ∧ key < 2^56 := by
  unfold createKey at canonical
  simp only [Nat.reducePow] at live ⊢
  omega

def encode (bytes : List UInt8) : List UInt8 × Nat :=
  (bytes ++ List.replicate (32 - bytes.length) 0, bytes.length)

def decode (value : List UInt8 × Nat) : Option (List UInt8) :=
  if 0 < value.2 ∧ value.2 ≤ 32 then some (value.1.take value.2) else none

theorem queued_bytes_round_trip (bytes : List UInt8)
    (valid : 0 < bytes.length ∧ bytes.length ≤ 32) :
    decode (encode bytes) = some bytes := by
  simp [decode, encode, valid]

structure ProfileCatalog where
  revision : Nat
  active : List UInt8
  members : List (List UInt8 × Nat)

def fencedCreate (old : ProfileCatalog) (revision : Nat) (active name : List UInt8)
    (generation : Nat) : Option ProfileCatalog :=
  if revision = old.revision ∧ active = old.active then
    some ⟨old.revision + 1, old.active, old.members ++ [(name, generation)]⟩
  else none

-- The locked storage operation supplies exclusive fences, name absence and
-- a fresh nonzero generation. This theorem describes the published result.
theorem fenced_create_preserves (old next : ProfileCatalog) (revision : Nat)
    (active name : List UInt8) (generation : Nat)
    (newName : ∀ entry ∈ old.members, entry.1 ≠ name)
    (fresh : generation ≠ 0 ∧ ∀ entry ∈ old.members, entry.2 ≠ generation)
    (committed : fencedCreate old revision active name generation = some next) :
    next.revision = old.revision + 1 ∧ next.active = old.active ∧
    next.members.length = old.members.length + 1 ∧
    (∀ entry, entry ∈ next.members ↔ entry ∈ old.members ∨ entry = (name, generation)) ∧
    (∀ entry ∈ next.members, entry.1 = name → entry.2 = generation) ∧
    (∀ entry ∈ next.members, entry.2 = generation → entry.1 = name) ∧ generation ≠ 0 := by
  unfold fencedCreate at committed
  split at committed
  · injection committed with same
    subst next
    simp only [List.length_append, List.length_cons, List.length_nil, Nat.zero_add,
      List.mem_append, List.mem_singleton, true_and]
    refine ⟨fun _ => True.intro, ?_, ?_, fresh.1⟩
    · intro entry member named
      rcases member with oldMember | added
      · exact False.elim (newName entry oldMember named)
      · rw [added]
    · intro entry member generated
      rcases member with oldMember | added
      · exact False.elim (fresh.2 entry oldMember generated)
      · rw [added]
  · cases committed

theorem failed_fence_has_no_insertion (old : ProfileCatalog) (revision : Nat)
    (active name : List UInt8) (generation : Nat)
    (stale : revision ≠ old.revision ∨ active ≠ old.active) :
    fencedCreate old revision active name generation = none := by
  rcases stale with different | different
  · simp [fencedCreate, different]
  · simp [fencedCreate, different]
