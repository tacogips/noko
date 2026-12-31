import Common

set_option warningAsError true

namespace AccountBinding.Preservation

noncomputable section
open Classical
local instance (p : Prop) : Decidable p := Classical.propDecidable p

-- Neither lane commits, maps a cookie, activates a slot, or changes stopped.
-- The reservation and insertion events below still need their pre-write facts.
private theorem insert_events (w : Valuation)
    (op : w.inp.op = "reserve" ∨ w.inp.op = "insert")
    (tag : w.effect = "none" ∨ w.effect = "slot_reserved" ∨
      w.effect = "row_inserted" ∨ w.effect = "insertion_debt")
    (eligible : w.result ≠ "successor_eligible") (abort : w.result ≠ "aborted_clean")
    (before : ¬ w.observed.stopped) (after : ¬ w.s.stopped)
    (owner : ¬ setOfList ["replaced", "missing", "uncertain"] w.observed.owner)
    (wrap : wrapSlotSafe w) (evict : evictLiveSafe w)
    (writeFacts : setOfList ["row_inserted", "insertion_debt"] w.effect →
        w.observed.slot.phase = "empty" ∧ w.observed.row = "absent" ∧
        w.observed.owner = "exact" ∧ ¬ w.observed.stopped ∧ w.inp.sessionTime = "before" ∧
        sameKey w.observed.verified w.observed.liveSubject ∧ 0 < w.inp.lease.slotId ∧
        w.s.committed (identityOf w.s w.inp.ceremonyId) ∧ w.inp.population ≠ "full" ∧
        w.inp.storeLock = "acquired" ∧ w.inp.dbLock = "acquired" ∧ w.inp.hostLock = "acquired") :
    Events w := by
  have noCommit : ¬ didCommit w := by
    rcases tag with h | h | h | h <;> simp [didCommit, setOfList, h]
  have noEnroll : w.effect ≠ "enrolled" := by
    rcases tag with h | h | h | h <;> simp [h]
  have noCounter : w.effect ≠ "counter_committed" := by
    rcases tag with h | h | h | h <;> simp [h]
  have noMatch : w.effect ≠ "lease_matched" := by
    rcases tag with h | h | h | h <;> simp [h]
  have noActivation : w.effect ≠ "activated" := by
    rcases tag with h | h | h | h <;> simp [h]
  have noStatus : w.inp.op ≠ "status" := by
    rcases op with h | h <;> simp [h]
  have noDelete : w.inp.op ≠ "deleteRow" := by
    rcases op with h | h <;> simp [h]
  exact ⟨Or.inl noCommit, Or.inl noEnroll, Or.inl noCommit, Or.inl noEnroll,
    Or.inl noCounter, Or.inl noCounter, Or.inl (Or.inl noStatus), Or.inl eligible,
    Or.inl noMatch, wrap, evict, Or.inl (Or.inl (Or.inl noDelete)),
    Or.inl noCommit, Or.inl noEnroll, writeFacts, Or.inl abort, Or.inl noActivation,
    fun h => (before h.1).elim, fun h => (after h.2).elim, fun h => (owner h.2).elim⟩

private theorem insert_refusal {p : State} {i : Input} {result : String}
    (hp : I p) (run : Running p) (op : i.op = "reserve" ∨ i.op = "insert")
    (noLoss : ¬ (observesOwner i ∧ p.owner ≠ "exact"))
    (eligible : result ≠ "successor_eligible") (abort : result ≠ "aborted_clean") :
    Good (post p i (refuseWork p result)) := by
  have noReservation : ("none" : String) ≠ "slot_reserved" := by simp
  refine good_of_events (clear_I hp) ?_
  refine insert_events _ op (Or.inl rfl) eligible abort run run ?_
    (Or.inl noReservation) (Or.inl noReservation) ?_
  · by_cases seen : observesOwner i
    · have exactOwner : p.owner = "exact" :=
        Classical.byContradiction (fun otherOwner => noLoss ⟨seen, otherOwner⟩)
      have ordinary : i.op ≠ "observeOwner" := by
        rcases op with h | h <;> simp [h]
      rw [post_owner_ordinary (c := refuseWork p result) seen ordinary, exactOwner]
      simp [setOfList]
    · rw [post_owner_unobserved (c := refuseWork p result) seen]
      change ¬ setOfList ["replaced", "missing", "uncertain"] "none"
      simp [setOfList]
  · intro write
    change setOfList ["row_inserted", "insertion_debt"] "none" at write
    simp [setOfList] at write

private theorem insert_committed_work {p : State} (wi : workInvariant p)
    (phase : p.work.phase = "committed" ∨ p.work.phase = "reserved") :
    ids p.work.ceremonyId ∧ kinds p.work.ceremony.kind ∧
      p.work.ceremony.lease.incarnation = p.incarnation ∧
      p.consumed (identityOf p p.work.ceremonyId) ∧
      p.committed (identityOf p p.work.ceremonyId) ∧
      (p.work.phase = "reserved" → p.slot.phase = "empty" ∧ hashes p.work.hash ∧
        0 < p.work.ceremony.lease.slotId ∧ p.work.ceremony.lease.slotId = p.highWater) := by
  have active : p.work.phase ≠ "idle" := by
    rcases phase with h | h <;> simp [h]
  simp only [workInvariant, active, ite_false] at wi
  obtain ⟨id, kind, inc, used, order, reserved⟩ := wi
  have committed : p.committed (identityOf p p.work.ceremonyId) := by
    rcases order with ⟨taken, _⟩ | ⟨_, committed⟩
    · rcases phase with h | h <;> simp [h] at taken
    · exact committed
  exact ⟨id, kind, inc, used, committed, reserved⟩

private def insert_reserved (p : State) (h : String) : State :=
  { p with
    highWater := p.highWater + 1
    work := { p.work with
      phase := "reserved"
      hash := h
      ceremony := { p.work.ceremony with
        lease := { p.work.ceremony.lease with slotId := p.highWater + 1 } } } }

private theorem insert_reserved_I {p : State} {h : String} (hp : I p) (run : Running p)
    (committed : p.work.phase = "committed") (hash : hashes h) (empty : p.slot.phase = "empty")
    (room : p.highWater ≠ 2) : I (insert_reserved p h) := by
  obtain ⟨inc, started, commits, consumed, pendingA, pendingB, wi, redLo, redHi,
    waterLo, waterHi, slot, _⟩ := hp
  obtain ⟨id, kind, current, used, didCommit, _⟩ := insert_committed_work wi (Or.inl committed)
  have positive : 0 < p.highWater + 1 := by omega
  have bounded : p.highWater + 1 ≤ 2 := by omega
  have work : workInvariant (insert_reserved p h) := by
    unfold workInvariant
    have active : ("reserved" : String) ≠ "idle" := by simp
    rw [ite_eq_right (show (insert_reserved p h).work.phase ≠ "idle" from active)]
    exact ⟨id, kind, current, used, Or.inr ⟨Or.inr rfl, didCommit⟩,
      fun _ => ⟨empty, hash, positive, rfl⟩⟩
  -- The old slot is empty, so its invariant uses no lease bound.
  have slot' : slotInvariant (insert_reserved p h) := by
    obtain ⟨a, b, limits⟩ := slot
    have none : p.slot = noSlot := by simpa only [empty, ite_true] using limits
    exact ⟨a, b, by
      change (if p.slot.phase = "empty" then p.slot = noSlot else _)
      rw [ite_eq_left empty]
      exact none⟩
  have nonnegative : 0 ≤ p.highWater + 1 := by omega
  exact ⟨inc, started, commits, consumed, pendingA, pendingB, work,
    redLo, redHi, nonnegative, bounded, slot', fun stopped => (run stopped).elim⟩

private theorem insert_reserve_write {p : State} {h : String} (hp : I p) (run : Running p)
    (committed : p.work.phase = "committed") (hash : hashes h) (empty : p.slot.phase = "empty")
    (room : p.highWater ≠ 2) (current : ownerCurrent p) :
    Good (post p (reserveInput p.work h)
      (emit (insert_reserved p h) "reserved" "slot_reserved" (slotFacts p h))) := by
  have inv := hp
  obtain ⟨_, _, _, _, _, _, _, _, _, lower, _, _, _⟩ := inv
  have seen : observesOwner (reserveInput p.work h) := by
    refine ⟨rfl, Or.inl (Or.inl ?_)⟩
    change setOfList ["take", "verify", "reserve", "deliver", "logout", "observeOwner"] "reserve"
    simp [setOfList]
  refine good_of_events (insert_reserved_I hp run committed hash empty room) ?_
  refine insert_events _ (Or.inl rfl) (Or.inr (Or.inl rfl))
    (by change "reserved" ≠ _; simp) (by change "reserved" ≠ _; simp) run run ?_ ?_ ?_ ?_
  · rw [post_owner_ordinary seen (by change "reserve" ≠ "observeOwner"; simp), current.1]
    simp [setOfList]
  · apply Or.inr
    change 0 < p.highWater + 1 ∧ p.highWater < p.highWater + 1 ∧
      p.highWater + 1 = p.highWater + 1
    exact ⟨by omega, by omega, rfl⟩
  · exact Or.inr empty
  · change setOfList ["row_inserted", "insertion_debt"] "slot_reserved" → _
    simp [setOfList]

private theorem insert_reserve_cut {p : State} {h : String} (hp : I p) (run : Running p)
    (committed : p.work.phase = "committed") (hash : hashes h) : Cut p (reserveInput p.work h) := by
  let i := reserveInput p.work h
  have notPin : ¬ (i.op = "replaceOwner" ∨ i.op = "observeOwner") := by
    change ¬ (("reserve" : String) = "replaceOwner" ∨ "reserve" = "observeOwner")
    simp
  apply ordinary_cut hp notPin
  intro noLoss
  apply finish_cut (c := reserveDecision p i "none")
  · simp only [AccountBinding.decide, ite_eq_right notPin, ite_eq_right noLoss]
    simp [show i.op = "reserve" from rfl]
  have refused (result : String) (eligible : result ≠ "successor_eligible")
      (abort : result ≠ "aborted_clean") : Good (post p i (refuseWork p result)) :=
    insert_refusal hp run (Or.inl rfl) noLoss eligible abort
  unfold reserveDecision
  by_cases lost : ¬ ownerCurrent p
  · rw [ite_eq_left lost]
    exact refused "authority_lost" (by simp) (by simp)
  rw [ite_eq_right lost]
  by_cases retired : p.slot.phase = "retired"
  · rw [ite_eq_left retired]
    exact refused "cleanup_debt" (by simp) (by simp)
  rw [ite_eq_right retired]
  by_cases empty : p.slot.phase = "empty"
  · have available : ¬ (p.slot.phase ≠ "empty" ∧ ¬ (p.slot.phase = "live" ∧
        ("none" : String) = "evictLive")) := fun blocked => blocked.1 empty
    rw [ite_eq_right available]
    by_cases full : p.highWater = 2
    · have exhausted : p.highWater = 2 ∧ ("none" : String) ≠ "wrapSlot" :=
        ⟨full, by simp⟩
      rw [ite_eq_left exhausted]
      exact refused "slot_exhausted" (by simp) (by simp)
    have room : ¬ (p.highWater = 2 ∧ ("none" : String) ≠ "wrapSlot") :=
      fun exhausted => full exhausted.1
    have notLive : p.slot.phase ≠ "live" := by simp [empty]
    simp only [ite_eq_right room, ite_eq_right full, ite_eq_right notLive]
    exact insert_reserve_write hp run committed hash empty full (Classical.byContradiction lost)
  · have blocked : p.slot.phase ≠ "empty" ∧ ¬ (p.slot.phase = "live" ∧
        ("none" : String) = "evictLive") := ⟨empty, by simp⟩
    rw [ite_eq_left blocked]
    exact refused "slot_full" (by simp) (by simp)

theorem reservationStep_ok : Pres Running reservationStep := by
  intro p w hp run edge
  obtain ⟨h, hash, edge⟩ := holds_choose
    (show Holds w (.choose hashes (fun h => reserveSlot p h "none")) from edge)
  obtain ⟨committed, write⟩ := holds_tested
    (show Holds w (.all (.test (p.work.phase = "committed"))
      (applyInput p (reserveInput p.work h) "none")) from edge)
  exact insert_reserve_cut hp run committed hash w write

private def insert_binding (p : State) (phase : String) : Slot :=
  { phase := phase
    hash := p.work.hash
    kind := p.work.ceremony.kind
    lease := p.work.ceremony.lease
    subject := p.work.snapshot }

private def insert_written (p : State) (phase : String) : State :=
  { putRow p p.work.hash "owned" with slot := insert_binding p phase, work := noWork }

private theorem insert_written_frame (p : State) (phase : String) :
    (insert_written p phase).incarnation = p.incarnation ∧
    (insert_written p phase).committed = p.committed ∧
    (insert_written p phase).stopped = p.stopped := by
  unfold insert_written putRow
  split <;> exact ⟨rfl, rfl, rfl⟩

private theorem insert_replaced_I {p : State} (hp : I p) (run : Running p)
    (binding : Slot) (a b : String)
    (slot : slotInvariant { p with rowA := a, rowB := b, work := noWork, slot := binding }) :
    I { p with rowA := a, rowB := b, work := noWork, slot := binding } := by
  obtain ⟨inc, started, commits, consumed, pendingA, pendingB, _, redLo, redHi,
    waterLo, waterHi, _, _⟩ := hp
  exact ⟨inc, started, commits, consumed, pendingA, pendingB, by simp [workInvariant, noWork],
    redLo, redHi, waterLo, waterHi, slot, fun stopped => (run stopped).elim⟩

private theorem insert_written_I {p : State} {phase : String} (hp : I p) (run : Running p)
    (reserved : p.work.phase = "reserved") (phaseTag : phase = "provisional" ∨ phase = "retired") :
    I (insert_written p phase) := by
  have inv := hp
  obtain ⟨_, _, commits, consumed, _, _, wi, _, _, _, _, ⟨rowA, rowB, _⟩, _⟩ := inv
  obtain ⟨_, _, current, _, committed, reservation⟩ := insert_committed_work wi (Or.inr reserved)
  obtain ⟨empty, hash, positive, water⟩ := reservation reserved
  have start : ∃ id, p.started id :=
    ⟨_, consumed _ (commits _ committed)⟩
  have nonempty : phase ≠ "empty" := by
    rcases phaseTag with h | h <;> simp [h]
  have phaseAllowed : phase = "provisional" ∨ phase = "live" ∨ phase = "retired" :=
    phaseTag.elim Or.inl (fun h => Or.inr (Or.inr h))
  have limits : (phase = "provisional" ∨ phase = "live" ∨ phase = "retired") ∧
      hashes p.work.hash ∧ p.work.ceremony.lease.incarnation = p.incarnation ∧
      0 < p.work.ceremony.lease.slotId ∧ p.work.ceremony.lease.slotId ≤ p.highWater ∧
      ∃ id, p.started id :=
    ⟨phaseAllowed, hash, current, positive, by omega, start⟩
  rcases hashes_cases hash with ha | hb
  · have unchangedB : p.rowB ≠ "owned" := by simpa [empty] using rowB
    have noB : p.work.hash ≠ "hashB" := by simp [ha]
    unfold insert_written putRow
    rw [ite_eq_left ha]
    apply insert_replaced_I hp run
    refine ⟨?_, ?_, ?_⟩
    · change ("owned" = "owned" ↔ p.work.hash = "hashA" ∧ phase ≠ "empty")
      simp [ha, nonempty]
    · change (p.rowB = "owned" ↔ p.work.hash = "hashB" ∧ phase ≠ "empty")
      simp [unchangedB, noB]
    · change (if phase = "empty" then insert_binding p phase = noSlot else _)
      rw [ite_eq_right nonempty]
      exact limits
  · have unchangedA : p.rowA ≠ "owned" := by simpa [empty] using rowA
    have noA : p.work.hash ≠ "hashA" := by simp [hb]
    unfold insert_written putRow
    rw [ite_eq_right noA]
    apply insert_replaced_I hp run
    refine ⟨?_, ?_, ?_⟩
    · change (p.rowA = "owned" ↔ p.work.hash = "hashA" ∧ phase ≠ "empty")
      simp [unchangedA, noA]
    · change ("owned" = "owned" ↔ p.work.hash = "hashB" ∧ phase ≠ "empty")
      simp [hb, nonempty]
    · change (if phase = "empty" then insert_binding p phase = noSlot else _)
      rw [ite_eq_right nonempty]
      exact limits

private theorem insert_write_ok {p : State} {population clock store database fence fault phase
    result effect : String}
    (hp : I p) (run : Running p) (reserved : p.work.phase = "reserved")
    (before : clock = "before") (storeHeld : store = "acquired") (dbHeld : database = "acquired")
    (hostHeld : fence = "acquired") (current : ownerCurrent p)
    (key : sameKey p.work.snapshot p.subject) (room : population ≠ "full")
    (absent : rowAt p p.work.hash = "absent")
    (phaseTag : phase = "provisional" ∨ phase = "retired")
    (resultTag : result = "inserted" ∨ result = "insert_uncertain")
    (effectTag : effect = "row_inserted" ∨ effect = "insertion_debt") :
    Good (post p (insertInput p.work population clock store database fence fault)
      (emit (insert_written p phase) result effect
        { slotFacts p p.work.hash with verified := p.work.snapshot })) := by
  let i := insertInput p.work population clock store database fence fault
  let c := emit (insert_written p phase) result effect
    { slotFacts p p.work.hash with verified := p.work.snapshot }
  let w := post p i c
  change Good w
  have seen : observesOwner i := by
    apply And.intro hostHeld
    exact Or.inr ⟨storeHeld, Or.inr ⟨⟨rfl, dbHeld⟩, before⟩⟩
  have observed : w.observed.owner = "exact" :=
    (post_owner_ordinary (c := c) seen
      (by change "insert" ≠ "observeOwner"; simp)).trans current.1
  obtain ⟨incFrame, commitFrame, stopFrame⟩ := insert_written_frame p phase
  have inv := hp
  obtain ⟨_, _, _, _, _, _, wi, _, _, _, _, _, _⟩ := inv
  obtain ⟨_, _, _, _, committed, reservation⟩ := insert_committed_work wi (Or.inr reserved)
  obtain ⟨empty, _, positive, _⟩ := reservation reserved
  have postCommitted : w.s.committed (identityOf w.s w.inp.ceremonyId) := by
    change (insert_written p phase).committed
      (identityOf (insert_written p phase) p.work.ceremonyId)
    rw [commitFrame]
    -- identityOf uses the incarnation and the carried ceremony ID.
    simpa only [identityOf, incFrame] using committed
  have eligible : w.result ≠ "successor_eligible" := by
    change result ≠ _
    rcases resultTag with h | h <;> simp [h]
  have abort : w.result ≠ "aborted_clean" := by
    change result ≠ _
    rcases resultTag with h | h <;> simp [h]
  refine good_of_events (insert_written_I hp run reserved phaseTag) ?_
  refine insert_events w (Or.inr rfl) (Or.inr (Or.inr effectTag)) eligible abort run ?_ ?_ ?_ ?_ ?_
  · intro stopped
    change (insert_written p phase).stopped at stopped
    exact run (stopFrame.mp stopped)
  · rw [observed]
    simp [setOfList]
  · apply Or.inl
    change effect ≠ "slot_reserved"
    rcases effectTag with h | h <;> simp [h]
  · apply Or.inl
    change effect ≠ "slot_reserved"
    rcases effectTag with h | h <;> simp [h]
  · intro _
    exact ⟨empty, absent, observed, run, before, key, positive, postCommitted,
      room, storeHeld, dbHeld, hostHeld⟩

-- The only result taken directly from the input is the non-before clock refusal.
private theorem insert_clock_refusal {clock : String}
    (domain : clock = "before" ∨ clock = "clock_failure" ∨ clock = "ttl_overflow")
    (notBefore : clock ≠ "before") : clock = "clock_failure" ∨ clock = "ttl_overflow" :=
  domain.elim (fun h => (notBefore h).elim) id

private theorem insert_row_cut {p : State} {population clock store database fence fault : String}
    (hp : I p) (run : Running p) (reserved : p.work.phase = "reserved")
    (clockDomain : clock = "before" ∨ clock = "clock_failure" ∨ clock = "ttl_overflow") :
    Cut p (insertInput p.work population clock store database fence fault) := by
  let i := insertInput p.work population clock store database fence fault
  have notPin : ¬ (i.op = "replaceOwner" ∨ i.op = "observeOwner") := by
    change ¬ (("insert" : String) = "replaceOwner" ∨ "insert" = "observeOwner")
    simp
  apply ordinary_cut hp notPin
  intro noLoss
  apply finish_cut (c := insertDecision p i)
  · simp only [AccountBinding.decide, ite_eq_right notPin, ite_eq_right noLoss]
    simp [show i.op = "insert" from rfl]
  have refused (result : String) (eligible : result ≠ "successor_eligible")
      (abort : result ≠ "aborted_clean") : Good (post p i (refuseWork p result)) :=
    insert_refusal hp run (Or.inr rfl) noLoss eligible abort
  unfold insertDecision
  by_cases notBefore : i.sessionTime ≠ "before"
  · rw [ite_eq_left notBefore]
    have result := insert_clock_refusal clockDomain notBefore
    have eligible : clock ≠ "successor_eligible" := by
      rcases result with h | h <;> simp [h]
    have abort : clock ≠ "aborted_clean" := by
      rcases result with h | h <;> simp [h]
    exact refused clock eligible abort
  rw [ite_eq_right notBefore]
  by_cases storeLost : i.storeLock ≠ "acquired"
  · rw [ite_eq_left storeLost]
    exact refused "store_unavailable" (by simp) (by simp)
  rw [ite_eq_right storeLost]
  by_cases dbLost : i.dbLock ≠ "acquired"
  · rw [ite_eq_left dbLost]
    exact refused "database_unavailable" (by simp) (by simp)
  rw [ite_eq_right dbLost]
  by_cases hostLost : i.hostLock ≠ "acquired"
  · rw [ite_eq_left hostLost]
    exact refused "host_unavailable" (by simp) (by simp)
  rw [ite_eq_right hostLost]
  by_cases lost : ¬ ownerCurrent p
  · rw [ite_eq_left lost]
    exact refused "authority_lost" (by simp) (by simp)
  rw [ite_eq_right lost]
  by_cases keyLost : ¬ sameKey p.work.snapshot p.subject
  · rw [ite_eq_left keyLost]
    exact refused "subject_changed" (by simp) (by simp)
  rw [ite_eq_right keyLost]
  by_cases full : i.population = "full"
  · rw [ite_eq_left full]
    exact refused "database_full" (by simp) (by simp)
  rw [ite_eq_right full]
  by_cases conflict : rowAt p i.hash ≠ "absent"
  · rw [ite_eq_left conflict]
    exact refused "hash_conflict" (by simp) (by simp)
  rw [ite_eq_right conflict]
  by_cases failed : i.fault = "failed"
  · rw [ite_eq_left failed]
    exact refused "insert_failed" (by simp) (by simp)
  rw [ite_eq_right failed]
  have success (phase result effect : String) :=
    @insert_write_ok p population clock store database fence fault phase result effect hp run reserved
    (Classical.byContradiction notBefore) (Classical.byContradiction storeLost)
    (Classical.byContradiction dbLost) (Classical.byContradiction hostLost)
    (Classical.byContradiction lost) (Classical.byContradiction keyLost) full
    (Classical.byContradiction conflict)
  by_cases uncertain : i.fault = "uncertain"
  · simp only [ite_eq_left uncertain]
    exact success "retired" "insert_uncertain" "insertion_debt" (Or.inr rfl) (Or.inr rfl) (Or.inr rfl)
  · simp only [ite_eq_right uncertain]
    exact success "provisional" "inserted" "row_inserted" (Or.inl rfl) (Or.inl rfl) (Or.inl rfl)

private theorem insert_row_ok {p : State} {w : Valuation}
    {population clock store database fence fault : String}
    (hp : I p) (run : Running p)
    (clockDomain : clock = "before" ∨ clock = "clock_failure" ∨ clock = "ttl_overflow")
    (edge : Holds w (insertRow p population clock store database fence fault)) : Good w := by
  unfold insertRow at edge
  obtain ⟨reserved, write⟩ := holds_tested edge
  exact insert_row_cut hp run reserved clockDomain w write

theorem insertionStep_ok : Pres Running insertionStep := by
  intro p w hp run edge
  unfold insertionStep at edge
  rcases holds_any edge with capacity | rest
  · obtain ⟨_, _population, write⟩ := holds_choose capacity
    exact insert_row_ok hp run (Or.inl rfl) write
  rcases holds_any rest with timing | rest
  · obtain ⟨clock, domain, write⟩ := holds_choose timing
    have clockFault : clock = "clock_failure" ∨ clock = "ttl_overflow" := by
      simpa [setOfList] using domain
    exact insert_row_ok hp run (Or.inr clockFault) write
  rcases holds_any rest with store | rest
  · obtain ⟨_, _lock, write⟩ := holds_choose store
    exact insert_row_ok hp run (Or.inl rfl) write
  rcases holds_any rest with database | rest
  · obtain ⟨_, _lock, write⟩ := holds_choose database
    exact insert_row_ok hp run (Or.inl rfl) write
  rcases holds_any rest with fence | rest
  · obtain ⟨_, _lock, write⟩ := holds_choose fence
    exact insert_row_ok hp run (Or.inl rfl) write
  rcases holds_any rest with fault | combined
  · obtain ⟨_, _fault, write⟩ := holds_choose fault
    exact insert_row_ok hp run (Or.inl rfl) write
  · exact insert_row_ok hp run (Or.inr (Or.inr rfl)) combined

#print axioms reservationStep_ok
#print axioms insertionStep_ok

end
end AccountBinding.Preservation
