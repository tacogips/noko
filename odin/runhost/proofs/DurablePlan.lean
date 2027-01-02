-- Dispatch gate for durable file plans (docs/migration/noko-durable-plan.md,
-- "Proof and integration gates").
--
-- Scope:
--   1. `Enabled` is the decision for a new binding. A dispatch is enabled
--      only when admission succeeded, the policy is supported, the
--      projection is valid, authority is fresh, the owner is live, both
--      pinned digests equal the compiler digests, budget remains and the
--      deadline has not passed.
--   2. Enabled implies each of those facts.
--   3. Changing either digest alone, on either side of the comparison,
--      disables a dispatch that was enabled. Each other fact also disables
--      it alone.
--   4. A small world model shows that a changed FILE cannot change the
--      decision, a mismatched frozen source or missing pin never launches
--      and a denied create leaves writes and launches unchanged.
--   5. Directed witnesses by `decide` keep the statements nonvacuous.
--
-- Digests are plain data. Equality is checked on the short records below.
-- Out of scope: SHA-256 collision resistance, filesystem behavior and
-- native memory safety. Those have native and process tests. There are no
-- axioms, admits or placeholders in this file.

namespace DurablePlan

/-- Short record standing for the two pinned digests. -/
structure Digest where
  rev : Nat
  inst : Nat
deriving DecidableEq

theorem digest_ext {a b : Digest} (h1 : a.rev = b.rev) (h2 : a.inst = b.inst) : a = b := by
  cases a with
  | mk r1 i1 =>
    cases b with
    | mk r2 i2 =>
      have e1 : r1 = r2 := h1
      have e2 : i1 = i2 := h2
      subst e1
      subst e2
      rfl

/-- One dispatch decision input. `pin` is the committed pair and `live`
    is the pair the compiler produced from the frozen private source. -/
structure Req where
  admitted : Bool
  supported : Bool
  projected : Bool
  fresh : Bool
  owner : Bool
  pin : Digest
  live : Digest
  used : Nat
  limit : Nat
  now : Nat
  deadline : Nat

def Enabled (r : Req) : Prop :=
  r.admitted = true ∧ r.supported = true ∧ r.projected = true ∧
  r.fresh = true ∧ r.owner = true ∧
  r.pin.rev = r.live.rev ∧ r.pin.inst = r.live.inst ∧
  r.used < r.limit ∧ r.now < r.deadline

instance (r : Req) : Decidable (Enabled r) :=
  inferInstanceAs (Decidable (
    r.admitted = true ∧ r.supported = true ∧ r.projected = true ∧
    r.fresh = true ∧ r.owner = true ∧
    r.pin.rev = r.live.rev ∧ r.pin.inst = r.live.inst ∧
    r.used < r.limit ∧ r.now < r.deadline))

/-! ## Enabled implies every required fact -/

theorem enabled_admitted {r : Req} (h : Enabled r) : r.admitted = true := h.1

theorem enabled_supported {r : Req} (h : Enabled r) : r.supported = true := h.2.1

theorem enabled_projected {r : Req} (h : Enabled r) : r.projected = true := h.2.2.1

theorem enabled_fresh {r : Req} (h : Enabled r) : r.fresh = true := h.2.2.2.1

theorem enabled_owner {r : Req} (h : Enabled r) : r.owner = true := h.2.2.2.2.1

theorem enabled_digests {r : Req} (h : Enabled r) : r.pin = r.live :=
  digest_ext h.2.2.2.2.2.1 h.2.2.2.2.2.2.1

theorem enabled_budget {r : Req} (h : Enabled r) : r.used < r.limit :=
  h.2.2.2.2.2.2.2.1

theorem enabled_deadline {r : Req} (h : Enabled r) : r.now < r.deadline :=
  h.2.2.2.2.2.2.2.2

/-- The whole conjunction in one statement. -/
theorem enabled_implies_all {r : Req} (h : Enabled r) :
    r.admitted = true ∧ r.supported = true ∧ r.projected = true ∧
    r.fresh = true ∧ r.owner = true ∧ r.pin = r.live ∧
    r.used < r.limit ∧ r.now < r.deadline :=
  ⟨enabled_admitted h, enabled_supported h, enabled_projected h,
   enabled_fresh h, enabled_owner h, enabled_digests h,
   enabled_budget h, enabled_deadline h⟩

/-! ## Each fact alone disables -/

theorem not_enabled_admitted {r : Req} (hn : r.admitted = false) : ¬ Enabled r := by
  intro h
  exact absurd (hn.symm.trans (enabled_admitted h)) (by decide)

theorem not_enabled_supported {r : Req} (hn : r.supported = false) : ¬ Enabled r := by
  intro h
  exact absurd (hn.symm.trans (enabled_supported h)) (by decide)

theorem not_enabled_projected {r : Req} (hn : r.projected = false) : ¬ Enabled r := by
  intro h
  exact absurd (hn.symm.trans (enabled_projected h)) (by decide)

theorem not_enabled_fresh {r : Req} (hn : r.fresh = false) : ¬ Enabled r := by
  intro h
  exact absurd (hn.symm.trans (enabled_fresh h)) (by decide)

theorem not_enabled_owner {r : Req} (hn : r.owner = false) : ¬ Enabled r := by
  intro h
  exact absurd (hn.symm.trans (enabled_owner h)) (by decide)

theorem not_enabled_budget {r : Req} (hn : r.limit ≤ r.used) : ¬ Enabled r := by
  intro h
  exact absurd (enabled_budget h) (Nat.not_lt.mpr hn)

theorem not_enabled_deadline {r : Req} (hn : r.deadline ≤ r.now) : ¬ Enabled r := by
  intro h
  exact absurd (enabled_deadline h) (Nat.not_lt.mpr hn)

/-! ## Changing either digest alone disables an enabled dispatch -/

theorem live_rev_change_disables (r : Req) (hr : Enabled r) (x : Nat)
    (hx : x ≠ r.live.rev) :
    ¬ Enabled { r with live := { r.live with rev := x } } := by
  intro h
  have hp : r.pin.rev = r.live.rev := hr.2.2.2.2.2.1
  have hq : r.pin.rev = x := h.2.2.2.2.2.1
  exact hx (hq.symm.trans hp)

theorem live_inst_change_disables (r : Req) (hr : Enabled r) (x : Nat)
    (hx : x ≠ r.live.inst) :
    ¬ Enabled { r with live := { r.live with inst := x } } := by
  intro h
  have hp : r.pin.inst = r.live.inst := hr.2.2.2.2.2.2.1
  have hq : r.pin.inst = x := h.2.2.2.2.2.2.1
  exact hx (hq.symm.trans hp)

theorem pin_rev_change_disables (r : Req) (hr : Enabled r) (x : Nat)
    (hx : x ≠ r.pin.rev) :
    ¬ Enabled { r with pin := { r.pin with rev := x } } := by
  intro h
  have hp : r.pin.rev = r.live.rev := hr.2.2.2.2.2.1
  have hq : x = r.live.rev := h.2.2.2.2.2.1
  exact hx (hq.trans hp.symm)

theorem pin_inst_change_disables (r : Req) (hr : Enabled r) (x : Nat)
    (hx : x ≠ r.pin.inst) :
    ¬ Enabled { r with pin := { r.pin with inst := x } } := by
  intro h
  have hp : r.pin.inst = r.live.inst := hr.2.2.2.2.2.2.1
  have hq : x = r.live.inst := h.2.2.2.2.2.2.1
  exact hx (hq.trans hp.symm)

/-! ## World model -/

/-- `file` is the user FILE now. `source` is the digest pair the compiler
    produces from the frozen private source. `pin` is the committed pair. -/
structure World where
  file : Digest
  source : Digest
  pin : Option Digest
  writes : Nat
  launches : Nat

/-- The decision input derived from the world. A missing pin refuses. -/
def view (w : World) (r : Req) : Req :=
  match w.pin with
  | some p => { r with pin := p, live := w.source }
  | none => { r with admitted := false }

def dispatch (w : World) (r : Req) : World :=
  if Enabled (view w r) then { w with launches := w.launches + 1 } else w

def replaceFile (w : World) (d : Digest) : World := { w with file := d }

def replaceSource (w : World) (d : Digest) : World := { w with source := d }

/-- A create writes only when admission succeeds. -/
def create (w : World) (ok : Bool) : World :=
  if ok then { w with writes := w.writes + 1, pin := some w.source } else w

/-- Recovery never launches. -/
def recover (w : World) : World := w

theorem launch_implies_enabled (w : World) (r : Req)
    (h : (dispatch w r).launches ≠ w.launches) : Enabled (view w r) := by
  unfold dispatch at h
  by_cases he : Enabled (view w r)
  · exact he
  · simp [he] at h

theorem dispatch_launches_once (w : World) (r : Req) (he : Enabled (view w r)) :
    (dispatch w r).launches = w.launches + 1 := by
  simp [dispatch, he]

theorem file_replacement_same_view (w : World) (r : Req) (d : Digest) :
    view (replaceFile w d) r = view w r := rfl

theorem file_replacement_same_launches (w : World) (r : Req) (d : Digest) :
    (dispatch (replaceFile w d) r).launches = (dispatch w r).launches := by
  unfold dispatch
  rw [file_replacement_same_view]
  by_cases he : Enabled (view w r)
  · simp [he, replaceFile]
  · simp [he, replaceFile]

theorem missing_pin_never_launches (w : World) (r : Req) (hp : w.pin = none) :
    (dispatch w r).launches = w.launches := by
  have hv : view w r = { r with admitted := false } := by
    simp [view, hp]
  have hn : ¬ Enabled (view w r) := by
    rw [hv]
    exact not_enabled_admitted rfl
  unfold dispatch
  simp [hn]

theorem mismatch_never_launches (w : World) (r : Req) (p : Digest)
    (hp : w.pin = some p) (hne : p ≠ w.source) :
    (dispatch w r).launches = w.launches := by
  have hv : view w r = { r with pin := p, live := w.source } := by
    simp [view, hp]
  have hn : ¬ Enabled (view w r) := by
    rw [hv]
    intro h
    exact hne (enabled_digests h)
  unfold dispatch
  simp [hn]

theorem denied_create_unchanged (w : World) : create w false = w := by
  simp [create]

theorem denied_create_writes_launches (w : World) :
    (create w false).writes = w.writes ∧ (create w false).launches = w.launches := by
  rw [denied_create_unchanged]
  exact ⟨rfl, rfl⟩

theorem create_never_launches (w : World) (ok : Bool) :
    (create w ok).launches = w.launches := by
  unfold create
  cases ok <;> simp

theorem recover_never_launches (w : World) : (recover w).launches = w.launches := rfl

/-! ## Directed witnesses -/

def goodReq : Req :=
  { admitted := true, supported := true, projected := true, fresh := true,
    owner := true, pin := ⟨7, 9⟩, live := ⟨7, 9⟩, used := 1, limit := 3,
    now := 5, deadline := 6 }

theorem witness_enabled : Enabled goodReq := by decide

theorem witness_denied_admission : ¬ Enabled { goodReq with admitted := false } := by decide

theorem witness_denied_policy : ¬ Enabled { goodReq with supported := false } := by decide

theorem witness_denied_projection : ¬ Enabled { goodReq with projected := false } := by decide

theorem witness_stale_authority : ¬ Enabled { goodReq with fresh := false } := by decide

theorem witness_stale_owner : ¬ Enabled { goodReq with owner := false } := by decide

theorem witness_exhausted_budget : ¬ Enabled { goodReq with used := 3 } := by decide

theorem witness_expired_deadline : ¬ Enabled { goodReq with now := 6 } := by decide

theorem witness_revision_only : ¬ Enabled { goodReq with live := ⟨8, 9⟩ } := by decide

theorem witness_instance_only : ¬ Enabled { goodReq with live := ⟨7, 10⟩ } := by decide

theorem witness_pin_revision_only : ¬ Enabled { goodReq with pin := ⟨8, 9⟩ } := by decide

theorem witness_pin_instance_only : ¬ Enabled { goodReq with pin := ⟨7, 10⟩ } := by decide

def goodWorld : World :=
  { file := ⟨1, 1⟩, source := ⟨7, 9⟩, pin := some ⟨7, 9⟩, writes := 3, launches := 0 }

theorem witness_world_launch : (dispatch goodWorld goodReq).launches = 1 := by decide

theorem witness_file_changed_still_launches :
    (dispatch (replaceFile goodWorld ⟨2, 2⟩) goodReq).launches = 1 := by decide

theorem witness_source_replaced_refuses :
    (dispatch (replaceSource goodWorld ⟨7, 10⟩) goodReq).launches = 0 := by decide

theorem witness_source_restored_launches :
    (dispatch (replaceSource (replaceSource goodWorld ⟨7, 10⟩) ⟨7, 9⟩) goodReq).launches = 1 := by
  decide

theorem witness_missing_pin_refuses :
    (dispatch { goodWorld with pin := none } goodReq).launches = 0 := by decide

theorem witness_denied_create :
    (create goodWorld false).writes = 3 ∧ (create goodWorld false).launches = 0 := by decide

end DurablePlan
