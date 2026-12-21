/-
  Standalone local Cursor route: one grant, one dispatch, verified publication.

  This models the host decisions of `noko ai run --cursor` only: route selection,
  the single admission of a grant, exposure of the prompt to the child, settlement
  and publication. Driver evidence (a verified terminal result, clean join, write
  success) enters as inputs of the events. The theorem does not prove process
  behavior. Native tests establish that.

  The theorems are stated over every state reachable by induction on the host
  transitions (`Reach`). Route.qnt restates the same rules and replay compares
  them with the production Odin decisions.
-/
namespace LocalCursor

inductive Phase where
  | idle | selected | refused | admitted | settled
  deriving DecidableEq, Repr

structure St where
  phase : Phase
  dispatches : Nat
  exposed : Bool
  unknown : Bool
  published : Bool
  clean : Bool

def init : St := ⟨.idle, 0, false, false, false, false⟩

inductive Ev where
  | select (cursor : Bool)          -- argv selected the Cursor CLI route exactly
  | admit (ok fresh : Bool)         -- ok: every admission rule holds for the exact grant
  | expose                          -- the prompt reached the child
  | settle (verified writeOk : Bool) -- verified clean settlement, and a full stdout write

def step (s : St) : Ev → St
  | .select c =>
      if s.phase = .idle then { s with phase := if c then .selected else .refused } else s
  | .admit ok fresh =>
      if s.phase = .selected then
        (if ok && fresh then { s with phase := .admitted, dispatches := s.dispatches + 1 }
         else { s with phase := .refused })
      else s
  | .expose =>
      if s.phase = .admitted then { s with exposed := true } else s
  | .settle v w =>
      if s.phase = .admitted && (!v || s.exposed) then
        { s with phase := .settled, clean := v, published := v && w, unknown := !v && s.exposed }
      else s

inductive Reach : St → Prop where
  | start : Reach init
  | next (s : St) (e : Ev) : Reach s → Reach (step s e)

def Inv (s : St) : Prop :=
  s.dispatches ≤ 1 ∧
  ((s.phase = .idle ∨ s.phase = .selected ∨ s.phase = .refused) → s.dispatches = 0 ∧ s.exposed = false) ∧
  ((s.phase = .admitted ∨ s.phase = .settled) → s.dispatches = 1) ∧
  (s.phase ≠ .settled → s.published = false ∧ s.unknown = false ∧ s.clean = false) ∧
  (s.published = true → s.clean = true ∧ s.exposed = true) ∧
  (s.unknown = true → s.exposed = true ∧ s.clean = false)

theorem inv_init : Inv init := by
  simp [Inv, init]

theorem inv_step (s : St) (e : Ev) (h : Inv s) : Inv (step s e) := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  cases e with
  | select c =>
    cases hp : s.phase <;> cases c <;> simp_all [step, Inv]
  | admit ok fresh =>
    cases hp : s.phase <;> cases ok <;> cases fresh <;> simp_all [step, Inv]
  | expose =>
    cases hp : s.phase <;> simp_all [step, Inv]
  | settle v w =>
    cases hp : s.phase <;> cases hx : s.exposed <;> cases v <;> cases w <;> simp_all [step, Inv]

theorem reach_inv (s : St) (h : Reach s) : Inv s := by
  induction h with
  | start => exact inv_init
  | next s e _ ih => exact inv_step s e ih

-- Each grant dispatches at most once.
theorem dispatch_at_most_once (s : St) (h : Reach s) : s.dispatches ≤ 1 :=
  (reach_inv s h).1

-- A dispatch needs the selected route, a fresh grant and every admission rule.
theorem dispatch_needs_authority (s : St) (ok fresh : Bool)
    (h : (step s (.admit ok fresh)).dispatches = s.dispatches + 1) :
    s.phase = .selected ∧ ok = true ∧ fresh = true := by
  cases hp : s.phase <;> cases ok <;> cases fresh <;> simp_all [step]

-- Publication implies exactly one dispatch and a verified clean settlement.
theorem publication_needs_clean_dispatch (s : St) (h : Reach s) (hp : s.published = true) :
    s.dispatches = 1 ∧ s.phase = .settled ∧ s.clean = true ∧ s.exposed = true := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := reach_inv s h
  have hs : s.phase = .settled := by
    by_cases hc : s.phase = .settled
    · exact hc
    · have := (h4 hc).1
      simp_all
  exact ⟨h3 (Or.inr hs), hs, (h5 hp).1, (h5 hp).2⟩

-- A rejection never leads to a dispatch on the same grant.
theorem refused_never_dispatches (s : St) (h : Reach s) (hr : s.phase = .refused) (e : Ev) :
    (step s e).dispatches = 0 := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := reach_inv s h
  have h0 := (h2 (Or.inr (Or.inr hr))).1
  cases e <;> simp_all [step]

-- An ambiguous failure (unknown outcome) never leads to another dispatch.
theorem ambiguous_never_redispatches (s : St) (h : Reach s) (hu : s.unknown = true) (e : Ev) :
    (step s e).dispatches = s.dispatches := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := reach_inv s h
  have hs : s.phase = .settled := by
    by_cases hc : s.phase = .settled
    · exact hc
    · have := (h4 hc).2.1
      simp_all
  cases e <;> simp_all [step]

-- A settled grant cannot dispatch again, whatever happens next.
theorem settled_never_redispatches (s : St) (hs : s.phase = .settled) (e : Ev) :
    (step s e).dispatches = s.dispatches := by
  cases e <;> simp_all [step]

end LocalCursor
