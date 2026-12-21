-- Proofs for the pure R5 handover decisions of `odin/workboard/handover.odin`.
--   1. A successful acceptance requires the current generation, the current
--      attempt, the designated reviewer, a pending review and the current
--      delivery whose evidence check passed. Signature and byte checks are
--      premises, modeled by the Boolean `ok`.
--   2. A refused acceptance changes nothing.
--   3. A verdict cannot be consumed twice.
--   4. A rejection keeps the worker and never shrinks the history.
--   5. A retry keeps the same worker. Supersession issues a fresh attempt,
--      so an acceptance built for the old attempt is refused.
--   6. Namespace `Rel` relates every action over one task. Starting from an
--      unmanaged task, `Reach` is closed under `Step`. An induction proves
--      an invariant `Inv` for every reachable state. A closed task has exactly
--      one accepting review for its current generation and attempt, by the
--      reviewer over the worker's current delivery. Replacement fences old
--      completion and history only grows.
-- Out of scope: Odin compilation, signatures and file behavior. Those are
-- exercised by the consumer and the replay. No holes, no new axioms.

namespace WorkHandover

inductive Phase where
  | active
  | pending
  | returned
  | accepted
  deriving DecidableEq

structure M where
  worker : Nat
  reviewer : Nat
  gen : Nat
  attempt : Nat
  nextAttempt : Nat
  phase : Phase
  delivery : Nat
  history : Nat

def accept (m : M) (actor g t e : Nat) (ok : Bool) : M × Bool :=
  if actor = m.reviewer ∧ g = m.gen ∧ t = m.attempt ∧ m.phase = Phase.pending ∧ e = m.delivery ∧ ok = true then
    ({ m with phase := Phase.accepted, history := m.history + 1 }, true)
  else (m, false)

theorem accept_requires (m : M) (a g t e : Nat) (ok : Bool)
    (h : (accept m a g t e ok).2 = true) :
    a = m.reviewer ∧ g = m.gen ∧ t = m.attempt ∧ m.phase = Phase.pending ∧ e = m.delivery ∧ ok = true := by
  unfold accept at h
  split at h
  · assumption
  · simp at h

theorem accept_refused_unchanged (m : M) (a g t e : Nat) (ok : Bool)
    (h : (accept m a g t e ok).2 = false) : (accept m a g t e ok).1 = m := by
  unfold accept at h ⊢
  split at h
  · simp at h
  · rename_i hn
    simp [hn]

theorem accept_once (m : M) (a g t e : Nat) (ok : Bool)
    (h : (accept m a g t e ok).2 = true) (a2 g2 t2 e2 : Nat) (ok2 : Bool) :
    (accept (accept m a g t e ok).1 a2 g2 t2 e2 ok2).2 = false := by
  have hc := accept_requires m a g t e ok h
  have h1 : (accept m a g t e ok).1 = { m with phase := Phase.accepted, history := m.history + 1 } := by
    simp [accept, hc]
  rw [h1]
  simp [accept]

def reject (m : M) (actor e : Nat) (ok : Bool) (finding : Nat) : M × Bool :=
  if actor = m.reviewer ∧ m.phase = Phase.pending ∧ e = m.delivery ∧ ok = true ∧ finding ≠ 0 then
    ({ m with phase := Phase.returned, history := m.history + 1 }, true)
  else (m, false)

theorem reject_keeps_worker (m : M) (a e : Nat) (ok : Bool) (f : Nat) :
    (reject m a e ok f).1.worker = m.worker := by
  unfold reject
  split <;> rfl

theorem reject_history_monotone (m : M) (a e : Nat) (ok : Bool) (f : Nat) :
    (reject m a e ok f).1.history ≥ m.history := by
  unfold reject
  split
  · show m.history + 1 ≥ m.history
    omega
  · show m.history ≥ m.history
    omega

def retry (m : M) (actor : Nat) : M × Bool :=
  if actor = m.worker ∧ m.phase = Phase.returned then
    ({ m with gen := m.gen + 1, attempt := m.nextAttempt, nextAttempt := m.nextAttempt + 1,
              phase := Phase.active, delivery := 0, history := m.history + 1 }, true)
  else (m, false)

theorem retry_keeps_worker (m : M) (a : Nat) : (retry m a).1.worker = m.worker := by
  unfold retry
  split <;> rfl

theorem retry_requires_returned (m : M) (a : Nat) (h : (retry m a).2 = true) :
    m.phase = Phase.returned := by
  unfold retry at h
  split at h
  · rename_i hc
    exact hc.2
  · simp at h

def supersede (m : M) (w r : Nat) : M :=
  { m with worker := w, reviewer := r, gen := m.gen + 1, attempt := m.nextAttempt,
           nextAttempt := m.nextAttempt + 1, phase := Phase.active, delivery := 0,
           history := m.history + 1 }

theorem supersede_fresh_attempt (m : M) (hinv : m.attempt < m.nextAttempt) (w r : Nat) :
    (supersede m w r).attempt ≠ m.attempt := by
  show m.nextAttempt ≠ m.attempt
  omega

theorem stale_accept_refused (m : M) (hinv : m.attempt < m.nextAttempt) (w r a g e : Nat) (ok : Bool) :
    (accept (supersede m w r) a g m.attempt e ok).2 = false := by
  have hne : ¬ (m.attempt = (supersede m w r).attempt) := fun h => supersede_fresh_attempt m hinv w r h.symm
  simp [accept, hne]

namespace Rel

inductive Kind where
  | assign
  | deliver
  | reject
  | retry
  | supersede
  | accept
  | reopen
  deriving DecidableEq

-- One signed history record. `ref` is the delivery, finding or zero.
structure Ev where
  kind : Kind
  actor : Nat
  gen : Nat
  attempt : Nat
  ref : Nat

-- A managed task. The log is newest first and only grows.
structure T where
  owner : Nat
  worker : Nat
  reviewer : Nat
  gen : Nat
  attempt : Nat
  next : Nat
  phase : Phase
  delivery : Nat
  finding : Nat
  log : List Ev

def acceptAt (n : Nat) (e : Ev) : Bool :=
  decide (e.kind = Kind.accept ∧ e.attempt = n)

-- Signature and byte checks are the Boolean premise `ok`.
abbrev AcceptGuard (s : T) (a g t e : Nat) (ok : Bool) : Prop :=
  a = s.reviewer ∧ g = s.gen ∧ t = s.attempt ∧ s.phase = Phase.pending ∧ e = s.delivery ∧ ok = true

-- First assignment from an unmanaged task. `n` is the next free attempt.
def T0 (o w r n : Nat) : T :=
  { owner := o, worker := w, reviewer := r, gen := 1, attempt := n, next := n + 1,
    phase := Phase.active, delivery := 0, finding := 0, log := [⟨Kind.assign, o, 0, 0, 0⟩] }

inductive Step (s : T) : T → Prop where
  | deliver (a g t d : Nat)
      (h : a = s.worker ∧ g = s.gen ∧ t = s.attempt ∧ s.phase = Phase.active ∧ d ≠ 0) :
      Step s { s with phase := Phase.pending, delivery := d,
                      log := ⟨Kind.deliver, a, g, t, d⟩ :: s.log }
  | reject (a g t e : Nat) (ok : Bool) (f : Nat)
      (h : a = s.reviewer ∧ g = s.gen ∧ t = s.attempt ∧ s.phase = Phase.pending ∧
           e = s.delivery ∧ ok = true ∧ f ≠ 0) :
      Step s { s with phase := Phase.returned, finding := s.log.length + 1,
                      log := ⟨Kind.reject, a, g, t, e⟩ :: s.log }
  | retry (a g t r : Nat)
      (h : a = s.worker ∧ g = s.gen ∧ t = s.attempt ∧ s.phase = Phase.returned ∧
           r = s.finding ∧ s.finding ≠ 0) :
      Step s { s with gen := s.gen + 1, attempt := s.next, next := s.next + 1,
                      phase := Phase.active, delivery := 0, finding := 0,
                      log := ⟨Kind.retry, a, g, t, r⟩ :: s.log }
  | supersede (a g t w r : Nat)
      (h : a = s.owner ∧ g = s.gen ∧ t = s.attempt ∧ s.phase ≠ Phase.accepted ∧
           (s.owner ≠ w ∧ s.owner ≠ r ∧ w ≠ r) ∧ w ≠ 0 ∧ r ≠ 0) :
      Step s { s with worker := w, reviewer := r, gen := s.gen + 1, attempt := s.next,
                      next := s.next + 1, phase := Phase.active, delivery := 0, finding := 0,
                      log := ⟨Kind.supersede, a, g, t, 0⟩ :: s.log }
  | accept (a g t e : Nat) (ok : Bool) (h : AcceptGuard s a g t e ok) :
      Step s { s with phase := Phase.accepted, log := ⟨Kind.accept, a, g, t, e⟩ :: s.log }
  | reopen (a g t w r : Nat)
      (h : a = s.owner ∧ g = s.gen ∧ t = s.attempt ∧ s.phase = Phase.accepted ∧
           (s.owner ≠ w ∧ s.owner ≠ r ∧ w ≠ r) ∧ w ≠ 0 ∧ r ≠ 0) :
      Step s { s with worker := w, reviewer := r, gen := s.gen + 1, attempt := s.next,
                      next := s.next + 1, phase := Phase.active, delivery := 0, finding := 0,
                      log := ⟨Kind.reopen, a, g, t, 0⟩ :: s.log }

inductive Reach : T → Prop where
  | init (o w r n : Nat) (hd : o ≠ w ∧ o ≠ r ∧ w ≠ r) (hn : 0 < n) : Reach (T0 o w r n)
  | step {s u : T} : Reach s → Step s u → Reach u

structure Inv (s : T) : Prop where
  attempt_lt : s.attempt < s.next
  log_lt : ∀ e ∈ s.log, e.attempt < s.next
  delivered : (s.phase = Phase.pending ∨ s.phase = Phase.accepted) →
    s.delivery ≠ 0 ∧ ∃ d ∈ s.log, d.kind = Kind.deliver ∧ d.actor = s.worker ∧
      d.gen = s.gen ∧ d.attempt = s.attempt ∧ d.ref = s.delivery
  closed : s.phase = Phase.accepted →
    ∃ e ∈ s.log, e.kind = Kind.accept ∧ e.actor = s.reviewer ∧ e.gen = s.gen ∧
      e.attempt = s.attempt ∧ e.ref = s.delivery
  once_flag : ∀ e ∈ s.log, e.kind = Kind.accept → e.attempt = s.attempt → s.phase = Phase.accepted
  single : s.phase = Phase.accepted → s.log.countP (acceptAt s.attempt) = 1
  distinct : s.owner ≠ s.worker ∧ s.owner ≠ s.reviewer ∧ s.worker ≠ s.reviewer

theorem inv_init (o w r n : Nat) (hd : o ≠ w ∧ o ≠ r ∧ w ≠ r) (hn : 0 < n) : Inv (T0 o w r n) := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, hd⟩
  · show n < n + 1
    omega
  · intro e he
    rcases List.mem_singleton.mp he with rfl
    show 0 < n + 1
    omega
  · intro h
    rcases h with h | h <;> simp [T0] at h
  · intro h
    simp [T0] at h
  · intro e he hk _
    rcases List.mem_singleton.mp he with rfl
    simp at hk
  · intro h
    simp [T0] at h

theorem inv_step {s u : T} (hi : Inv s) (hs : Step s u) : Inv u := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := hi
  cases hs with
  | deliver a g t d h =>
    obtain ⟨ha, hg, ht, hp, hd⟩ := h
    subst ha hg ht
    refine ⟨h1, ?_, ?_, ?_, ?_, ?_, h7⟩
    · intro e he
      rcases List.mem_cons.mp he with rfl | he
      · exact h1
      · exact h2 e he
    · intro _
      exact ⟨hd, ⟨Kind.deliver, s.worker, s.gen, s.attempt, d⟩, by simp, rfl, rfl, rfl, rfl, rfl⟩
    · intro h
      simp at h
    · intro e he hk hat
      rcases List.mem_cons.mp he with rfl | he
      · simp at hk
      · have h8 := h5 e he hk hat
        rw [hp] at h8
        exact absurd h8 (by decide)
    · intro h
      simp at h
  | reject a g t e ok f h =>
    obtain ⟨ha, hg, ht, hp, he, hok, hf⟩ := h
    subst ha hg ht he
    refine ⟨h1, ?_, ?_, ?_, ?_, ?_, h7⟩
    · intro e he
      rcases List.mem_cons.mp he with rfl | he
      · exact h1
      · exact h2 e he
    · intro h
      rcases h with h | h <;> simp at h
    · intro h
      simp at h
    · intro e he hk hat
      rcases List.mem_cons.mp he with rfl | he
      · simp at hk
      · have h8 := h5 e he hk hat
        rw [hp] at h8
        exact absurd h8 (by decide)
    · intro h
      simp at h
  | retry a g t r h =>
    obtain ⟨ha, hg, ht, hp, hr, hn⟩ := h
    subst ha hg ht hr
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, h7⟩
    · show s.next < s.next + 1
      omega
    · intro e he
      rcases List.mem_cons.mp he with rfl | he
      · show s.attempt < s.next + 1
        omega
      · have h8 := h2 e he
        show e.attempt < s.next + 1
        omega
    · intro h
      rcases h with h | h <;> simp at h
    · intro h
      simp at h
    · intro e he hk hat
      rcases List.mem_cons.mp he with rfl | he
      · simp at hk
      · have h8 := h2 e he
        have hat' : e.attempt = s.next := hat
        exfalso
        omega
    · intro h
      simp at h
  | supersede a g t w r h =>
    obtain ⟨ha, hg, ht, hp, hd, hw, hr⟩ := h
    subst ha hg ht
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, hd⟩
    · show s.next < s.next + 1
      omega
    · intro e he
      rcases List.mem_cons.mp he with rfl | he
      · show s.attempt < s.next + 1
        omega
      · have h8 := h2 e he
        show e.attempt < s.next + 1
        omega
    · intro h
      rcases h with h | h <;> simp at h
    · intro h
      simp at h
    · intro e he hk hat
      rcases List.mem_cons.mp he with rfl | he
      · simp at hk
      · have h8 := h2 e he
        have hat' : e.attempt = s.next := hat
        exfalso
        omega
    · intro h
      simp at h
  | accept a g t e ok h =>
    obtain ⟨ha, hg, ht, hp, he, hok⟩ := h
    subst ha hg ht he
    refine ⟨h1, ?_, ?_, ?_, ?_, ?_, h7⟩
    · intro e he
      rcases List.mem_cons.mp he with rfl | he
      · exact h1
      · exact h2 e he
    · intro _
      obtain ⟨hdn, d, hdm, hrest⟩ := h3 (Or.inl hp)
      exact ⟨hdn, d, List.mem_cons_of_mem _ hdm, hrest⟩
    · intro _
      exact ⟨⟨Kind.accept, s.reviewer, s.gen, s.attempt, s.delivery⟩, by simp, rfl, rfl, rfl, rfl, rfl⟩
    · intro _ _ _ _
      rfl
    · intro _
      have h0 : s.log.countP (acceptAt s.attempt) = 0 := by
        rw [List.countP_eq_zero]
        intro e he hd
        have hd' : e.kind = Kind.accept ∧ e.attempt = s.attempt := of_decide_eq_true hd
        have h8 := h5 e he hd'.1 hd'.2
        rw [hp] at h8
        exact absurd h8 (by decide)
      show List.countP (acceptAt s.attempt)
        (⟨Kind.accept, s.reviewer, s.gen, s.attempt, s.delivery⟩ :: s.log) = 1
      simp [h0, acceptAt]
  | reopen a g t w r h =>
    obtain ⟨ha, hg, ht, hp, hd, hw, hr⟩ := h
    subst ha hg ht
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, hd⟩
    · show s.next < s.next + 1
      omega
    · intro e he
      rcases List.mem_cons.mp he with rfl | he
      · show s.attempt < s.next + 1
        omega
      · have h8 := h2 e he
        show e.attempt < s.next + 1
        omega
    · intro h
      rcases h with h | h <;> simp at h
    · intro h
      simp at h
    · intro e he hk hat
      rcases List.mem_cons.mp he with rfl | he
      · simp at hk
      · have h8 := h2 e he
        have hat' : e.attempt = s.next := hat
        exfalso
        omega
    · intro h
      simp at h

theorem reach_inv {s : T} (h : Reach s) : Inv s := by
  induction h with
  | init o w r n hd hn => exact inv_init o w r n hd hn
  | step _ hs ih => exact inv_step ih hs

-- Closure from any unmanaged start needs the full evidence chain.
theorem closure_sound {s : T} (h : Reach s) (hd : s.phase = Phase.accepted) :
    s.delivery ≠ 0 ∧
    (∃ d ∈ s.log, d.kind = Kind.deliver ∧ d.actor = s.worker ∧ d.gen = s.gen ∧
      d.attempt = s.attempt ∧ d.ref = s.delivery) ∧
    (∃ e ∈ s.log, e.kind = Kind.accept ∧ e.actor = s.reviewer ∧ e.gen = s.gen ∧
      e.attempt = s.attempt ∧ e.ref = s.delivery) ∧
    s.log.countP (acceptAt s.attempt) = 1 ∧
    (s.owner ≠ s.worker ∧ s.owner ≠ s.reviewer ∧ s.worker ≠ s.reviewer) := by
  have hi := reach_inv h
  have hv := hi.delivered (Or.inr hd)
  exact ⟨hv.1, hv.2, hi.closed hd, hi.single hd, hi.distinct⟩

-- A closed task leaves that state only by an owner reopen with a fresh attempt.
-- A second accepting verdict is therefore never consumed.
theorem accepted_only_reopens {s u : T} (hs : Step s u) (hacc : s.phase = Phase.accepted) :
    u.phase = Phase.active ∧ u.attempt = s.next := by
  cases hs with
  | deliver a g t d h =>
    obtain ⟨_, _, _, hp, _⟩ := h
    rw [hp] at hacc
    exact absurd hacc (by decide)
  | reject a g t e ok f h =>
    obtain ⟨_, _, _, hp, _⟩ := h
    rw [hp] at hacc
    exact absurd hacc (by decide)
  | retry a g t r h =>
    obtain ⟨_, _, _, hp, _⟩ := h
    rw [hp] at hacc
    exact absurd hacc (by decide)
  | supersede a g t w r h =>
    obtain ⟨_, _, _, hp, _⟩ := h
    exact absurd hacc hp
  | accept a g t e ok h =>
    obtain ⟨_, _, _, hp, _⟩ := h
    rw [hp] at hacc
    exact absurd hacc (by decide)
  | reopen a g t w r h => exact ⟨rfl, rfl⟩

-- Every step appends one record. History is append only.
theorem step_appends {s u : T} (hs : Step s u) : ∃ e, u.log = e :: s.log := by
  cases hs with
  | deliver a g t d h => exact ⟨_, rfl⟩
  | reject a g t e ok f h => exact ⟨_, rfl⟩
  | retry a g t r h => exact ⟨_, rfl⟩
  | supersede a g t w r h => exact ⟨_, rfl⟩
  | accept a g t e ok h => exact ⟨_, rfl⟩
  | reopen a g t w r h => exact ⟨_, rfl⟩

-- Returning work keeps the responsible worker.
theorem returned_keeps_worker {s u : T} (hs : Step s u) (hr : u.phase = Phase.returned) :
    u.worker = s.worker := by
  cases hs with
  | deliver a g t d h => simp at hr
  | reject a g t e ok f h => rfl
  | retry a g t r h => simp at hr
  | supersede a g t w r h => simp at hr
  | accept a g t e ok h => simp at hr
  | reopen a g t w r h => simp at hr

-- An attempt changes only to the next unused one.
theorem step_attempt {s u : T} (hs : Step s u) : u.attempt = s.attempt ∨ u.attempt = s.next := by
  cases hs with
  | deliver a g t d h => exact Or.inl rfl
  | reject a g t e ok f h => exact Or.inl rfl
  | retry a g t r h => exact Or.inr rfl
  | supersede a g t w r h => exact Or.inr rfl
  | accept a g t e ok h => exact Or.inl rfl
  | reopen a g t w r h => exact Or.inr rfl

-- After a replacement, a verdict built for the old attempt fails its guard.
theorem replaced_accept_refused {s u : T} (hne : u.attempt ≠ s.attempt)
    (a g e : Nat) (ok : Bool) : ¬ AcceptGuard u a g s.attempt e ok := by
  intro h
  exact hne h.2.2.1.symm

-- A replacement attempt is unused by every earlier record.
theorem replacement_fresh {s u : T} (hi : Inv s) (hs : Step s u) (hne : u.attempt ≠ s.attempt) :
    ∀ e ∈ s.log, e.attempt ≠ u.attempt := by
  intro e he heq
  have hlt := hi.log_lt e he
  rcases step_attempt hs with h | h
  · exact hne h
  · omega

-- Concrete run. Owner 1 assigns worker 2 and reviewer 3, the worker delivers
-- evidence 9 and the reviewer accepts it.
example : ∃ s, Reach s ∧ s.phase = Phase.accepted :=
  ⟨_, Reach.step
    (Reach.step (Reach.init 1 2 3 1 (by decide) (by decide))
      (Step.deliver 2 1 1 9 (by decide)))
    (Step.accept 3 1 1 9 true (by decide)), rfl⟩

-- Concrete refusal. The owner is not the reviewer, so the owner cannot accept.
example : ¬ AcceptGuard
    { T0 1 2 3 1 with phase := Phase.pending, delivery := 9 } 1 1 1 9 true := by
  decide

end Rel

end WorkHandover
