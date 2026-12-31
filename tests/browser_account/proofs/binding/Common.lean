import AccountBinding

namespace AccountBinding.Preservation

noncomputable section
open Classical
local instance (p : Prop) : Decidable p := Classical.propDecidable p

def Running (p : State) : Prop := ¬ p.stopped
def Both (_ : State) : Prop := True
def Good (w : Valuation) : Prop := I w.s ∧ safe w

def Pres (G : State → Prop) (a : State → Action) : Prop :=
  ∀ (p : State) (w : Valuation), I p → G p → Holds w (a p) → Good w

def Cut (p : State) (i : Input) : Prop :=
  ∀ w : Valuation, Holds w (applyInput p i "none") → Good w

def post (p : State) (i : Input) (c : Change) : Valuation :=
  { s := c.after, inp := i, result := c.result, effect := c.effect
    observed := { c.observed with
      stopped := p.stopped
      owner := if ¬ observesOwner i then c.observed.owner
        else if i.op = "observeOwner" then i.rawClass else p.owner } }

theorem holds_any {w : Valuation} {a b : Action}
    (h : Holds w (.any a b)) : Holds w a ∨ Holds w b := h

theorem holds_tested {w : Valuation} {t : Prop} {a : Action}
    (h : Holds w (.all (.test t) a)) : t ∧ Holds w a := h

theorem holds_choose {α : Type} {w : Valuation} {d : QSet α} {a : α → Action}
    (h : Holds w (.choose d a)) : ∃ x : α, d x ∧ Holds w (a x) := h

theorem holds_applyInput_iff (p : State) (i : Input) (w : Valuation) :
    Holds w (applyInput p i "none") ↔
      (¬ samplesInvitation p i ∨ invitationTimeAtLeast p.inviteAge i.inviteTime) ∧
      w = post p i (AccountBinding.decide p i "none") := by
  let c : Change := AccountBinding.decide p i "none"
  change
    ((¬ samplesInvitation p i ∨ invitationTimeAtLeast p.inviteAge i.inviteTime) ∧
      w.s = c.after ∧ w.inp = i ∧ w.result = c.result ∧ w.effect = c.effect ∧
      w.observed = (post p i c).observed) ↔
    ((¬ samplesInvitation p i ∨ invitationTimeAtLeast p.inviteAge i.inviteTime) ∧
      w = post p i c)
  constructor
  · intro hw
    cases w with
    | mk s inp result effect observed =>
      change
        (¬ samplesInvitation p i ∨ invitationTimeAtLeast p.inviteAge i.inviteTime) ∧
        s = c.after ∧ inp = i ∧ result = c.result ∧ effect = c.effect ∧
        observed = (post p i c).observed at hw
      obtain ⟨guard, hs, hi, hr, he, ho⟩ := hw
      refine ⟨guard, ?_⟩
      change Valuation.mk s inp result effect observed =
        Valuation.mk c.after i c.result c.effect (post p i c).observed
      rw [hs, hi, hr, he, ho]
  · rintro ⟨guard, hw⟩
    rw [hw]
    exact ⟨guard, rfl, rfl, rfl, rfl, rfl⟩

theorem finish_cut {p : State} {i : Input} {c : Change}
    (hc : AccountBinding.decide p i "none" = c) (hg : Good (post p i c)) : Cut p i := by
  intro w hw
  have value : w = post p i (AccountBinding.decide p i "none") :=
    ((holds_applyInput_iff p i w).mp hw).2
  rw [value, hc]
  exact hg

theorem post_owner_unobserved {p : State} {i : Input} {c : Change}
    (h : ¬ observesOwner i) : (post p i c).observed.owner = c.observed.owner := by
  simp only [post, ite_eq_left h]

theorem post_owner_ordinary {p : State} {i : Input} {c : Change}
    (h : observesOwner i) (op : i.op ≠ "observeOwner") :
    (post p i c).observed.owner = p.owner := by
  have seen : ¬ ¬ observesOwner i := fun hn => hn h
  simp only [post, seen, op, ite_false]

theorem post_owner_observed {p : State} {i : Input} {c : Change}
    (h : observesOwner i) (op : i.op = "observeOwner") :
    (post p i c).observed.owner = i.rawClass := by
  have seen : ¬ ¬ observesOwner i := fun hn => hn h
  simp only [post, seen, op, ite_false, ite_true]

theorem post_observeOwner_frame {p : State} {i : Input} (c : Change)
    (h : observesOwner i) (op : i.op = "observeOwner") :
    post { p with owner := i.rawClass } i c = post p i c := by
  have seen : ¬ ¬ observesOwner i := fun hn => hn h
  simp only [post, seen, op, ite_false, ite_true]

theorem ids_cases {id : String} (h : ids id) : id = "A" ∨ id = "B" := by
  simpa [ids, setOfList] using h

theorem hashes_cases {h : String} (hh : hashes h) : h = "hashA" ∨ h = "hashB" := by
  simpa [hashes, setOfList] using hh

theorem union_singleton {α : Type} (s : QSet α) (a x : α) :
    setUnion s (setOfList [a]) x ↔ s x ∨ x = a := by
  simp [setUnion, setOfList]

theorem identity_in_range (p : State) (id : String)
    (hi : p.incarnation = 1 ∨ p.incarnation = 2) :
    identityOf p id = "A1" ∨ identityOf p id = "B1" ∨
      p.incarnation = 2 ∧ (identityOf p id = "A2" ∨ identityOf p id = "B2") := by
  rcases hi with h | h <;> by_cases a : id = "A" <;> simp [identityOf, h, a]

theorem identity_A_ne_B (p : State) : identityOf p "A" ≠ identityOf p "B" := by
  by_cases h : p.incarnation = 1 <;> simp [identityOf, h]

theorem rowAt_putRow_self {p : State} {h : String} (row : String) (hh : hashes h) :
    rowAt (putRow p h row) h = row := by
  rcases hashes_cases hh with rfl | rfl <;> simp [rowAt, putRow]

theorem rowAt_putRow_other {p : State} {h k : String} (row : String)
    (hh : hashes h) (hne : k ≠ h) :
    rowAt (putRow p h row) k = rowAt p k := by
  rcases hashes_cases hh with rfl | rfl
  · by_cases hk : k = "hashB" <;> simp [rowAt, putRow, hne, hk]
  · by_cases hk : k = "hashA" <;> simp [rowAt, putRow, hne, hk]

-- Invite age is the only field touched even when the eventual decision refuses.
theorem sample_frame (p : State) (i : Input) :
    sampleInvitationTime p i = { p with inviteAge := (sampleInvitationTime p i).inviteAge } := by
  by_cases h : ¬ samplesInvitation p i ∨ i.inviteTime = "clock_failure"
  · simp only [sampleInvitationTime, ite_eq_left h] <;> cases p <;> rfl
  · simp only [sampleInvitationTime, ite_eq_right h] <;> cases p <;> rfl

theorem sample_I {p : State} {i : Input} (hp : I p) : I (sampleInvitationTime p i) := by
  rw [sample_frame p i]
  exact hp

theorem owner_I {p : State} (owner : String) (hp : I p) : I { p with owner := owner } := hp

theorem clear_I {p : State} (hp : I p) : I { p with work := noWork } := by
  rcases hp with ⟨inc, started, commits, consumed, pendingA, pendingB, _, redLo, redHi,
    waterLo, waterHi, slot, stopped⟩
  refine ⟨inc, started, commits, consumed, pendingA, pendingB, ?_, redLo, redHi,
    waterLo, waterHi, slot, ?_⟩
  · simp [workInvariant, noWork]
  · intro h
    obtain ⟨a, b, _, provisional, live⟩ := stopped h
    exact ⟨a, b, rfl, provisional, live⟩

theorem cancel_I {p : State} (hp : I p) : I (cancelWork p) := by
  rcases hp with ⟨inc, started, commits, consumed, _, _, _, redLo, redHi,
    waterLo, waterHi, slot, stopped⟩
  refine ⟨inc, started, commits, consumed, ?_, ?_, ?_, redLo, redHi,
    waterLo, waterHi, slot, ?_⟩
  · simp [pendingInvariant, pending, cancelWork, noCeremony]
  · simp [pendingInvariant, pending, cancelWork, noCeremony]
  · simp [workInvariant, cancelWork, noWork]
  · intro h
    obtain ⟨_, _, _, provisional, live⟩ := stopped h
    exact ⟨rfl, rfl, rfl, provisional, live⟩

private theorem work_slot_frame (p : State) (s : Slot) (hw : workInvariant p)
    (empty : p.slot.phase = "empty" → s.phase = "empty") :
    workInvariant { p with slot := s } := by
  unfold workInvariant at hw ⊢
  by_cases idle : p.work.phase = "idle"
  · simpa only [idle, ite_true] using hw
  · simp only [idle, ite_false] at hw ⊢
    obtain ⟨id, kind, inc, used, order, reserved⟩ := hw
    refine ⟨id, kind, inc, used, order, ?_⟩
    intro hr
    obtain ⟨oldEmpty, hash, positive, current⟩ := reserved hr
    exact ⟨empty oldEmpty, hash, positive, current⟩

theorem owned_at {p : State} {h : String} (hp : I p) (hh : hashes h) :
    rowAt p h = "owned" ↔ p.slot.hash = h ∧ p.slot.phase ≠ "empty" := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, ⟨rowA, rowB, _⟩, _⟩ := hp
  rcases hashes_cases hh with rfl | rfl
  · simpa [rowAt] using rowA
  · simpa [rowAt] using rowB

theorem retire_I {p : State} (hp : I p) (hne : p.slot.phase ≠ "empty") : I (retire p) := by
  rcases hp with ⟨inc, started, commits, consumed, pendingA, pendingB, work, redLo, redHi,
    waterLo, waterHi, ⟨rowA, rowB, slot⟩, stopped⟩
  refine ⟨inc, started, commits, consumed, pendingA, pendingB, ?_, redLo, redHi,
    waterLo, waterHi, ?_, ?_⟩
  · exact work_slot_frame p { p.slot with phase := "retired" } work
      (fun h => (hne h).elim)
  · simp only [hne, ite_false] at slot
    obtain ⟨_, hash, current, positive, bounded, history⟩ := slot
    have a : p.rowA = "owned" ↔ p.slot.hash = "hashA" := by simpa [hne] using rowA
    have b : p.rowB = "owned" ↔ p.slot.hash = "hashB" := by simpa [hne] using rowB
    change
      (p.rowA = "owned" ↔ p.slot.hash = "hashA" ∧ "retired" ≠ "empty") ∧
      (p.rowB = "owned" ↔ p.slot.hash = "hashB" ∧ "retired" ≠ "empty") ∧
      (if "retired" = "empty" then ({ p.slot with phase := "retired" } : Slot) = noSlot
       else ("retired" = "provisional" ∨ "retired" = "live" ∨ "retired" = "retired") ∧
         hashes p.slot.hash ∧ p.slot.lease.incarnation = p.incarnation ∧
         0 < p.slot.lease.slotId ∧ p.slot.lease.slotId ≤ p.highWater ∧ ∃ id, p.started id)
    simpa [a, b] using
      (show hashes p.slot.hash ∧ p.slot.lease.incarnation = p.incarnation ∧
         0 < p.slot.lease.slotId ∧ p.slot.lease.slotId ≤ p.highWater ∧ ∃ id, p.started id from
        ⟨hash, current, positive, bounded, history⟩)
  · intro hs
    obtain ⟨a, b, w, _, _⟩ := stopped hs
    exact ⟨a, b, w, by simp [retire], by simp [retire]⟩

theorem erase_row {p : State} (hp : I p) (hne : p.slot.phase ≠ "empty") :
    rowAt (eraseOwned p) p.slot.hash = "absent" := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, ⟨_, _, slot⟩, _⟩ := hp
  simp only [hne, ite_false] at slot
  have hh : hashes p.slot.hash := slot.2.1
  rcases hashes_cases hh with ha | hb
  · simp [eraseOwned, rowAt, putRow, ha]
  · simp [eraseOwned, rowAt, putRow, hb]

theorem erase_I {p : State} (hp : I p) (hne : p.slot.phase ≠ "empty") : I (eraseOwned p) := by
  rcases hp with ⟨inc, started, commits, consumed, pendingA, pendingB, work, redLo, redHi,
    waterLo, waterHi, ⟨rowA, rowB, slot⟩, stopped⟩
  simp only [hne, ite_false] at slot
  have frame : workInvariant { p with slot := noSlot } :=
    work_slot_frame p noSlot work (fun _ => rfl)
  rcases hashes_cases slot.2.1 with ha | hb
  · have b : p.rowB ≠ "owned" := by simpa [ha] using rowB
    have erased : eraseOwned p = { p with rowA := "absent", slot := noSlot } := by
      simp [eraseOwned, putRow, ha]
    rw [erased]
    refine ⟨inc, started, commits, consumed, pendingA, pendingB, frame, redLo, redHi,
      waterLo, waterHi, ?_, ?_⟩
    · simpa [slotInvariant, noSlot] using b
    · intro h
      obtain ⟨a, b, w, _, _⟩ := stopped h
      exact ⟨a, b, w, by simp [noSlot], by simp [noSlot]⟩
  · have a : p.rowA ≠ "owned" := by simpa [hb] using rowA
    have erased : eraseOwned p = { p with rowB := "absent", slot := noSlot } := by
      simp [eraseOwned, putRow, hb]
    rw [erased]
    refine ⟨inc, started, commits, consumed, pendingA, pendingB, frame, redLo, redHi,
      waterLo, waterHi, ?_, ?_⟩
    · simpa [slotInvariant, noSlot] using a
    · intro h
      obtain ⟨a, b, w, _, _⟩ := stopped h
      exact ⟨a, b, w, by simp [noSlot], by simp [noSlot]⟩

-- State-only conjuncts of safe follow from I. These fields are the conditions
-- that still depend on the input, result, effect or pre-write observations.
structure Events (w : Valuation) : Prop where
  repeatCeremony : repeatCeremonySafe w
  redemption : w.effect ≠ "enrolled" ∨ w.observed.priorRedemptions = 0
  deadline : equalDeadlineSafe w
  invitation : equalInvitationSafe w
  subject : changedSubjectSafe w
  counter : staleCountSafe w
  cookie : cookieReentrySafe w
  login : registerLoginSafe w
  lease : reuseSlotSafe w
  reservation : wrapSlotSafe w
  eviction : evictLiveSafe w
  logout : reviveLogoutSafe w
  commit : ¬ didCommit w ∨
    (w.observed.took ∧ w.observed.owner = "exact" ∧ ¬ w.observed.stopped ∧
      w.inp.lease.incarnation = w.observed.incarnation ∧
      w.inp.storeLock = "acquired" ∧ w.inp.hostLock = "acquired")
  enrollment : w.effect ≠ "enrolled" ∨
    (w.observed.invite = "exact" ∧ w.observed.liveSubject.uuid = "U" ∧
      w.observed.liveSubject.enabled ∧ w.inp.population ≠ "full")
  insertion : setOfList ["row_inserted", "insertion_debt"] w.effect →
    w.observed.slot.phase = "empty" ∧ w.observed.row = "absent" ∧
    w.observed.owner = "exact" ∧ ¬ w.observed.stopped ∧ w.inp.sessionTime = "before" ∧
    sameKey w.observed.verified w.observed.liveSubject ∧ 0 < w.inp.lease.slotId ∧
    w.s.committed (identityOf w.s w.inp.ceremonyId) ∧ w.inp.population ≠ "full" ∧
    w.inp.storeLock = "acquired" ∧ w.inp.dbLock = "acquired" ∧ w.inp.hostLock = "acquired"
  abort : w.result ≠ "aborted_clean" ∨
    (rowAt w.s w.inp.hash = "absent" ∧ w.s.slot.phase = "empty")
  activation : deliveryBeforeActivation w
  stickyStop : (w.observed.stopped ∧ w.inp.op ≠ "restart") → w.s.stopped
  acquiredOnStop : (¬ w.observed.stopped ∧ w.s.stopped) → w.inp.hostLock = "acquired"
  observedLoss : (w.inp.hostLock = "acquired" ∧
    setOfList ["replaced", "missing", "uncertain"] w.observed.owner) →
    w.s.stopped ∧ w.result = "authority_lost"

theorem good_of_events {w : Valuation} (hp : I w.s) (e : Events w) : Good w := by
  refine ⟨hp, ?_⟩
  rcases hp with ⟨_, _, commits, consumed, _, _, _, _, redHi, waterLo, waterHi,
    ⟨rowA, rowB, slot⟩, stopped⟩
  have limits : w.s.slot.phase = "empty" ∨
      (0 < w.s.slot.lease.slotId ∧ w.s.slot.lease.slotId ≤ w.s.highWater ∧
        w.s.slot.lease.incarnation = w.s.incarnation) := by
    by_cases h : w.s.slot.phase = "empty"
    · exact Or.inl h
    · simp only [h, ite_false] at slot
      obtain ⟨_, _, current, positive, bounded, _⟩ := slot
      exact Or.inr ⟨positive, bounded, current⟩
  have cleanup : w.s.stopped →
      (w.s.ceremonyA = noCeremony ∧ w.s.ceremonyB = noCeremony) ∧ w.s.work = noWork := by
    intro h
    obtain ⟨a, b, work, _, _⟩ := stopped h
    exact ⟨⟨a, b⟩, work⟩
  have stoppedSlot : ¬ w.s.stopped ∨ ¬ setOfList ["provisional", "live"] w.s.slot.phase := by
    by_cases h : w.s.stopped
    · obtain ⟨_, _, _, provisional, live⟩ := stopped h
      exact Or.inr (by simp [setOfList, provisional, live])
    · exact Or.inl h
  exact ⟨e.repeatCeremony, ⟨redHi, e.redemption⟩, e.deadline, e.invitation, e.subject,
    e.counter, e.cookie, e.login, e.lease, e.reservation, e.eviction, e.logout,
    ⟨commits, consumed, e.commit, e.enrollment⟩,
    ⟨propext rowA, propext rowB, limits, e.insertion, e.abort⟩, e.activation,
    ⟨e.stickyStop, e.acquiredOnStop, e.observedLoss, cleanup⟩,
    ⟨waterLo, waterHi⟩, stoppedSlot⟩

private theorem stop_I {p : State} (hp : I p)
    (a : p.ceremonyA = noCeremony) (b : p.ceremonyB = noCeremony)
    (work : p.work = noWork) (provisional : p.slot.phase ≠ "provisional")
    (live : p.slot.phase ≠ "live") : I { p with stopped := True } := by
  rcases hp with ⟨inc, started, commits, consumed, pendingA, pendingB, wi, redLo, redHi,
    waterLo, waterHi, slot, _⟩
  exact ⟨inc, started, commits, consumed, pendingA, pendingB, wi, redLo, redHi,
    waterLo, waterHi, slot, fun _ => ⟨a, b, work, provisional, live⟩⟩

private theorem loss_state (p : State) (hp : I p) : I (latchOwnerLoss p).after := by
  have cancelled : I (cancelWork p) := cancel_I hp
  by_cases project : setOfList ["live", "provisional"] p.slot.phase
  · have nonempty : p.slot.phase ≠ "empty" := by
      intro he
      simp [he, setOfList] at project
    have retired : I (retire (cancelWork p)) := retire_I cancelled nonempty
    -- Retirement changes only the slot, so the stopped update commutes with it.
    simpa only [latchOwnerLoss, emit, ite_eq_left project, retire] using
      (stop_I retired rfl rfl rfl (by simp [retire]) (by simp [retire]))
  · have phase : p.slot.phase ≠ "live" ∧ p.slot.phase ≠ "provisional" := by
      simpa [setOfList] using project
    simpa only [latchOwnerLoss, emit, ite_eq_right project] using
      (stop_I cancelled rfl rfl rfl phase.2 phase.1)

private theorem loss_events (w : Valuation) (result : w.result = "authority_lost")
    (effect : w.effect = "retired" ∨ w.effect = "none")
    (stopped : w.s.stopped) (host : w.inp.hostLock = "acquired") : Events w := by
  rcases effect with e | e <;> constructor <;>
    simp [repeatCeremonySafe, equalDeadlineSafe, equalInvitationSafe, changedSubjectSafe,
      staleCountSafe, cookieReentrySafe, registerLoginSafe, reuseSlotSafe, wrapSlotSafe,
      evictLiveSafe, reviveLogoutSafe, deliveryBeforeActivation, didCommit, setOfList,
      result, e, stopped, host]

theorem loss_ok {p : State} {i : Input}
    (hp : I p) (ho : observesOwner i) : Good (post p i (latchOwnerLoss p)) := by
  apply good_of_events (loss_state p hp)
  apply loss_events
  · rfl
  · by_cases h : setOfList ["live", "provisional"] p.slot.phase <;>
      simp [post, latchOwnerLoss, emit, h]
  · by_cases h : setOfList ["live", "provisional"] p.slot.phase <;>
      simp [post, latchOwnerLoss, emit, h, retire]
  · exact ho.1

theorem decide_pin {p : State} {i : Input}
    (h : i.op = "replaceOwner" ∨ i.op = "observeOwner") :
    AccountBinding.decide p i "none" = pinDecision p i := by
  simp only [AccountBinding.decide, h, ite_true]

theorem observed_pin_loss_cut {p : State} {i : Input} (hp : I p)
    (op : i.op = "observeOwner") (seen : observesOwner i) (loss : i.rawClass ≠ "exact") :
    Cut p i := by
  let sampled : State := { p with owner := i.rawClass }
  have h : i.op = "observeOwner" ∧ i.rawClass ≠ "exact" := ⟨op, loss⟩
  apply finish_cut (c := latchOwnerLoss sampled)
  · rw [decide_pin (Or.inr op)]
    simp only [pinDecision, ite_eq_left h] <;> rfl
  · rw [← post_observeOwner_frame (latchOwnerLoss sampled) seen op]
    exact loss_ok (owner_I i.rawClass hp) seen

-- The ordinary loss branch is checked before any operation-specific dispatch.
theorem ordinary_cut {p : State} {i : Input} (hp : I p)
    (notPin : ¬ (i.op = "replaceOwner" ∨ i.op = "observeOwner"))
    (next : ¬ (observesOwner i ∧ p.owner ≠ "exact") → Cut p i) : Cut p i := by
  by_cases loss : observesOwner i ∧ p.owner ≠ "exact"
  · exact finish_cut (c := latchOwnerLoss p)
      (by simp only [AccountBinding.decide, ite_eq_right notPin, ite_eq_left loss])
      (loss_ok hp loss.1)
  · exact next loss

#print axioms holds_any
#print axioms holds_tested
#print axioms holds_choose
#print axioms holds_applyInput_iff
#print axioms finish_cut
#print axioms post_owner_unobserved
#print axioms post_owner_ordinary
#print axioms post_owner_observed
#print axioms post_observeOwner_frame
#print axioms ids_cases
#print axioms hashes_cases
#print axioms union_singleton
#print axioms identity_in_range
#print axioms identity_A_ne_B
#print axioms rowAt_putRow_self
#print axioms rowAt_putRow_other
#print axioms sample_frame
#print axioms sample_I
#print axioms owner_I
#print axioms clear_I
#print axioms cancel_I
#print axioms owned_at
#print axioms retire_I
#print axioms erase_row
#print axioms erase_I
#print axioms good_of_events
#print axioms loss_ok
#print axioms decide_pin
#print axioms observed_pin_loss_cut
#print axioms ordinary_cut

end
end AccountBinding.Preservation
