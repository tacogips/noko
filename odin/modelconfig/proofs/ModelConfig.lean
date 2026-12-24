-- The pure transitions of `odin/modelconfig` (apply_listing, apply_user and
-- resolve), see docs/migration/noko-model-discovery.md section 10.
--
-- Models are abstract values and `ok` stands for the route syntax rule. File,
-- network and driver behavior are native test evidence, not proof.

namespace ModelConfig

def maxRevision : Nat := 9223372036854775807

structure Entry where
  user : Option Nat
  fetched : Option Nat
  previous : Option Nat
  source : Bool
  models : List Nat

structure Config where
  revision : Nat
  routes : Nat → Entry

structure Listing where
  declared : Option Nat
  models : List Nat

inductive Origin where
  | explicit
  | user
  | fetched
  | none
  deriving DecidableEq, Repr

def resolve (c : Config) (r : Nat) (explicit : Option Nat) : Option Nat × Origin :=
  match explicit, (c.routes r).user, (c.routes r).fetched with
  | some m, _, _ => (some m, Origin.explicit)
  | Option.none, some m, _ => (some m, Origin.user)
  | Option.none, Option.none, some m => (some m, Origin.fetched)
  | Option.none, Option.none, Option.none => (Option.none, Origin.none)

def nextPrevious (old : Entry) (declared : Option Nat) : Option Nat :=
  if declared ≠ old.fetched ∧ old.fetched ≠ Option.none then old.fetched else old.previous

def fresh (old : Entry) (l : Listing) : Entry :=
  { user := old.user, fetched := l.declared, previous := nextPrevious old l.declared,
    source := true, models := l.models }

def set (c : Config) (r : Nat) (e : Entry) : Config :=
  { revision := c.revision + 1, routes := fun q => if q = r then e else c.routes q }

def defaultListed (ok : Nat → Bool) (l : Listing) : Bool :=
  match l.declared with
  | Option.none => true
  | some d => ok d && l.models.contains d

def admits (ok : Nat → Bool) (c : Config) (l : Listing) : Bool :=
  !l.models.isEmpty && defaultListed ok l && decide (c.revision < maxRevision)

def applyListing (ok : Nat → Bool) (c : Config) (r : Nat) (l : Listing) : Config × Bool :=
  if admits ok c l then (set c r (fresh (c.routes r) l), true) else (c, false)

def applyUser (ok : Nat → Bool) (c : Config) (r : Nat) (m : Option Nat) : Config × Bool :=
  if (m.all ok) && decide (c.revision < maxRevision) then
    (set c r { c.routes r with user := m }, true)
  else (c, false)

-- Invariant 3: explicit, then user, then fetched, then none.
theorem resolve_explicit (c : Config) (r m : Nat) :
    resolve c r (some m) = (some m, Origin.explicit) := by
  simp [resolve]

theorem resolve_user (c : Config) (r m : Nat) (h : (c.routes r).user = some m) :
    resolve c r Option.none = (some m, Origin.user) := by
  simp [resolve, h]

theorem resolve_fetched (c : Config) (r m : Nat)
    (hu : (c.routes r).user = Option.none) (hf : (c.routes r).fetched = some m) :
    resolve c r Option.none = (some m, Origin.fetched) := by
  simp [resolve, hu, hf]

theorem resolve_none (c : Config) (r : Nat)
    (hu : (c.routes r).user = Option.none) (hf : (c.routes r).fetched = Option.none) :
    resolve c r Option.none = (Option.none, Origin.none) := by
  simp [resolve, hu, hf]

-- A refusal returns the same config.
theorem listing_refusal (ok : Nat → Bool) (c : Config) (r : Nat) (l : Listing)
    (h : (applyListing ok c r l).2 = false) : (applyListing ok c r l).1 = c := by
  unfold applyListing at h ⊢
  split at h
  · simp at h
  · rename_i hn
    simp [hn]

theorem user_refusal (ok : Nat → Bool) (c : Config) (r : Nat) (m : Option Nat)
    (h : (applyUser ok c r m).2 = false) : (applyUser ok c r m).1 = c := by
  unfold applyUser at h ⊢
  split at h
  · simp at h
  · rename_i hn
    simp [hn]

-- Invariant 2: a refresh changes no user value and no other route.
theorem listing_keeps_user (ok : Nat → Bool) (c : Config) (r q : Nat) (l : Listing) :
    ((applyListing ok c r l).1.routes q).user = (c.routes q).user := by
  unfold applyListing
  split
  · by_cases h : q = r
    · simp [set, fresh, h]
    · simp [set, h]
  · rfl

theorem listing_keeps_other_routes (ok : Nat → Bool) (c : Config) (r q : Nat) (l : Listing)
    (h : q ≠ r) : (applyListing ok c r l).1.routes q = c.routes q := by
  unfold applyListing
  split
  · simp [set, h]
  · rfl

-- Invariant 5: exactly one revision per accepted change, never past the bound.
theorem listing_revision (ok : Nat → Bool) (c : Config) (r : Nat) (l : Listing)
    (h : (applyListing ok c r l).2 = true) :
    (applyListing ok c r l).1.revision = c.revision + 1 ∧
      (applyListing ok c r l).1.revision ≤ maxRevision := by
  unfold applyListing at h ⊢
  split at h
  · rename_i ha
    have hr : c.revision < maxRevision := by
      simp [admits] at ha
      exact ha.2
    simp only [ha, ↓reduceIte, set]
    exact ⟨trivial, by omega⟩
  · simp at h

theorem user_revision (ok : Nat → Bool) (c : Config) (r : Nat) (m : Option Nat)
    (h : (applyUser ok c r m).2 = true) :
    (applyUser ok c r m).1.revision = c.revision + 1 ∧
      (applyUser ok c r m).1.revision ≤ maxRevision := by
  unfold applyUser at h ⊢
  split at h
  · rename_i ha
    have hr : c.revision < maxRevision := by
      simp at ha
      exact ha.2
    simp only [ha, ↓reduceIte, set]
    exact ⟨trivial, by omega⟩
  · simp at h

-- Invariant 4: an accepted default is one the listing holds and the route takes.
theorem accepted_default_listed (ok : Nat → Bool) (c : Config) (r d : Nat) (l : Listing)
    (h : (applyListing ok c r l).2 = true) (hd : l.declared = some d) :
    ((applyListing ok c r l).1.routes r).fetched = some d ∧
      d ∈ ((applyListing ok c r l).1.routes r).models ∧ ok d = true := by
  unfold applyListing at h ⊢
  split at h
  · rename_i ha
    have hm : ok d = true ∧ d ∈ l.models := by
      simp [admits, defaultListed, hd] at ha
      exact ha.1.2
    simp [ha, set, fresh, hd, hm.1, hm.2]
  · simp at h

-- `previous` changes only when the fetched default does.
theorem previous_only_with_default (ok : Nat → Bool) (c : Config) (r : Nat) (l : Listing)
    (h : ((applyListing ok c r l).1.routes r).fetched = (c.routes r).fetched) :
    ((applyListing ok c r l).1.routes r).previous = (c.routes r).previous := by
  unfold applyListing at h ⊢
  split
  · rename_i ha
    simp [ha, set, fresh] at h
    simp [set, fresh, nextPrevious, h]
  · rfl

end ModelConfig
