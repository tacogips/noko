namespace ReviewTargets

-- Abstract typed review gates. Each gate owns one convergence history. The
-- proof rights and the acceptance name the gate that earned them. A rejected
-- or misbound event leaves the state unchanged. This proves the abstract
-- transitions only. It does not attest the Odin code.

inductive Gate where
  | design
  | implementation
deriving DecidableEq

def Gate.other : Gate → Gate
  | .design => .implementation
  | .implementation => .design

structure Hist where
  visits : Nat
  streak : Nat
  prev : Nat      -- zero means no previous set

-- The committed effects that one history can see.
inductive Local where
  | rejected (set : Nat)
  | passed

def localStep (h : Hist) : Local → Hist
  | .rejected set =>
      { visits := h.visits + 1, streak := if h.prev = set then h.streak + 1 else 1, prev := set }
  | .passed => { h with streak := 0, prev := 0 }

def halts (h : Hist) : Bool := decide (4 ≤ h.visits) || decide (2 ≤ h.streak)

structure S where
  active : Gate
  design : Hist
  implementation : Hist
  pending : Nat   -- 0 verify, 1 review, 2 repair, 3 accept
  verified : Option Gate
  approved : Option Gate
  accepted : Option Gate
  stopped : Bool

def S.hist (s : S) : Gate → Hist
  | .design => s.design
  | .implementation => s.implementation

def S.setHist (s : S) : Gate → Hist → S
  | .design, h => { s with design := h }
  | .implementation, h => { s with implementation := h }

def init (g : Gate) : S :=
  { active := g, design := ⟨0, 0, 0⟩, implementation := ⟨0, 0, 0⟩, pending := 0,
    verified := none, approved := none, accepted := none, stopped := false }

inductive Event where
  | verify (gate : Gate)
  | reject (gate target : Gate) (set : Nat)
  | repair (gate : Gate)
  | pass (gate : Gate)
  | accept (gate : Gate)
  | invalid
  | reopen

def verifyGuard (s : S) (g : Gate) : Bool :=
  decide (s.stopped = false ∧ s.accepted = none ∧ s.pending = 0 ∧ g = s.active)

def rejectGuard (s : S) (g : Gate) (set : Nat) : Bool :=
  decide (s.stopped = false ∧ s.accepted = none ∧ s.pending = 1 ∧ g = s.active ∧
    s.verified = some g ∧ set ≠ 0)

def passGuard (s : S) (g : Gate) : Bool :=
  decide (s.stopped = false ∧ s.accepted = none ∧ s.pending = 1 ∧ g = s.active ∧
    s.verified = some g)

def repairGuard (s : S) (g : Gate) : Bool :=
  decide (s.stopped = false ∧ s.accepted = none ∧ s.pending = 2 ∧ g = s.active)

def acceptGuard (s : S) (g : Gate) : Bool :=
  decide (s.stopped = false ∧ s.accepted = none ∧ s.pending = 3 ∧ g = s.active ∧
    s.verified = some g ∧ s.approved = some g)

-- A rejection updates the history of its target and drops both proof rights.
def rejected (s : S) (t : Gate) (set : Nat) : S :=
  { s.setHist t (localStep (s.hist t) (.rejected set)) with
    active := t, pending := 2, verified := none, approved := none,
    stopped := halts (localStep (s.hist t) (.rejected set)) }

def passed (s : S) (g : Gate) : S :=
  { s.setHist g (localStep (s.hist g) .passed) with pending := 3, approved := some g }

def step (s : S) : Event → S
  | .verify g => if verifyGuard s g then { s with pending := 1, verified := some g } else s
  | .reject g t set => if rejectGuard s g set then rejected s t set else s
  | .repair g =>
      if repairGuard s g then { s with pending := 0, verified := none, approved := none } else s
  | .pass g => if passGuard s g then passed s g else s
  | .accept g => if acceptGuard s g then { s with accepted := some g } else s
  | .invalid => s
  | .reopen => s

def run (s : S) (es : List Event) : S := es.foldl step s

@[simp] theorem setHist_active (s : S) (t : Gate) (h : Hist) : (s.setHist t h).active = s.active := by
  cases t <;> rfl
@[simp] theorem setHist_verified (s : S) (t : Gate) (h : Hist) : (s.setHist t h).verified = s.verified := by
  cases t <;> rfl
@[simp] theorem setHist_accepted (s : S) (t : Gate) (h : Hist) : (s.setHist t h).accepted = s.accepted := by
  cases t <;> rfl

@[reducible] def Inv (s : S) : Prop :=
  (s.verified = none ∨ s.verified = some s.active) ∧
  (s.approved = none ∨ (s.approved = some s.active ∧ s.verified = some s.active)) ∧
  (s.accepted = none ∨
    (s.accepted = some s.active ∧ s.approved = some s.active ∧ s.verified = some s.active))

theorem inv_init (g : Gate) : Inv (init g) :=
  ⟨Or.inl rfl, Or.inl rfl, Or.inl rfl⟩

theorem inv_step (s : S) (e : Event) (h : Inv s) : Inv (step s e) := by
  cases e with
  | verify g =>
      cases hc : verifyGuard s g with
      | false => simpa [step, hc] using h
      | true =>
          simp only [step, hc, ite_true]
          unfold verifyGuard at hc
          obtain ⟨_, hacc, _, hg⟩ := of_decide_eq_true hc
          subst hg
          refine ⟨Or.inr rfl, ?_, Or.inl hacc⟩
          rcases h.2.1 with a | ⟨a, _⟩
          · exact Or.inl a
          · exact Or.inr ⟨a, rfl⟩
  | reject g t set =>
      cases hc : rejectGuard s g set with
      | false => simpa [step, hc] using h
      | true =>
          simp only [step, hc, ite_true]
          unfold rejectGuard at hc
          have c := of_decide_eq_true hc
          refine ⟨Or.inl rfl, Or.inl rfl, Or.inl ?_⟩
          simp [rejected, c.2.1]
  | repair g =>
      cases hc : repairGuard s g with
      | false => simpa [step, hc] using h
      | true =>
          simp only [step, hc, ite_true]
          unfold repairGuard at hc
          have c := of_decide_eq_true hc
          exact ⟨Or.inl rfl, Or.inl rfl, Or.inl c.2.1⟩
  | pass g =>
      cases hc : passGuard s g with
      | false => simpa [step, hc] using h
      | true =>
          simp only [step, hc, ite_true]
          unfold passGuard at hc
          obtain ⟨_, hacc, _, hg, hv⟩ := of_decide_eq_true hc
          subst hg
          refine ⟨Or.inr ?_, Or.inr ⟨?_, ?_⟩, Or.inl ?_⟩ <;> simp [passed, hv, hacc]
  | accept g =>
      cases hc : acceptGuard s g with
      | false => simpa [step, hc] using h
      | true =>
          simp only [step, hc, ite_true]
          unfold acceptGuard at hc
          obtain ⟨_, _, _, hg, hv, ha⟩ := of_decide_eq_true hc
          subst hg
          exact ⟨Or.inr hv, Or.inr ⟨ha, hv⟩, Or.inr ⟨rfl, ha, hv⟩⟩
  | invalid => exact h
  | reopen => exact h

theorem inv_run (es : List Event) : ∀ s : S, Inv s → Inv (run s es) := by
  induction es with
  | nil => intro s h; exact h
  | cons e es ih => intro s h; exact ih (step s e) (inv_step s e h)

-- Acceptance of a gate needs that gate to be active, verified and approved.
theorem acceptance_requires_same_gate (g t : Gate) (es : List Event)
    (hacc : (run (init g) es).accepted = some t) :
    (run (init g) es).approved = some t ∧ (run (init g) es).verified = some t ∧
    (run (init g) es).active = t := by
  have h := inv_run es (init g) (inv_init g)
  rcases h.2.2 with a | ⟨a, b, c⟩
  · rw [a] at hacc; cases hacc
  · have same : (run (init g) es).active = t := by
      rw [a] at hacc; exact Option.some.inj hacc
    rw [same] at b c
    exact ⟨b, c, same⟩

-- The projection of one event onto the history of gate t.
def effect (t : Gate) (s : S) : Event → List Local
  | .reject g target set =>
      if rejectGuard s g set then (if target = t then [.rejected set] else []) else []
  | .pass g => if passGuard s g then (if g = t then [.passed] else []) else []
  | _ => []

def effects (t : Gate) : S → List Event → List Local
  | _, [] => []
  | s, e :: es => effect t s e ++ effects t (step s e) es

theorem rejected_hist_same (s : S) (t : Gate) (set : Nat) :
    (rejected s t set).hist t = localStep (s.hist t) (.rejected set) := by
  cases t <;> rfl

theorem rejected_hist_other (s : S) (target t : Gate) (set : Nat) (ne : target ≠ t) :
    (rejected s target set).hist t = s.hist t := by
  cases target <;> cases t <;> first | rfl | exact absurd rfl ne

theorem passed_hist_same (s : S) (t : Gate) :
    (passed s t).hist t = localStep (s.hist t) .passed := by
  cases t <;> rfl

theorem passed_hist_other (s : S) (g t : Gate) (ne : g ≠ t) : (passed s g).hist t = s.hist t := by
  cases g <;> cases t <;> first | rfl | exact absurd rfl ne

theorem rejection_leaves_other (s : S) (t : Gate) (set : Nat) :
    (rejected s t set).hist t.other = s.hist t.other :=
  rejected_hist_other s t t.other set (by cases t <;> decide)

theorem pass_leaves_other (s : S) (t : Gate) : (passed s t).hist t.other = s.hist t.other :=
  passed_hist_other s t t.other (by cases t <;> decide)

theorem hist_step (s : S) (e : Event) (t : Gate) :
    (step s e).hist t = (effect t s e).foldl localStep (s.hist t) := by
  cases e with
  | verify g =>
      cases hc : verifyGuard s g <;> simp [step, effect, hc] <;> cases t <;> rfl
  | reject g target set =>
      cases hc : rejectGuard s g set with
      | false => simp [step, effect, hc]
      | true =>
          by_cases same : target = t
          · subst same
            simp [step, effect, hc, rejected_hist_same]
          · simp [step, effect, hc, same, rejected_hist_other s target t set same]
  | repair g =>
      cases hc : repairGuard s g <;> simp [step, effect, hc] <;> cases t <;> rfl
  | pass g =>
      cases hc : passGuard s g with
      | false => simp [step, effect, hc]
      | true =>
          by_cases same : g = t
          · subst same
            simp [step, effect, hc, passed_hist_same]
          · simp [step, effect, hc, same, passed_hist_other s g t same]
  | accept g =>
      cases hc : acceptGuard s g <;> simp [step, effect, hc] <;> cases t <;> rfl
  | invalid => rfl
  | reopen => rfl

-- Each history equals the fold of its own projected events.
theorem history_is_projection (t : Gate) (es : List Event) :
    ∀ s : S, (run s es).hist t = (effects t s es).foldl localStep (s.hist t) := by
  induction es with
  | nil => intro s; rfl
  | cons e es ih =>
      intro s
      show (run (step s e) es).hist t =
        (effect t s e ++ effects t (step s e) es).foldl localStep (s.hist t)
      rw [List.foldl_append, ← hist_step]
      exact ih (step s e)

end ReviewTargets

#print axioms ReviewTargets.inv_step
#print axioms ReviewTargets.inv_run
#print axioms ReviewTargets.acceptance_requires_same_gate
#print axioms ReviewTargets.rejection_leaves_other
#print axioms ReviewTargets.pass_leaves_other
#print axioms ReviewTargets.history_is_projection
