namespace ReviewPersist

-- Abstract durable review decision. Every flag is 0 or 1 and every revision is a
-- natural number, so each step and the invariant are linear facts over Nat.
-- A stored revision is the content revision plus one. Zero means absent.
-- This proves the abstract decision only. It does not attest the Odin code.

structure S where
  limit : Nat
  used : Nat
  claim : Nat
  content : Nat
  pending : Nat     -- 0 verify, 1 review, 2 repair, 3 accept
  verified : Nat    -- content revision plus one, or zero
  approved : Nat    -- content revision plus one, or zero
  liveKind : Nat    -- 0 none, 1 reserved, 2 dispatched
  liveClaim : Nat   -- durable generation that issued the live ticket
  sinks : Nat       -- consumed accept receipts that published
  receipt : Nat     -- claim plus one of the consumed accept receipt, or zero
  published : Nat
  uncertain : Nat
  frozen : Nat

def init (limit : Nat) : S :=
  { limit := limit, used := 0, claim := 1, content := 0, pending := 0,
    verified := 0, approved := 0, liveKind := 0, liveClaim := 0, sinks := 0,
    receipt := 0, published := 0, uncertain := 0, frozen := 0 }

-- Every step needs a running state. A frozen state is observational only.
-- A completion needs the live dispatched ticket of the current generation, so
-- the ticket closes once and a second reply finds no live ticket.
inductive Step : S → S → Prop where
  | claim {s : S} (hf : s.frozen = 0) :
      Step s { s with claim := s.claim + 1 }
  | reserve {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 0) (hu : s.used < s.limit) :
      Step s { s with used := s.used + 1, liveKind := 1, liveClaim := s.claim }
  | exhaust {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 0) (hu : s.limit ≤ s.used) :
      Step s { s with frozen := 1 }
  | dispatch {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 1) (hc : s.liveClaim = s.claim) :
      Step s { s with liveKind := 2 }
  | verify {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 2) (hc : s.liveClaim = s.claim)
      (hp : s.pending = 0) :
      Step s { s with pending := 1, verified := s.content + 1, liveKind := 0, liveClaim := 0 }
  | approve {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 2) (hc : s.liveClaim = s.claim)
      (hp : s.pending = 1) (hv : s.verified = s.content + 1) :
      Step s { s with pending := 3, approved := s.content + 1, liveKind := 0, liveClaim := 0 }
  | reject {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 2) (hc : s.liveClaim = s.claim)
      (hp : s.pending = 1) (hv : s.verified = s.content + 1) :
      Step s { s with pending := 2, verified := 0, approved := 0, liveKind := 0, liveClaim := 0 }
  | repair {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 2) (hc : s.liveClaim = s.claim)
      (hp : s.pending = 2) :
      Step s { s with pending := 0, content := s.content + 1, verified := 0, approved := 0,
                      liveKind := 0, liveClaim := 0 }
  | accept {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 2) (hc : s.liveClaim = s.claim)
      (hp : s.pending = 3)
      (hv : s.verified = s.content + 1) (ha : s.approved = s.content + 1) :
      Step s { s with published := 1, frozen := 1, sinks := s.sinks + 1, receipt := s.claim + 1,
                      liveKind := 0, liveClaim := 0 }
  | fail {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 2) (hc : s.liveClaim = s.claim) :
      Step s { s with frozen := 1, verified := 0, approved := 0, liveKind := 0, liveClaim := 0 }
  | stopQuiet {s : S} (hf : s.frozen = 0) (hk : s.liveKind ≠ 2) :
      Step s { s with frozen := 1, liveKind := 0, liveClaim := 0 }
  | stopLive {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 2) :
      Step s { s with frozen := 1, uncertain := 1, liveKind := 0, liveClaim := 0 }
  | wipeQuiet {s : S} (hf : s.frozen = 0) (hk : s.liveKind ≠ 2) :
      Step s { s with frozen := 1, verified := 0, approved := 0, liveKind := 0, liveClaim := 0 }
  | wipeLive {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 2) :
      Step s { s with frozen := 1, uncertain := 1, verified := 0, approved := 0,
                      liveKind := 0, liveClaim := 0 }
  | recoverIdle {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 0) : Step s s
  | recoverReserved {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 1) :
      Step s { s with liveClaim := s.claim }
  | recoverLost {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 2) :
      Step s { s with frozen := 1, uncertain := 1, liveKind := 0, liveClaim := 0 }
  | late {s : S} (hf : s.frozen = 0) (hc : s.liveClaim ≠ s.claim) : Step s s
  | duplicate {s : S} (hf : s.frozen = 0) (hk : s.liveKind = 0) : Step s s

inductive Reach (limit : Nat) : S → Prop where
  | start : Reach limit (init limit)
  | next {s s' : S} : Reach limit s → Step s s' → Reach limit s'

def Inv (s : S) : Prop :=
  (s.published = 0 ∨
    (s.frozen = 1 ∧ s.uncertain = 0 ∧ s.sinks = 1 ∧ s.receipt = s.claim + 1 ∧
     s.verified = s.content + 1 ∧ s.approved = s.content + 1 ∧ s.pending = 3)) ∧
  s.sinks = s.published ∧
  (s.uncertain = 0 ∨ s.frozen = 1) ∧
  s.liveClaim ≤ s.claim ∧
  (s.frozen = 0 ∨ s.liveKind = 0) ∧
  s.used ≤ s.limit ∧
  s.published ≤ 1 ∧ s.frozen ≤ 1 ∧ s.uncertain ≤ 1

theorem inv_init (limit : Nat) : Inv (init limit) := by
  unfold Inv init
  exact ⟨Or.inl rfl, rfl, Or.inl rfl, Nat.zero_le _, Or.inl rfl, Nat.zero_le _,
    Nat.zero_le _, Nat.zero_le _, Nat.zero_le _⟩

theorem inv_step {s s' : S} (h : Inv s) (st : Step s s') : Inv s' := by
  unfold Inv at h ⊢
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9⟩ := h
  cases st <;> (try dsimp only) <;>
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> omega

theorem reach_inv {limit : Nat} {s : S} (r : Reach limit s) : Inv s := by
  induction r with
  | start => exact inv_init limit
  | next _ st ih => exact inv_step ih st

-- Publication implies one consumed accept receipt of the current generation,
-- matching verified and approved revisions and no uncertainty.
theorem publication_sound {limit : Nat} {s : S} (r : Reach limit s) (hp : s.published = 1) :
    s.frozen = 1 ∧ s.uncertain = 0 ∧ s.sinks = 1 ∧ s.receipt = s.claim + 1 ∧
    s.verified = s.content + 1 ∧ s.approved = s.content + 1 ∧ s.pending = 3 := by
  have h := reach_inv r
  simp only [Inv] at h
  omega

theorem single_consumption {limit : Nat} {s : S} (r : Reach limit s) : s.sinks ≤ 1 := by
  have h := reach_inv r
  simp only [Inv] at h
  omega

theorem no_uncertain_publication {limit : Nat} {s : S} (r : Reach limit s)
    (hu : s.uncertain = 1) : s.published = 0 := by
  have h := reach_inv r
  simp only [Inv] at h
  omega

theorem owner_not_ahead {limit : Nat} {s : S} (r : Reach limit s) : s.liveClaim ≤ s.claim := by
  have h := reach_inv r
  simp only [Inv] at h
  omega

-- A step that publishes needs the live dispatched ticket of the current
-- generation and the matching verified and approved revisions.
theorem publish_inputs {s s' : S} (st : Step s s') (hn : s.published = 0)
    (hp : s'.published = 1) :
    s.frozen = 0 ∧ s.liveKind = 2 ∧ s.liveClaim = s.claim ∧ s.pending = 3 ∧
    s.verified = s.content + 1 ∧ s.approved = s.content + 1 := by
  cases st <;> (try simp only at hp) <;> omega

end ReviewPersist

#print axioms ReviewPersist.inv_step
#print axioms ReviewPersist.reach_inv
#print axioms ReviewPersist.publication_sound
#print axioms ReviewPersist.single_consumption
#print axioms ReviewPersist.no_uncertain_publication
#print axioms ReviewPersist.owner_not_ahead
#print axioms ReviewPersist.publish_inputs
