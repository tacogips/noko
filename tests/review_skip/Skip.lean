namespace ReviewSkip

-- Abstract durable review convergence with an operator skip. The history ghosts
-- count committed skips and rejections and keep the rejected sets since the last
-- pass, newest first, with skips erased. This proves the abstract decisions
-- only. It does not attest the Odin code.

structure S where
  visits : Nat
  streak : Nat
  prev : Option Nat
  suffix : List Nat     -- rejected sets since the last pass
  skips : Nat
  rejects : Nat
  claim : Nat
  content : Nat
  pending : Nat         -- 0 verify, 1 review, 2 repair, 3 accept
  verified : Bool
  approved : Bool
  frozen : Bool
  published : Bool
  stop : Nat            -- 0 none, 1 cap, 2 repeat, 3 tree changed

def init : S :=
  { visits := 0, streak := 0, prev := none, suffix := [], skips := 0, rejects := 0,
    claim := 1, content := 0, pending := 0, verified := false, approved := false,
    frozen := false, published := false, stop := 0 }

-- Length of the leading run of equal sets.
def lead : List Nat → Nat
  | [] => 0
  | [_] => 1
  | x :: y :: ys => if x = y then lead (y :: ys) + 1 else 1

theorem lead_cons (x : Nat) (l : List Nat) :
    lead (x :: l) = if l.head? = some x then lead l + 1 else 1 := by
  cases l with
  | nil => simp [lead]
  | cons y ys =>
    by_cases h : x = y
    · subst h; simp [lead]
    · have h' : ¬ y = x := fun e => h e.symm
      simp [lead, h, h']

def skipped (s : S) : S :=
  { s with visits := s.visits + 1,
           skips := s.skips + 1,
           frozen := decide (4 ≤ s.visits + 1),
           stop := if 4 ≤ s.visits + 1 then 1 else 0 }

def extended (s : S) (x : Nat) : Nat := if s.prev = some x then s.streak + 1 else 1

def rejected (s : S) (x : Nat) : S :=
  { s with visits := s.visits + 1, rejects := s.rejects + 1,
           streak := extended s x, prev := some x, suffix := x :: s.suffix,
           pending := 2, verified := false, approved := false,
           frozen := decide (4 ≤ s.visits + 1 ∨ 2 ≤ extended s x),
           stop := if 4 ≤ s.visits + 1 then 1 else if 2 ≤ extended s x then 2 else 0 }

inductive Step : S → S → Prop where
  | claim {s : S} (hf : s.frozen = false) : Step s { s with claim := s.claim + 1 }
  | skip {s : S} (hf : s.frozen = false) (hpend : s.pending = 1) (hver : s.verified = true)
      (happ : s.approved = false) : Step s (skipped s)
  | reject {s : S} (x : Nat) (hf : s.frozen = false) (hpend : s.pending = 1)
      (hver : s.verified = true) : Step s (rejected s x)
  | verify {s : S} (hf : s.frozen = false) (hpend : s.pending = 0) :
      Step s { s with pending := 1, verified := true }
  | repair {s : S} (hf : s.frozen = false) (hpend : s.pending = 2) :
      Step s { s with pending := 0, content := s.content + 1, verified := false, approved := false }
  | pass {s : S} (hf : s.frozen = false) (hpend : s.pending = 1) (hver : s.verified = true) :
      Step s { s with pending := 3, approved := true, streak := 0, prev := none, suffix := [] }
  | invalidate {s : S} (hf : s.frozen = false) :
      Step s { s with frozen := true, verified := false, approved := false, stop := 3 }
  | refuse {s : S} : Step s s
  | recover {s : S} (hf : s.frozen = false) : Step s s
  | accept {s : S} (hf : s.frozen = false) (hpend : s.pending = 3) (hver : s.verified = true)
      (happ : s.approved = true) : Step s { s with published := true, frozen := true }

inductive Reach : S → Prop where
  | start : Reach init
  | next {s s' : S} : Reach s → Step s s' → Reach s'

def Inv (s : S) : Prop :=
  s.visits = s.skips + s.rejects ∧
  s.streak = lead s.suffix ∧
  s.prev = s.suffix.head? ∧
  s.visits ≤ 4 ∧
  (s.frozen = false → s.visits < 4 ∧ s.streak < 2) ∧
  (s.published = true → s.frozen = true ∧ s.verified = true ∧ s.approved = true) ∧
  (s.stop = 1 → s.visits = 4)

theorem inv_init : Inv init := by
  refine ⟨rfl, rfl, rfl, Nat.zero_le _, fun _ => ⟨?_, ?_⟩, ?_, ?_⟩
  · show 0 < 4; omega
  · show 0 < 2; omega
  · intro h; exact Bool.noConfusion (show false = true from h)
  · intro h; exact absurd (show (0 : Nat) = 1 from h) (by omega)

theorem inv_step {s s' : S} (h : Inv s) (st : Step s s') : Inv s' := by
  obtain ⟨hv, hs, hp, hb, hopen, hpub, hcap⟩ := h
  have unpublished : s.frozen = false → s.published = false := by
    intro hf
    cases hc : s.published with
    | false => rfl
    | true =>
      have frozen := (hpub hc).1
      rw [hf] at frozen
      exact Bool.noConfusion frozen
  have silent : ∀ (p : Prop), s.frozen = false → s.published = true → p := by
    intro p hf hx
    rw [unpublished hf] at hx
    exact Bool.noConfusion hx
  cases st with
  | claim hf => exact ⟨hv, hs, hp, hb, hopen, hpub, hcap⟩
  | skip hf hpend hver happ =>
    have ⟨h4, h2⟩ := hopen hf
    refine ⟨?_, hs, hp, ?_, ?_, ?_, ?_⟩
    · show s.visits + 1 = s.skips + 1 + s.rejects; omega
    · show s.visits + 1 ≤ 4; omega
    · intro hfr
      have below : ¬ 4 ≤ s.visits + 1 := of_decide_eq_false hfr
      exact ⟨by show s.visits + 1 < 4; omega, h2⟩
    · exact silent _ hf
    · intro hx
      show s.visits + 1 = 4
      by_cases c : 4 ≤ s.visits + 1
      · omega
      · change (if 4 ≤ s.visits + 1 then 1 else 0) = 1 at hx
        rw [ite_eq_right_of_eq_false _ _ (eq_false c)] at hx
        omega
  | reject x hf hpend hver =>
    have ⟨h4, _⟩ := hopen hf
    refine ⟨?_, ?_, rfl, ?_, ?_, ?_, ?_⟩
    · show s.visits + 1 = s.skips + (s.rejects + 1); omega
    · show extended s x = lead (x :: s.suffix)
      unfold extended
      rw [lead_cons, hp, hs]
    · show s.visits + 1 ≤ 4; omega
    · intro hfr
      have below : ¬ (4 ≤ s.visits + 1 ∨ 2 ≤ extended s x) := of_decide_eq_false hfr
      exact ⟨Nat.lt_of_not_le (fun c => below (Or.inl c)), Nat.lt_of_not_le (fun c => below (Or.inr c))⟩
    · exact silent _ hf
    · intro hx
      show s.visits + 1 = 4
      by_cases c : 4 ≤ s.visits + 1
      · omega
      · change (if 4 ≤ s.visits + 1 then 1 else if 2 ≤ extended s x then 2 else 0) = 1 at hx
        rw [ite_eq_right_of_eq_false _ _ (eq_false c)] at hx
        split at hx <;> omega
  | verify hf hpend => exact ⟨hv, hs, hp, hb, hopen, silent _ hf, hcap⟩
  | repair hf hpend => exact ⟨hv, hs, hp, hb, hopen, silent _ hf, hcap⟩
  | pass hf hpend hver =>
    refine ⟨hv, rfl, rfl, hb, fun _ => ⟨(hopen hf).1, ?_⟩, silent _ hf, hcap⟩
    show 0 < 2; omega
  | invalidate hf =>
    refine ⟨hv, hs, hp, hb, fun c => Bool.noConfusion (show true = false from c), silent _ hf, ?_⟩
    intro c
    exact absurd (show (3 : Nat) = 1 from c) (by omega)
  | refuse => exact ⟨hv, hs, hp, hb, hopen, hpub, hcap⟩
  | recover hf => exact ⟨hv, hs, hp, hb, hopen, hpub, hcap⟩
  | accept hf hpend hver happ =>
    exact ⟨hv, hs, hp, hb, fun c => Bool.noConfusion (show true = false from c),
      fun _ => ⟨rfl, hver, happ⟩, hcap⟩

theorem reach_inv {s : S} (r : Reach s) : Inv s := by
  induction r with
  | start => exact inv_init
  | next _ st ih => exact inv_step ih st

theorem visits_account {s : S} (r : Reach s) : s.visits = s.skips + s.rejects ∧ s.visits ≤ 4 :=
  ⟨(reach_inv r).1, (reach_inv r).2.2.2.1⟩

theorem streak_is_suffix {s : S} (r : Reach s) : s.streak = lead s.suffix :=
  (reach_inv r).2.1

theorem skip_preserves (s : S) :
    (skipped s).streak = s.streak ∧ (skipped s).prev = s.prev ∧ (skipped s).suffix = s.suffix ∧
    (skipped s).verified = s.verified ∧ (skipped s).approved = s.approved :=
  ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem skip_never_publishes (s : S) : (skipped s).published = s.published := rfl

theorem cap_priority (s : S) (x : Nat) (h : 4 ≤ s.visits + 1) : (rejected s x).stop = 1 := by
  show (if 4 ≤ s.visits + 1 then 1 else if 2 ≤ extended s x then 2 else 0) = 1
  rw [ite_eq_left_of_eq_true _ _ (eq_true h)]

-- A sink needs a current proof and a current approval.
theorem publication_sound {s : S} (r : Reach s) (h : s.published = true) :
    s.frozen = true ∧ s.verified = true ∧ s.approved = true :=
  (reach_inv r).2.2.2.2.2.1 h

end ReviewSkip

#print axioms ReviewSkip.inv_step
#print axioms ReviewSkip.reach_inv
#print axioms ReviewSkip.visits_account
#print axioms ReviewSkip.streak_is_suffix
#print axioms ReviewSkip.skip_preserves
#print axioms ReviewSkip.skip_never_publishes
#print axioms ReviewSkip.cap_priority
#print axioms ReviewSkip.publication_sound
