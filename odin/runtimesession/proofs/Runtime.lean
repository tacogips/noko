-- Admission and projection obligations of `noko workflow serve --runtime`
-- (docs/migration/graphql-runtime.md, "Discovery and acceptance gate").
--
-- Scope: three pure decisions of the runtime host. (1) Admission holds only
-- when the principal, the query kind and the one root all match. (2) The
-- projection of a read either preserves exactly the three allowed values
-- (session id, revision, optional cause) or releases no data. (3) The wrapper's
-- dispatch guard allows a dispatch only with none before it and an idle read,
-- so the count after it is at most one. The links to production are the native
-- tests in odin/cmd/noko/runtime_server_darwin_test.odin (authorize, resolve and
-- project vectors) and odin/runtimesession/runtimesession_test.odin. No
-- `sorry`, no admits, no added axioms.

namespace RuntimeSession

/-- Admission: the exact principal, the query kind and the root field. -/
def admit (principal query root : Bool) : Bool := principal && query && root

theorem admit_exact :
    ∀ p q r : Bool, admit p q r = true → p = true ∧ q = true ∧ r = true := by
  decide

/-- Any single mismatch denies. -/
theorem admit_denies :
    ∀ p q r : Bool, (p = false ∨ q = false ∨ r = false) → admit p q r = false := by
  decide

/-- Projection of a read: the three allowed values, or nothing. -/
def project : Bool → Nat → Nat → Option Nat → Option (Nat × Nat × Option Nat)
  | true, id, rev, cause => some (id, rev, cause)
  | false, _, _, _ => none

theorem project_preserves :
    ∀ (ok : Bool) (id rev : Nat) (cause : Option Nat) (r : Nat × Nat × Option Nat),
      project ok id rev cause = some r → ok = true ∧ r = (id, rev, cause)
  | true, id, rev, cause, r, h => by
    have h' : some (id, rev, cause) = some r := h
    exact ⟨rfl, (Option.some.inj h').symm⟩
  | false, _, _, _, _, h => by cases h

/-- A failed read releases no data. -/
theorem project_none (id rev : Nat) (cause : Option Nat) :
    project false id rev cause = none := rfl

/-- The wrapper's dispatch guard: no earlier dispatch and an idle read. -/
def dispatchOk (dispatches : Nat) (idle : Bool) : Bool := dispatches == 0 && idle

theorem dispatch_bound (d : Nat) (idle : Bool) (h : dispatchOk d idle = true) :
    d + 1 ≤ 1 := by
  unfold dispatchOk at h
  simp at h
  obtain ⟨h0, _⟩ := h
  omega

end RuntimeSession
