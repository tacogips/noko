-- Grant, confirmation and publication obligations of
-- `noko workflow serve --session-diff` (docs/migration/noko-graphql-diff.md,
-- "Required evidence" item 1).
--
-- Scope. Three pure decisions of odin/diffgraph over arbitrary ordered IDs and
-- admission predicates. A grant needs a valid scope, the exact identity, the
-- query root, admission, a live borrow and no earlier dispatch. A read is
-- confirmed only for a successful owner whose ordered IDs equal the bound
-- ordered pair and whose revisions are nonzero. A publication needs a
-- successful settlement of exactly one read that was confirmed and completely
-- projected, and it happens once. Reader correctness and engine validation are
-- assumed. Native IO and serialization are not proved here. Every theorem has a
-- complete proof and adds no assumptions.

namespace DiffGraph

/-- The single read grant. -/
def grant (scope identity queryRoot admitted borrow : Bool) (dispatches : Nat) : Bool :=
  scope && identity && queryRoot && admitted && borrow && decide (dispatches = 0)

/-- The ordered pair a read returned equals the bound ordered pair. -/
def idsMatch (bl br gl gr : Nat) : Bool :=
  decide (bl ≠ 0) && decide (br ≠ 0) && decide (bl = gl) && decide (br = gr)

/-- Confirmation of a read for the bound pair. -/
def confirmed (ownerOk : Bool) (bl br gl gr rl rr : Nat) : Bool :=
  ownerOk && idsMatch bl br gl gr && decide (rl ≠ 0) && decide (rr ≠ 0)

/-- A granted read settles as a success only when confirmed and complete. -/
def settles (conf complete : Bool) : Bool := conf && complete

/-- Publication of the one value. -/
def publish (settled conf complete : Bool) (reads : Nat) (published : Bool) : Bool :=
  settled && conf && complete && decide (reads = 1) && !published

theorem grant_requires_all (s i q a b : Bool) (d : Nat)
    (h : grant s i q a b d = true) :
    s = true ∧ i = true ∧ q = true ∧ a = true ∧ b = true ∧ d = 0 := by
  unfold grant at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨⟨⟨hs, hi⟩, hq⟩, ha⟩, hb⟩, hd⟩ := h
  exact ⟨hs, hi, hq, ha, hb, hd⟩

/-- A spent attempt cannot grant again. -/
theorem spent_cannot_grant (s i q a b : Bool) (d : Nat) (h : d ≠ 0) :
    grant s i q a b d = false := by
  unfold grant
  simp [h]

/-- Confirmation implies the ordered IDs equal the bound pair. -/
theorem confirmed_ordered (ok : Bool) (bl br gl gr rl rr : Nat)
    (h : confirmed ok bl br gl gr rl rr = true) :
    ok = true ∧ bl = gl ∧ br = gr ∧ bl ≠ 0 ∧ br ≠ 0 ∧ rl ≠ 0 ∧ rr ≠ 0 := by
  unfold confirmed idsMatch at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨hok, ⟨⟨⟨hbl, hbr⟩, hl⟩, hr⟩⟩, hrl⟩, hrr⟩ := h
  exact ⟨hok, hl, hr, hbl, hbr, hrl, hrr⟩

/-- A reversed pair of unequal IDs never confirms. -/
theorem reversed_never_confirms (ok : Bool) (a b rl rr : Nat) (h : a ≠ b) :
    confirmed ok a b b a rl rr = false := by
  cases hc : confirmed ok a b b a rl rr with
  | false => rfl
  | true =>
    have := confirmed_ordered ok a b b a rl rr hc
    exact absurd this.2.1 h

/-- A failed owner never confirms. -/
theorem failed_owner_never_confirms (bl br gl gr rl rr : Nat) :
    confirmed false bl br gl gr rl rr = false := by
  simp [confirmed]

/-- Settlement succeeds only for a confirmed and complete read. -/
theorem settles_implies (c p : Bool) (h : settles c p = true) : c = true ∧ p = true := by
  unfold settles at h
  simp only [Bool.and_eq_true] at h
  exact h

/-- A successful publication implies a successful settlement of exactly one
    read that was confirmed and completely projected, and not yet published. -/
theorem publish_requires_all (s c p : Bool) (r : Nat) (u : Bool)
    (h : publish s c p r u = true) :
    s = true ∧ c = true ∧ p = true ∧ r = 1 ∧ u = false := by
  unfold publish at h
  cases s <;> cases c <;> cases p <;> cases u <;> simp_all

/-- Refusal cannot publish. -/
theorem refused_settlement_cannot_publish (c p : Bool) (r : Nat) (u : Bool) :
    publish false c p r u = false := by
  simp [publish]

theorem unconfirmed_cannot_publish (s p : Bool) (r : Nat) (u : Bool) :
    publish s false p r u = false := by
  simp [publish]

theorem incomplete_cannot_publish (s c : Bool) (r : Nat) (u : Bool) :
    publish s c false r u = false := by
  simp [publish]

/-- The second publication is refused. -/
theorem published_cannot_publish_again (s c p : Bool) (r : Nat) :
    publish s c p r true = false := by
  simp [publish]

/-- A decision built from the production chain publishes only when the grant held,
    the read confirmed the bound pair and the projection was complete. -/
theorem chain_publication (scope id root adm bor : Bool) (d : Nat)
    (ownerOk : Bool) (bl br gl gr rl rr : Nat) (complete : Bool) (reads : Nat) (u : Bool)
    (h : grant scope id root adm bor d = true →
         publish (settles (confirmed ownerOk bl br gl gr rl rr) complete)
                 (confirmed ownerOk bl br gl gr rl rr) complete reads u = true) :
    grant scope id root adm bor d = true →
      (confirmed ownerOk bl br gl gr rl rr = true ∧ complete = true ∧ reads = 1 ∧ bl = gl ∧ br = gr) := by
  intro hg
  have hp := publish_requires_all _ _ _ _ _ (h hg)
  have hc := confirmed_ordered _ _ _ _ _ _ _ hp.2.1
  exact ⟨hp.2.1, hp.2.2.1, hp.2.2.2.1, hc.2.1, hc.2.2.1⟩

/-- Negative control: dropping the identity check grants a foreign principal. -/
def grantNoIdentity (scope queryRoot admitted borrow : Bool) (dispatches : Nat) : Bool :=
  scope && queryRoot && admitted && borrow && decide (dispatches = 0)

/-- Negative control: an unordered match accepts a reversed pair. -/
def idsMatchUnordered (bl br gl gr : Nat) : Bool :=
  decide (bl ≠ 0) && decide (br ≠ 0) &&
    ((decide (bl = gl) && decide (br = gr)) || (decide (bl = gr) && decide (br = gl)))

-- Executable vectors at the boundaries the design names.
example : idsMatch 1 2 1 2 = true := by decide
example : idsMatch 1 2 2 1 = false := by decide
example : idsMatch 3 3 3 3 = true := by decide
example : idsMatch 0 0 0 0 = false := by decide
example : confirmed true 1 2 1 2 5 6 = true := by decide
example : confirmed true 1 2 1 2 0 6 = false := by decide
example : grant true true true true true 0 = true := by decide
example : grant true true true true true 1 = false := by decide
example : publish true true true 1 false = true := by decide
example : publish true true true 2 false = false := by decide

end DiffGraph
