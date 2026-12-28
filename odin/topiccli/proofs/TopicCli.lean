-- Proofs for the pure command decisions of `odin/topiccli`:
--   1. A write is accepted only for a write action with exact local consent:
--      profile local, target local, an operation naming this very action,
--      the write switch and a present expected version. Create observes zero.
--   2. Each missing or mismatched part denies. Reads are never writes.
--   3. An accepted write builds a command whose key names the request bot and
--      topic and carries the required version. A denial builds nothing.
--   4. A cursor selects history only when its bot and topic both equal the
--      explicit selectors. A crossed bot or a crossed topic selects nothing.
--   5. An expired cursor restarts at oldest minus one, which is not expired.
-- Action numbers follow the Odin enum: 0 list, 1 show, 2 create through 11
-- archive, 12 set-policy, 13 activity. This covers the decision predicate only. Policy,
-- revocation and storage stay with Topics.lean and the real files.
-- No holes, no new axioms.

namespace TopicCli

/-! ## 1. Write consent -/

structure Req where
  action : Nat
  profileLocal : Bool
  targetLocal : Bool
  opAction : Option Nat
  writeFlag : Bool
  expected : Option Nat

abbrev Spec (r : Req) : Prop :=
  (2 ≤ r.action ∧ r.action ≤ 12) ∧ r.profileLocal = true ∧ r.targetLocal = true ∧
  r.opAction = some r.action ∧ r.writeFlag = true ∧ r.expected.isSome = true ∧
  (r.action = 2 → r.expected = some 0)

def consentOk (r : Req) : Bool :=
  if Spec r then true else false

theorem consent_sound (r : Req) (h : consentOk r = true) : Spec r := by
  unfold consentOk at h
  split at h
  · rename_i hc
    exact hc
  · cases h

theorem consent_complete (r : Req) (h : Spec r) : consentOk r = true := by
  unfold consentOk
  split
  · rfl
  · rename_i hn
    exact absurd h hn

theorem write_decision_is_exact (r : Req) (h : consentOk r = true) :
    (2 ≤ r.action ∧ r.action ≤ 12) ∧ r.profileLocal = true ∧ r.targetLocal = true ∧
    r.opAction = some r.action ∧ r.writeFlag = true ∧ ∃ v, r.expected = some v := by
  obtain ⟨h1, h2, h3, h4, h5, h6, _⟩ := consent_sound r h
  refine ⟨h1, h2, h3, h4, h5, ?_⟩
  cases he : r.expected with
  | none =>
    rw [he] at h6
    simp at h6
  | some v => exact ⟨v, rfl⟩

/-! ## 2. Each missing part denies -/

theorem profile_must_be_local (r : Req) (h : r.profileLocal = false) : consentOk r = false := by
  cases hb : consentOk r with
  | false => rfl
  | true =>
    obtain ⟨_, h2, _⟩ := consent_sound r hb
    rw [h] at h2
    simp at h2

theorem target_must_be_local (r : Req) (h : r.targetLocal = false) : consentOk r = false := by
  cases hb : consentOk r with
  | false => rfl
  | true =>
    obtain ⟨_, _, h3, _⟩ := consent_sound r hb
    rw [h] at h3
    simp at h3

theorem write_switch_required (r : Req) (h : r.writeFlag = false) : consentOk r = false := by
  cases hb : consentOk r with
  | false => rfl
  | true =>
    obtain ⟨_, _, _, _, h5, _⟩ := consent_sound r hb
    rw [h] at h5
    simp at h5

theorem operation_mismatch_denied (r : Req) (h : r.opAction ≠ some r.action) :
    consentOk r = false := by
  cases hb : consentOk r with
  | false => rfl
  | true =>
    obtain ⟨_, _, _, h4, _⟩ := consent_sound r hb
    exact absurd h4 h

theorem missing_version_denied (r : Req) (h : r.expected = none) : consentOk r = false := by
  cases hb : consentOk r with
  | false => rfl
  | true =>
    obtain ⟨_, _, _, _, _, h6, _⟩ := consent_sound r hb
    rw [h] at h6
    simp at h6

theorem create_requires_zero (r : Req) (h : consentOk r = true) (hc : r.action = 2) :
    r.expected = some 0 := by
  obtain ⟨_, _, _, _, _, _, h7⟩ := consent_sound r h
  exact h7 hc

theorem read_is_never_a_write (r : Req) (h : r.action < 2 ∨ 12 < r.action) :
    consentOk r = false := by
  cases hb : consentOk r with
  | false => rfl
  | true =>
    obtain ⟨h1, _⟩ := consent_sound r hb
    exfalso
    omega

/-! ## 3. The command keeps the request scope -/

structure Key where
  bot : Nat
  topic : Nat
  rev : Nat

structure Cmd where
  bot : Nat
  target : Nat
  key : Key

def command (bot topic : Nat) (r : Req) : Option Cmd :=
  if consentOk r = true then
    match r.expected with
    | some v => some { bot := bot, target := topic, key := { bot := bot, topic := topic, rev := v } }
    | none => none
  else none

theorem command_scope_exact (bot topic : Nat) (r : Req) (c : Cmd)
    (h : command bot topic r = some c) :
    c.key.bot = c.bot ∧ c.key.topic = c.target ∧ consentOk r = true := by
  unfold command at h
  split at h
  · rename_i hc
    split at h
    · injection h with h
      subst h
      exact ⟨rfl, rfl, hc⟩
    · cases h
  · cases h

theorem command_carries_version (bot topic : Nat) (r : Req) (c : Cmd)
    (h : command bot topic r = some c) : r.expected = some c.key.rev := by
  unfold command at h
  split at h
  · split at h
    · rename_i v hv
      injection h with h
      subst h
      exact hv
    · cases h
  · cases h

theorem denial_builds_nothing (bot topic : Nat) (r : Req) (h : consentOk r = false) :
    command bot topic r = none := by
  unfold command
  simp [h]

/-! ## 4. Cursor scope -/

structure Cur where
  reqBot : Nat
  reqTopic : Nat
  curBot : Nat
  curTopic : Nat
  after : Nat

def scopeOk (c : Cur) : Bool :=
  if c.curBot = c.reqBot ∧ c.curTopic = c.reqTopic then true else false

def selects (c : Cur) : Option Nat :=
  if scopeOk c = true then some c.after else none

theorem scope_sound (c : Cur) (h : scopeOk c = true) :
    c.curBot = c.reqBot ∧ c.curTopic = c.reqTopic := by
  unfold scopeOk at h
  split at h
  · rename_i hc
    exact hc
  · cases h

theorem selection_implies_scope (c : Cur) (n : Nat) (h : selects c = some n) :
    c.curBot = c.reqBot ∧ c.curTopic = c.reqTopic ∧ n = c.after := by
  unfold selects at h
  split at h
  · rename_i hs
    injection h with h
    have hc := scope_sound c hs
    exact ⟨hc.1, hc.2, h.symm⟩
  · cases h

theorem crossed_bot_cannot_select (c : Cur) (h : c.curBot ≠ c.reqBot) : selects c = none := by
  unfold selects
  split
  · rename_i hs
    exact absurd (scope_sound c hs).1 h
  · rfl

theorem crossed_topic_cannot_select (c : Cur) (h : c.curTopic ≠ c.reqTopic) :
    selects c = none := by
  unfold selects
  split
  · rename_i hs
    exact absurd (scope_sound c hs).2 h
  · rfl

/-! ## 5. Expired cursors restart explicitly -/

def expired (after oldest : Nat) : Prop := after + 1 < oldest

theorem restart_is_not_expired (oldest : Nat) (h : 1 ≤ oldest) : ¬ expired (oldest - 1) oldest := by
  unfold expired
  omega

theorem older_cursor_is_expired (after oldest : Nat) (h : after + 1 < oldest) : expired after oldest := h

/-! ## Positive and negative witnesses -/

example : consentOk (Req.mk 5 true true (some 5) true (some 1)) = true := by decide

example : consentOk (Req.mk 2 true true (some 2) true (some 0)) = true := by decide

example : consentOk (Req.mk 2 true true (some 2) true (some 1)) = false := by decide

example : consentOk (Req.mk 5 true true (some 6) true (some 1)) = false := by decide

example : consentOk (Req.mk 5 true true (some 5) false (some 1)) = false := by decide

example : consentOk (Req.mk 5 true true (some 5) true none) = false := by decide

example : consentOk (Req.mk 1 true true (some 1) true (some 1)) = false := by decide

example : selects { reqBot := 42, reqTopic := 7, curBot := 42, curTopic := 7, after := 3 } = some 3 := by
  decide

example : selects { reqBot := 42, reqTopic := 7, curBot := 43, curTopic := 7, after := 3 } = none := by
  decide

example : selects { reqBot := 42, reqTopic := 7, curBot := 42, curTopic := 8, after := 3 } = none := by
  decide

/-! A permission registration carries one exact Park identity. A resolution
records only an observed Answer for that identity. The cursor is a read position. -/

structure ParkIdentity where
  directory : Nat
  bot : Nat
  topic : Nat
  task : Nat
  generation : Nat
  run : Nat
  question : Nat
  revision : Nat
  policy : Nat
  packet : Nat
  deriving DecidableEq

structure CommittedAnswer where
  park : ParkIdentity
  revision : Nat
  value : Bool
  deriving DecidableEq

def project (pin : ParkIdentity) (previous evidence : Option CommittedAnswer)
    (_cursor : Nat) : Option CommittedAnswer :=
  match previous, evidence with
  | some recorded, _ => some recorded
  | none, some observed =>
      if observed.park = pin ∧ pin.revision < observed.revision then some observed else none
  | none, none => none

theorem permission_projection_requires_evidence (pin : ParkIdentity)
    (evidence : Option CommittedAnswer) (answer : CommittedAnswer) (cursor : Nat)
    (h : project pin none evidence cursor = some answer) :
    evidence = some answer ∧ answer.park = pin ∧ pin.revision < answer.revision := by
  cases evidence with
  | none => simp [project] at h
  | some observed =>
    by_cases exactPin : observed.park = pin ∧ pin.revision < observed.revision
    · have eq : observed = answer := by simpa [project, exactPin] using h
      subst answer
      exact ⟨rfl, exactPin⟩
    · simp [project, exactPin] at h

theorem permission_duplicate_is_inert (pin : ParkIdentity) (previous : CommittedAnswer)
    (evidence : Option CommittedAnswer) (cursor : Nat) :
    project pin (some previous) evidence cursor = some previous := by
  cases evidence <;> rfl

theorem permission_projection_unique (pin : ParkIdentity)
    (old fresh : Option CommittedAnswer) (answer : CommittedAnswer) (a b : Nat)
    (h : project pin none old a = some answer) :
    project pin (project pin none old a) fresh b = some answer := by
  rw [h, permission_duplicate_is_inert]

theorem permission_cursor_independent (pin : ParkIdentity)
    (previous evidence : Option CommittedAnswer) (a b : Nat) :
    project pin previous evidence a = project pin previous evidence b := rfl

/-! Recovery can replace the reserved attempt after an Answer. The original
Park continues to identify the Answer. A replacement only moves launch
eligibility along the same ticket to the exact key issued by Recover. -/

structure ReservationKey where
  identity : Nat
  ticket : Nat
  attempt : Nat
  deriving DecidableEq

def replacement (park live next : ReservationKey) (answered dispatched : Bool) :
    Option ReservationKey :=
  if answered = true ∧ dispatched = false ∧ next.identity = park.identity ∧
     next.ticket = park.ticket ∧ live.attempt < next.attempt then some next else none

theorem permission_replacement_is_exact (park live next accepted : ReservationKey)
    (answered dispatched : Bool)
    (h : replacement park live next answered dispatched = some accepted) :
    answered = true ∧ dispatched = false ∧ accepted.identity = park.identity ∧
    accepted.ticket = park.ticket ∧ live.attempt < accepted.attempt ∧ accepted = next := by
  unfold replacement at h
  split at h
  · rename_i exactKey
    injection h with h
    subst accepted
    exact ⟨exactKey.1, exactKey.2.1, exactKey.2.2.1, exactKey.2.2.2.1, exactKey.2.2.2.2, rfl⟩
  · cases h

end TopicCli
