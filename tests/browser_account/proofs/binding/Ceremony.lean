import Common

set_option warningAsError true

namespace AccountBinding.Preservation

noncomputable section
open Classical
local instance (p : Prop) : Decidable p := Classical.propDecidable p

private theorem pendingA_eq (p : State) : pending p "A" = p.ceremonyA := by
  simp [pending]

private theorem pendingB_eq (p : State) : pending p "B" = p.ceremonyB := by
  simp [pending]

private theorem putA_eq (p : State) (c : Ceremony) :
    putPending p "A" c = { p with ceremonyA := c } := by
  simp [putPending]

private theorem putB_eq (p : State) (c : Ceremony) :
    putPending p "B" c = { p with ceremonyB := c } := by
  simp [putPending]

private theorem pending_identity_frame {p q : State} (h : q.incarnation = p.incarnation)
    (id : String) : identityOf q id = identityOf p id := by
  simp only [identityOf, h]

private theorem pending_frame {p q : State} {id : String}
    (old : pendingInvariant p id) (ceremony : pending q id = pending p id)
    (inc : q.incarnation = p.incarnation)
    (started : p.started (identityOf p id) → q.started (identityOf p id))
    (consumed : q.consumed (identityOf p id) → p.consumed (identityOf p id)) :
    pendingInvariant q id := by
  simp only [pendingInvariant] at old ⊢
  rw [ceremony, inc, pending_identity_frame inc id]
  by_cases absent : (pending p id).kind = "none"
  · simpa only [absent, ite_true] using old
  · simp only [absent, ite_false] at old ⊢
    exact ⟨old.1, old.2.1, started old.2.2.1, fun h => old.2.2.2 (consumed h)⟩

private theorem put_pending_I {p : State} {id : String} {c : Ceremony}
    (hp : I p) (running : Running p) (hid : ids id)
    (target : pendingInvariant (putPending p id c) id) : I (putPending p id c) := by
  obtain ⟨inc, started, commits, consumed, pa, pb, work, redLo, redHi,
    waterLo, waterHi, slot, _⟩ := hp
  rcases ids_cases hid with rfl | rfl
  · rw [putA_eq] at target ⊢
    refine ⟨inc, started, commits, consumed, target, ?_, work, redLo, redHi,
      waterLo, waterHi, slot, fun h => (running h).elim⟩
    refine pending_frame pb ?_ rfl (fun h => h) (fun h => h)
    rw [pendingB_eq, pendingB_eq]
  · rw [putB_eq] at target ⊢
    refine ⟨inc, started, commits, consumed, ?_, target, work, redLo, redHi,
      waterLo, waterHi, slot, fun h => (running h).elim⟩
    refine pending_frame pa ?_ rfl (fun h => h) (fun h => h)
    rw [pendingA_eq, pendingA_eq]

private theorem pending_put_self (p : State) {id : String} (hid : ids id) (c : Ceremony) :
    pending (putPending p id c) id = c := by
  rcases ids_cases hid with rfl | rfl
  · rw [putA_eq, pendingA_eq]
  · rw [putB_eq, pendingB_eq]

private theorem put_pending_incarnation (p : State) (id : String) (c : Ceremony) :
    (putPending p id c).incarnation = p.incarnation := by
  by_cases h : id = "A" <;> simp [putPending, h]

private theorem put_pending_started (p : State) (id : String) (c : Ceremony) :
    (putPending p id c).started = p.started := by
  by_cases h : id = "A" <;> simp [putPending, h]

private theorem put_pending_consumed (p : State) (id : String) (c : Ceremony) :
    (putPending p id c).consumed = p.consumed := by
  by_cases h : id = "A" <;> simp [putPending, h]

private theorem add_started_I {p : State} (hp : I p) (id : String) :
    I { p with started := setUnion p.started (setOfList [identityOf p id]) } := by
  let q : State := { p with started := setUnion p.started (setOfList [identityOf p id]) }
  change I q
  have grows (x : String) (h : p.started x) : q.started x := Or.inl h
  obtain ⟨inc, started, commits, consumed, pa, pb, work, redLo, redHi,
    waterLo, waterHi, ⟨rowA, rowB, slot⟩, stopped⟩ := hp
  refine ⟨inc, ?_, commits, fun x h => grows x (consumed x h), ?_, ?_, work,
    redLo, redHi, waterLo, waterHi, ⟨rowA, rowB, ?_⟩, stopped⟩
  · intro x h
    rcases (union_singleton p.started (identityOf p id) x).mp h with old | rfl
    · exact started x old
    · exact identity_in_range p id inc
  · exact pending_frame pa rfl rfl (grows _) (fun h => h)
  · exact pending_frame pb rfl rfl (grows _) (fun h => h)
  · by_cases empty : p.slot.phase = "empty"
    · change (if p.slot.phase = "empty" then p.slot = noSlot else _)
      rw [ite_eq_left empty]
      simpa only [ite_eq_left empty] using slot
    · have newSlot : (if p.slot.phase = "empty" then p.slot = noSlot
          else (p.slot.phase = "provisional" ∨ p.slot.phase = "live" ∨ p.slot.phase = "retired") ∧
            hashes p.slot.hash ∧ p.slot.lease.incarnation = p.incarnation ∧
            0 < p.slot.lease.slotId ∧ p.slot.lease.slotId ≤ p.highWater ∧
            ∃ x, q.started x) := by
        rw [ite_eq_right empty]
        rw [ite_eq_right empty] at slot
        obtain ⟨phase, hash, current, positive, bounded, x, hx⟩ := slot
        exact ⟨phase, hash, current, positive, bounded, x, grows x hx⟩
      exact newSlot

private theorem open_pending_I {p : State} {i : Input} (hp : I p) (running : Running p)
    (hid : ids i.ceremonyId) (kind : kinds i.kind)
    (current : requestCurrent p i.lease) (fresh : ¬ p.started (identityOf p i.ceremonyId)) :
    I { (putPending p i.ceremonyId
          { kind := i.kind, challenge := i.challenge, lease := i.lease }) with
        started := setUnion p.started (setOfList [identityOf p i.ceremonyId]) } := by
  let q : State := { p with started := setUnion p.started (setOfList [identityOf p i.ceremonyId]) }
  let c : Ceremony := { kind := i.kind, challenge := i.challenge, lease := i.lease }
  have unconsumed : ¬ p.consumed (identityOf p i.ceremonyId) :=
    fun h => fresh (hp.2.2.2.1 _ h)
  have kindPresent : c.kind ≠ "none" := by
    have hk : i.kind = "register" ∨ i.kind = "login" := by
      simpa [kinds, setOfList] using kind
    rcases hk with hk | hk <;> change i.kind ≠ "none" <;> rw [hk] <;> simp
  have target : pendingInvariant (putPending q i.ceremonyId c) i.ceremonyId := by
    have incarnation : (putPending q i.ceremonyId c).incarnation = p.incarnation :=
      put_pending_incarnation q i.ceremonyId c
    have identity := pending_identity_frame incarnation i.ceremonyId
    simp only [pendingInvariant]
    rw [pending_put_self q hid c, incarnation, put_pending_started, put_pending_consumed, identity,
      ite_eq_right kindPresent]
    refine ⟨kind, current.1.1.1, ?_, unconsumed⟩
    exact Iff.mpr (union_singleton p.started (identityOf p i.ceremonyId)
      (identityOf p i.ceremonyId)) (Or.inr rfl)
  have put := put_pending_I (add_started_I hp i.ceremonyId) running hid target
  rcases ids_cases hid with ha | hb
  · simpa only [ha, putA_eq] using put
  · simpa only [hb, putB_eq] using put

private theorem drop_pending_I {p : State} {id : String}
    (hp : I p) (running : Running p) (hid : ids id) : I (putPending p id noCeremony) := by
  apply put_pending_I hp running hid
  simp only [pendingInvariant, pending_put_self p hid noCeremony,
    ite_eq_left (show noCeremony.kind = "none" from rfl)]

private theorem record_take_I {p : State} {id : String} (hp : I p)
    (running : Running p) (idle : p.work.phase = "idle") (hid : ids id)
    (absent : pending p id = noCeremony) (started : p.started (identityOf p id)) :
    I { p with consumed := setUnion p.consumed (setOfList [identityOf p id]) } := by
  let q : State := { p with consumed := setUnion p.consumed (setOfList [identityOf p id]) }
  change I q
  obtain ⟨inc, history, commits, used, pa, pb, work, redLo, redHi,
    waterLo, waterHi, slot, _⟩ := hp
  have other (otherId : String) (hne : identityOf p otherId ≠ identityOf p id)
      (old : pendingInvariant p otherId) : pendingInvariant q otherId := by
    refine pending_frame old rfl rfl (fun h => h) ?_
    intro h
    rcases (union_singleton p.consumed (identityOf p id) (identityOf p otherId)).mp h with h | h
    · exact h
    · exact (hne h).elim
  have target : pendingInvariant q id := by
    simp only [pendingInvariant]
    change (if (pending p id).kind = "none" then pending p id = noCeremony else _)
    rw [absent, ite_eq_left (show noCeremony.kind = "none" from rfl)]
  have idleWork : workInvariant q := by
    have clear : p.work = noWork := by
      simpa only [workInvariant, idle, ite_true] using work
    simpa only [workInvariant, ite_eq_left (show q.work.phase = "idle" from idle)] using clear
  refine ⟨inc, history, fun x h => Or.inl (commits x h), ?_, ?_, ?_, idleWork, redLo,
    redHi, waterLo, waterHi, slot, fun h => (running h).elim⟩
  · intro x h
    rcases (union_singleton p.consumed (identityOf p id) x).mp h with old | rfl
    · exact used x old
    · exact started
  · rcases ids_cases hid with ha | hb
    · simpa only [ha] using target
    · exact other "A" (by rw [hb]; exact identity_A_ne_B p) pa
  · rcases ids_cases hid with ha | hb
    · exact other "B" (by rw [ha]; intro eq; exact identity_A_ne_B p eq.symm) pb
    · simpa only [hb] using target

private theorem install_work_I {p : State} {work : Work} (hp : I p)
    (running : Running p) (hw : workInvariant { p with work := work }) :
    I { p with work := work } := by
  obtain ⟨inc, started, commits, consumed, pa, pb, _, redLo, redHi,
    waterLo, waterHi, slot, _⟩ := hp
  exact ⟨inc, started, commits, consumed, pa, pb, hw, redLo, redHi,
    waterLo, waterHi, slot, fun h => (running h).elim⟩

-- These changes only emit ceremony events. The owner evidence must still
-- come either from an actual observation or from noEvidence.
private theorem ceremony_good {p : State} {i : Input} {c : Change}
    (hp : I c.after) (stop : c.after.stopped = p.stopped)
    (op : i.op = "options" ∨ i.op = "take" ∨ i.op = "verify")
    (effect : c.effect = "none" ∨ c.effect = "options_created" ∨ c.effect = "ceremony_consumed")
    (result : c.result ≠ "successor_eligible" ∧ c.result ≠ "aborted_clean")
    (owner : c.observed.owner = "none" ∨ observesOwner i)
    (ordinary : ¬ (observesOwner i ∧ p.owner ≠ "exact")) : Good (post p i c) := by
  let w := post p i c
  have opView : w.inp.op = i.op := rfl
  have stopView : w.s.stopped = w.observed.stopped := stop
  have noLoss : ¬ setOfList ["replaced", "missing", "uncertain"] w.observed.owner := by
    by_cases seen : observesOwner i
    · have exactOwner : p.owner = "exact" := by
        exact Classical.byContradiction (fun h => ordinary ⟨seen, h⟩)
      have notPin : i.op ≠ "observeOwner" := by
        rcases op with h | h | h <;> rw [h] <;> simp
      rw [show w.observed.owner = p.owner from post_owner_ordinary seen notPin, exactOwner]
      simp [setOfList]
    · have noneOwner : c.observed.owner = "none" := owner.resolve_right seen
      rw [show w.observed.owner = c.observed.owner from post_owner_unobserved seen, noneOwner]
      simp [setOfList]
  have resultView : w.result ≠ "successor_eligible" ∧ w.result ≠ "aborted_clean" := result
  have effectView : w.effect = "none" ∨ w.effect = "options_created" ∨
      w.effect = "ceremony_consumed" := effect
  have notStatus : w.inp.op ≠ "status" := by
    rw [opView]
    rcases op with h | h | h <;> rw [h] <;> simp
  have notDelete : w.inp.op ≠ "deleteRow" := by
    rw [opView]
    rcases op with h | h | h <;> rw [h] <;> simp
  have noCommit : ¬ didCommit w := by
    rcases effectView with h | h | h <;> simp [didCommit, h, setOfList]
  have noEnrollment : w.effect ≠ "enrolled" := by
    rcases effectView with h | h | h <;> simp [h]
  have noCounter : w.effect ≠ "counter_committed" := by
    rcases effectView with h | h | h <;> simp [h]
  have noMatch : w.effect ≠ "lease_matched" := by
    rcases effectView with h | h | h <;> simp [h]
  have noReserve : w.effect ≠ "slot_reserved" := by
    rcases effectView with h | h | h <;> simp [h]
  have noInsert : ¬ setOfList ["row_inserted", "insertion_debt"] w.effect := by
    rcases effectView with h | h | h <;> simp [h, setOfList]
  have noActivation : w.effect ≠ "activated" := by
    rcases effectView with h | h | h <;> simp [h]
  exact good_of_events (w := w) hp {
    repeatCeremony := Or.inl noCommit
    redemption := Or.inl noEnrollment
    deadline := Or.inl noCommit
    invitation := Or.inl noEnrollment
    subject := Or.inl noCounter
    counter := Or.inl noCounter
    cookie := Or.inl (Or.inl notStatus)
    login := Or.inl resultView.1
    lease := Or.inl noMatch
    reservation := Or.inl noReserve
    eviction := Or.inl noReserve
    logout := Or.inl (Or.inl (Or.inl notDelete))
    commit := Or.inl noCommit
    enrollment := Or.inl noEnrollment
    insertion := fun h => (noInsert h).elim
    abort := Or.inl resultView.2
    activation := Or.inl noActivation
    stickyStop := fun h => Eq.mpr stopView h.1
    acquiredOnStop := fun h => (h.1 (Eq.mp stopView h.2)).elim
    observedLoss := fun h => (noLoss h.2).elim }

private theorem ceremony_unchanged {p q : State} {i : Input} {outcome : String}
    (hp : I q) (stop : q.stopped = p.stopped)
    (op : i.op = "options" ∨ i.op = "take" ∨ i.op = "verify")
    (result : outcome ≠ "successor_eligible" ∧ outcome ≠ "aborted_clean")
    (ordinary : ¬ (observesOwner i ∧ p.owner ≠ "exact")) :
    Good (post p i (unchanged q outcome)) :=
  ceremony_good hp stop op (Or.inl rfl) result (Or.inl rfl) ordinary

private theorem options_decision_good {p q : State} {i : Input} (hp : I q)
    (stop : q.stopped = p.stopped) (op : i.op = "options") (host : i.hostLock = "acquired")
    (hid : ids i.ceremonyId) (kind : kinds i.kind)
    (ordinary : ¬ (observesOwner i ∧ p.owner ≠ "exact")) :
    Good (post p i (optionsDecision q i)) := by
  have tag : i.op = "options" ∨ i.op = "take" ∨ i.op = "verify" := Or.inl op
  simp only [optionsDecision]
  by_cases authority : q.stopped ∨ ¬ requestCurrent q i.lease
  · rw [ite_eq_left authority]
    exact ceremony_unchanged hp stop tag (by simp) ordinary
  rw [ite_eq_right authority]
  have running : Running q := fun h => authority (Or.inl h)
  have current : requestCurrent q i.lease := by
    exact Classical.byContradiction (fun h => authority (Or.inr h))
  by_cases used : q.started (identityOf q i.ceremonyId)
  · rw [ite_eq_left used]
    exact ceremony_unchanged hp stop tag (by simp) ordinary
  rw [ite_eq_right used]
  by_cases store : i.kind = "register" ∧ i.storeLock ≠ "acquired"
  · rw [ite_eq_left store]
    exact ceremony_unchanged hp stop tag (by simp) ordinary
  rw [ite_eq_right store]
  by_cases clock : i.kind = "register" ∧ i.inviteTime = "clock_failure"
  · rw [ite_eq_left clock]
    exact ceremony_unchanged hp stop tag (by simp) ordinary
  rw [ite_eq_right clock]
  by_cases invitation : i.kind = "register" ∧
      ((((i.inviteTime ≠ "before" ∨ q.invite ≠ "exact") ∨ q.redemptions ≠ 0) ∨
        q.subject.uuid ≠ "U") ∨ ¬ q.subject.enabled)
  · rw [ite_eq_left invitation]
    exact ceremony_unchanged hp stop tag (by simp) ordinary
  rw [ite_eq_right invitation]
  have seen : observesOwner i := by
    have kinds' : i.kind = "register" ∨ i.kind = "login" := by
      simpa [kinds, setOfList] using kind
    rcases kinds' with register | login
    · have acquired : i.storeLock = "acquired" := by
        exact Classical.byContradiction (fun h => store ⟨register, h⟩)
      refine ⟨host, Or.inr ⟨acquired, Or.inl ?_⟩⟩
      rw [op]
      simp [setOfList]
    · exact ⟨host, Or.inl (Or.inr ⟨op, login⟩)⟩
  have pendingStop : (putPending q i.ceremonyId
      { kind := i.kind, challenge := i.challenge, lease := i.lease }).stopped = p.stopped := by
    by_cases h : i.ceremonyId = "A" <;> simp [putPending, h, stop]
  have result : "pending" ≠ "successor_eligible" ∧ "pending" ≠ "aborted_clean" := by simp
  exact ceremony_good (open_pending_I hp running hid kind current used) pendingStop
    tag (Or.inr (Or.inl rfl)) result (Or.inr seen) ordinary

private theorem options_cut {p : State} (hp : I p) {id kind : String}
    (hid : ids id) (hk : kinds kind) (carried : Lease) (clock locked : String) :
    Cut p (optionsInput id kind carried clock locked) := by
  let i := optionsInput id kind carried clock locked
  change Cut p i
  have op : i.op = "options" := rfl
  have notPin : ¬ (i.op = "replaceOwner" ∨ i.op = "observeOwner") := by rw [op]; simp
  apply ordinary_cut hp notPin
  intro ordinary
  -- The post proof works for every sampled age. finish_cut still takes
  -- Holds of the original guarded applyInput.
  apply finish_cut (c := optionsDecision (sampleInvitationTime p i) i)
  · rw [AccountBinding.decide, ite_eq_right notPin, ite_eq_right ordinary, ite_eq_left op]
  · have stop : (sampleInvitationTime p i).stopped = p.stopped := by
      have frame := congrArg State.stopped (sample_frame p i)
      exact frame
    exact options_decision_good (sample_I hp) stop op rfl hid hk ordinary

private theorem taken_state_I {p q : State} {i : Input}
    (hq : I q) (running : Running q) (hid : ids i.ceremonyId)
    (kind : kinds (pending p i.ceremonyId).kind) (inc : i.lease.incarnation = q.incarnation)
    (used : q.consumed (identityOf q i.ceremonyId))
    (fresh : ¬ q.committed (identityOf q i.ceremonyId)) :
    I { q with
      work := { noWork with
        phase := "taken"
        ceremonyId := i.ceremonyId
        ceremony := { (pending p i.ceremonyId) with lease := i.lease } } } := by
  apply install_work_I hq running
  simp only [workInvariant]
  rw [ite_eq_right (show "taken" ≠ "idle" by simp)]
  exact ⟨hid, kind, inc, used, Or.inl ⟨Or.inl True.intro, fresh⟩, by simp⟩

private theorem take_decision_good {p : State} {i : Input}
    (hp : I p) (running : Running p) (op : i.op = "take") (seen : observesOwner i)
    (hid : ids i.ceremonyId) (idle : p.work.phase = "idle")
    (ordinary : ¬ (observesOwner i ∧ p.owner ≠ "exact")) :
    Good (post p i (takeDecision p i)) := by
  have tag : i.op = "options" ∨ i.op = "take" ∨ i.op = "verify" := Or.inr (Or.inl op)
  simp only [takeDecision]
  by_cases authority : ¬ (ownerCurrent p ∧ requestCurrent p i.lease)
  · rw [ite_eq_left authority]
    exact ceremony_unchanged hp rfl tag (by simp) ordinary
  rw [ite_eq_right authority]
  have current : requestCurrent p i.lease := by
    exact Classical.byContradiction (fun h => authority (fun both => h both.2))
  by_cases absent : (pending p i.ceremonyId).kind = "none"
  · rw [ite_eq_left absent]
    exact ceremony_unchanged hp rfl tag (by simp) ordinary
  rw [ite_eq_right absent]
  have pendingId : pendingInvariant p i.ceremonyId := by
    rcases ids_cases hid with ha | hb
    · rw [ha]
      exact hp.2.2.2.2.1
    · rw [hb]
      exact hp.2.2.2.2.2.1
  simp only [pendingInvariant] at pendingId
  rw [ite_eq_right absent] at pendingId
  obtain ⟨kind, _, started, unconsumed⟩ := pendingId
  have uncommitted : ¬ p.committed (identityOf p i.ceremonyId) :=
    fun h => unconsumed (hp.2.2.1 _ h)
  let dropped := putPending p i.ceremonyId noCeremony
  have droppedFrame : dropped.stopped = p.stopped ∧ dropped.work = p.work ∧
      dropped.committed = p.committed := by
    change (putPending p i.ceremonyId noCeremony).stopped = p.stopped ∧
      (putPending p i.ceremonyId noCeremony).work = p.work ∧
      (putPending p i.ceremonyId noCeremony).committed = p.committed
    by_cases h : i.ceremonyId = "A" <;> simp [putPending, h]
  have idFrame : identityOf dropped i.ceremonyId = identityOf p i.ceremonyId :=
    pending_identity_frame (put_pending_incarnation p i.ceremonyId noCeremony) _
  have droppedStarted : dropped.started (identityOf dropped i.ceremonyId) := by
    change (putPending p i.ceremonyId noCeremony).started (identityOf dropped i.ceremonyId)
    rw [put_pending_started, idFrame]
    exact started
  let removed : State :=
    { dropped with consumed := setUnion p.consumed (setOfList [identityOf p i.ceremonyId]) }
  have droppedRunning : Running dropped := by
    intro stopped
    apply running
    rwa [← droppedFrame.1]
  have droppedIdle : dropped.work.phase = "idle" := by
    rw [droppedFrame.2.1]
    exact idle
  have removedI : I removed := by
    have h := record_take_I (drop_pending_I hp running hid) droppedRunning droppedIdle
      hid (pending_put_self p hid noCeremony) droppedStarted
    change I { dropped with
      consumed := setUnion dropped.consumed (setOfList [identityOf dropped i.ceremonyId]) } at h
    have consumedFrame : dropped.consumed = p.consumed :=
      put_pending_consumed p i.ceremonyId noCeremony
    rw [consumedFrame, idFrame] at h
    exact h
  have removedStop : removed.stopped = p.stopped := droppedFrame.1
  have consumedNow : removed.consumed (identityOf removed i.ceremonyId) := by
    change setUnion p.consumed (setOfList [identityOf p i.ceremonyId])
      (identityOf dropped i.ceremonyId)
    rw [idFrame]
    exact Iff.mpr (union_singleton p.consumed (identityOf p i.ceremonyId)
      (identityOf p i.ceremonyId)) (Or.inr rfl)
  have committedStill : ¬ removed.committed (identityOf removed i.ceremonyId) := by
    change ¬ dropped.committed (identityOf dropped i.ceremonyId)
    rw [droppedFrame.2.2, idFrame]
    exact uncommitted
  have carriedInc : i.lease.incarnation = removed.incarnation :=
    current.1.1.1.trans (put_pending_incarnation p i.ceremonyId noCeremony).symm
  have refused (outcome : String)
      (result : outcome ≠ "successor_eligible" ∧ outcome ≠ "aborted_clean") :
      Good (post p i (emit removed outcome "ceremony_consumed" (ownerFacts p))) :=
    ceremony_good removedI removedStop tag (Or.inr (Or.inr rfl)) result (Or.inr seen) ordinary
  by_cases failure : i.ceremonyTime = "clock_failure"
  · rw [ite_eq_left failure, ite_eq_right (show "clock_failure" ≠ "taken" by simp)]
    exact refused "clock_failure" (by simp)
  rw [ite_eq_right failure]
  by_cases late : i.ceremonyTime ≠ "before"
  · rw [ite_eq_left late, ite_eq_right (show "expired_ceremony" ≠ "taken" by simp)]
    exact refused "expired_ceremony" (by simp)
  rw [ite_eq_right late]
  by_cases wrong : (pending p i.ceremonyId).kind ≠ i.kind
  · rw [ite_eq_left wrong, ite_eq_right (show "wrong_kind" ≠ "taken" by simp)]
    exact refused "wrong_kind" (by simp)
  rw [ite_eq_right wrong, ite_eq_left (show "taken" = "taken" from rfl)]
  have result : "taken" ≠ "successor_eligible" ∧ "taken" ≠ "aborted_clean" := by simp
  exact ceremony_good
    (taken_state_I (p := p) (i := i) removedI droppedRunning
      hid kind carriedInc consumedNow committedStill)
    removedStop tag (Or.inr (Or.inr rfl)) result (Or.inr seen) ordinary

private theorem take_cut {p : State} (hp : I p) (running : Running p)
    {id : String} (hid : ids id) (kind : String) (carried : Lease) (clock : String)
    (idle : p.work.phase = "idle") : Cut p (takeInput id kind carried clock) := by
  let i := takeInput id kind carried clock
  change Cut p i
  have op : i.op = "take" := rfl
  have host : i.hostLock = "acquired" := rfl
  have notPin : ¬ (i.op = "replaceOwner" ∨ i.op = "observeOwner") := by rw [op]; simp
  have notOptions : i.op ≠ "options" := by rw [op]; simp
  have seen : observesOwner i := by
    refine ⟨host, Or.inl (Or.inl ?_)⟩
    rw [op]
    simp [setOfList]
  apply ordinary_cut hp notPin
  intro ordinary
  apply finish_cut (c := takeDecision p i)
  · rw [AccountBinding.decide, ite_eq_right notPin, ite_eq_right ordinary,
      ite_eq_right notOptions, ite_eq_left op]
  · exact take_decision_good hp running op seen hid idle ordinary

private theorem checked_state_I {p : State} (hp : I p) (running : Running p)
    (taken : p.work.phase = "taken") (asserted : Int) :
    I { p with
      work := { p.work with
        phase := "checked"
        snapshot := p.subject
        asserted := asserted } } := by
  have work : workInvariant p := hp.2.2.2.2.2.2.1
  have active : p.work.phase ≠ "idle" := by rw [taken]; simp
  simp only [workInvariant] at work
  rw [ite_eq_right active] at work
  obtain ⟨id, kind, inc, used, order, _⟩ := work
  have fresh : ¬ p.committed (identityOf p p.work.ceremonyId) := by
    rcases order with old | impossible
    · exact old.2
    · have phases : p.work.phase = "committed" ∨ p.work.phase = "reserved" := impossible.1
      simp [taken] at phases
  apply install_work_I hp running
  simp only [workInvariant]
  rw [ite_eq_right (show "checked" ≠ "idle" by simp)]
  exact ⟨id, kind, inc, used, Or.inl ⟨Or.inr True.intro, fresh⟩, by simp⟩

private theorem verify_decision_good {p : State} {i : Input}
    (hp : I p) (running : Running p) (op : i.op = "verify") (taken : p.work.phase = "taken")
    (ordinary : ¬ (observesOwner i ∧ p.owner ≠ "exact")) :
    Good (post p i (verificationDecision p i)) := by
  have tag : i.op = "options" ∨ i.op = "take" ∨ i.op = "verify" := Or.inr (Or.inr op)
  have refused (outcome : String)
      (result : outcome ≠ "successor_eligible" ∧ outcome ≠ "aborted_clean") :
      Good (post p i (refuseWork p outcome)) :=
    ceremony_unchanged (clear_I hp) rfl tag result ordinary
  simp only [verificationDecision]
  by_cases authority : ¬ ownerCurrent p
  · rw [ite_eq_left authority]
    exact refused _ (by simp)
  rw [ite_eq_right authority]
  by_cases invalid : i.rawClass ≠ "verified" ∨ i.challenge ≠ p.work.ceremony.challenge
  · rw [ite_eq_left invalid]
    exact refused _ (by simp)
  rw [ite_eq_right invalid]
  by_cases subject : i.kind = "login" ∧
      (¬ p.subject.enabled ∨ ¬ countAllowed p.subject.counter i.counter)
  · rw [ite_eq_left subject]
    exact refused _ (by simp)
  rw [ite_eq_right subject]
  have result : "verified" ≠ "successor_eligible" ∧ "verified" ≠ "aborted_clean" := by simp
  exact ceremony_unchanged (checked_state_I hp running taken i.counter) rfl tag result ordinary

private theorem verification_cut {p : State} (hp : I p) (running : Running p)
    (challenge raw : String) (asserted : Int) (taken : p.work.phase = "taken") :
    Cut p (verifyInput p.work challenge raw asserted) := by
  let i := verifyInput p.work challenge raw asserted
  change Cut p i
  have op : i.op = "verify" := rfl
  have notPin : ¬ (i.op = "replaceOwner" ∨ i.op = "observeOwner") := by rw [op]; simp
  have notOptions : i.op ≠ "options" := by rw [op]; simp
  have notTake : i.op ≠ "take" := by rw [op]; simp
  apply ordinary_cut hp notPin
  intro ordinary
  apply finish_cut (c := verificationDecision p i)
  · rw [AccountBinding.decide, ite_eq_right notPin, ite_eq_right ordinary,
      ite_eq_right notOptions, ite_eq_right notTake, ite_eq_left op]
  · exact verify_decision_good hp running op taken ordinary

theorem optionsStep_ok : Pres Both optionsStep := by
  intro p w hp _ edge
  unfold optionsStep at edge
  obtain ⟨id, hid, edge⟩ := holds_choose edge
  obtain ⟨kind, hk, edge⟩ := holds_choose edge
  obtain ⟨clock, _clockMember, edge⟩ := holds_choose edge
  obtain ⟨locked, _lockMember, edge⟩ := holds_choose edge
  exact options_cut hp hid hk (withIncarnation request p.incarnation) clock locked w edge

theorem takeStep_ok : Pres Running takeStep := by
  intro p w hp running edge
  unfold takeStep at edge
  obtain ⟨id, hid, edge⟩ := holds_choose edge
  obtain ⟨kind, _kindMember, edge⟩ := holds_choose edge
  obtain ⟨clock, _clockMember, edge⟩ := holds_choose edge
  obtain ⟨carried, _leaseMember, edge⟩ := holds_choose edge
  unfold takeCeremony at edge
  obtain ⟨idle, edge⟩ := holds_tested edge
  exact take_cut hp running hid kind carried clock idle w edge

theorem verificationStep_ok : Pres Running verificationStep := by
  intro p w hp running edge
  unfold verificationStep at edge
  obtain ⟨challenge, _challengeMember, edge⟩ := holds_choose edge
  obtain ⟨raw, _rawMember, edge⟩ := holds_choose edge
  obtain ⟨asserted, _assertedMember, edge⟩ := holds_choose edge
  unfold verifyFinish at edge
  obtain ⟨taken, edge⟩ := holds_tested edge
  exact verification_cut hp running challenge raw asserted taken w edge

#print axioms optionsStep_ok
#print axioms takeStep_ok
#print axioms verificationStep_ok

end
end AccountBinding.Preservation
