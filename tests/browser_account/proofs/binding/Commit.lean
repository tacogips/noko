import Common

set_option warningAsError true
set_option linter.deprecated true

namespace AccountBinding.Preservation

noncomputable section
open Classical
local instance (p : Prop) : Decidable p := Classical.propDecidable p

private theorem commit_observes {i : Input} (op : i.op = "commit") :
    observesOwner i ↔ i.hostLock = "acquired" ∧ i.storeLock = "acquired" := by
  simp [observesOwner, op, setOfList]

private theorem commit_events (w : Valuation)
    (op : w.inp.op = "commit")
    (result : w.result ≠ "aborted_clean" ∧ w.result ≠ "successor_eligible")
    (effect : w.effect = "none" ∨ w.effect = "enrolled" ∨ w.effect = "counter_committed")
    (preRunning : ¬ w.observed.stopped) (postRunning : ¬ w.s.stopped)
    (owner : ¬ setOfList ["replaced", "missing", "uncertain"] w.observed.owner)
    (repeatSafe : repeatCeremonySafe w)
    (redemption : w.effect ≠ "enrolled" ∨ w.observed.priorRedemptions = 0)
    (deadline : equalDeadlineSafe w) (invitation : equalInvitationSafe w)
    (subjectSafe : changedSubjectSafe w) (counter : staleCountSafe w)
    (authority : ¬ didCommit w ∨
      (w.observed.took ∧ w.observed.owner = "exact" ∧ ¬ w.observed.stopped ∧
        w.inp.lease.incarnation = w.observed.incarnation ∧
        w.inp.storeLock = "acquired" ∧ w.inp.hostLock = "acquired"))
    (enrollment : w.effect ≠ "enrolled" ∨
      (w.observed.invite = "exact" ∧ w.observed.liveSubject.uuid = "U" ∧
        w.observed.liveSubject.enabled ∧ w.inp.population ≠ "full")) : Events w := by
  refine ⟨repeatSafe, redemption, deadline, invitation, subjectSafe, counter,
    ?_, ?_, ?_, ?_, ?_, ?_, authority, enrollment, ?_, Or.inl result.1, ?_,
    fun h => (preRunning h.1).elim, fun h => (postRunning h.2).elim,
    fun h => (owner h.2).elim⟩
  all_goals
    rcases effect with e | e | e <;>
      simp [cookieReentrySafe, registerLoginSafe, reuseSlotSafe, wrapSlotSafe, evictLiveSafe,
        reviveLogoutSafe, deliveryBeforeActivation, setOfList, e, op, result.2]

-- Even with the host lock held, a store refusal can leave owner unobserved.
private theorem commit_unchanged_ok {p after : State} {i : Input} {result : String}
    (afterI : I after) (preRunning : ¬ p.stopped) (postRunning : ¬ after.stopped)
    (op : i.op = "commit") (noLoss : ¬ (observesOwner i ∧ p.owner ≠ "exact"))
    (tags : result ≠ "aborted_clean" ∧ result ≠ "successor_eligible") :
    Good (post p i (unchanged after result)) := by
  let w := post p i (unchanged after result)
  have ownerSafe : ¬ setOfList ["replaced", "missing", "uncertain"] w.observed.owner := by
    by_cases seen : observesOwner i
    · have exactOwner : p.owner = "exact" := by
        exact not_not.mp (fun h => noLoss ⟨seen, h⟩)
      have observed : w.observed.owner = p.owner :=
        post_owner_ordinary (p := p) (c := unchanged after result) seen (by simp [op])
      simp [observed, exactOwner, setOfList]
    · have observed : w.observed.owner = "none" :=
        post_owner_unobserved (p := p) (c := unchanged after result) seen
      simp [observed, setOfList]
  have inactive : ¬ didCommit w := by
    change ¬ setOfList ["enrolled", "counter_committed"] "none"
    simp [setOfList]
  have notEnrolled : w.effect ≠ "enrolled" := by
    change ("none" : String) ≠ "enrolled"
    simp
  have notCounter : w.effect ≠ "counter_committed" := by
    change ("none" : String) ≠ "counter_committed"
    simp
  exact good_of_events afterI
    (commit_events w op tags (Or.inl rfl) preRunning postRunning ownerSafe
      (Or.inl inactive) (Or.inl notEnrolled) (Or.inl inactive) (Or.inl notEnrolled)
      (Or.inl notCounter) (Or.inl notCounter) (Or.inl inactive) (Or.inl notEnrolled))

private def commitAfter (q : State) (ceremonyId : String) (reg : Prop) (updated : Subject) : State :=
  { q with
    committed := setUnion q.committed (setOfList [identityOf q ceremonyId])
    redemptions := if reg then q.redemptions + 1 else q.redemptions
    registered := q.registered ∨ reg
    stored := updated
    subject := updated
    work := { q.work with phase := "committed", snapshot := updated } }

private theorem commit_active {q : State}
    (phase : setOfList ["checked", "committed"] q.work.phase) : q.work.phase ≠ "idle" := by
  intro idle
  simp [setOfList, idle] at phase

private theorem commit_retry_recorded {q : State} (work : workInvariant q)
    (phase : setOfList ["checked", "committed"] q.work.phase)
    (committed : q.work.phase = "committed") :
    q.committed (identityOf q q.work.ceremonyId) := by
  have active := commit_active phase
  simp only [workInvariant, active, ite_false] at work
  rcases work.2.2.2.2.1 with early | late
  · rcases early.1 with taken | checked
    · simp [committed] at taken
    · simp [committed] at checked
  · exact late.2

private theorem commit_after_I {q : State} {ceremonyId : String} (reg : Prop) (updated : Subject)
    (idFromWork : ceremonyId = q.work.ceremonyId)
    (hq : I q) (running : ¬ q.stopped)
    (active : q.work.phase ≠ "idle") (red : reg → q.redemptions = 0) :
    I (commitAfter q ceremonyId reg updated) := by
  subst ceremonyId
  rcases hq with ⟨inc, started, commits, consumed, pendingA, pendingB, work, redLo,
    redHi, waterLo, waterHi, slot, _⟩
  simp only [workInvariant, active, ite_false] at work
  obtain ⟨id, kind, current, used, _, _⟩ := work
  have bounds : 0 ≤ (commitAfter q q.work.ceremonyId reg updated).redemptions ∧
      (commitAfter q q.work.ceremonyId reg updated).redemptions ≤ 1 := by
    change 0 ≤ (if reg then q.redemptions + 1 else q.redemptions) ∧
      (if reg then q.redemptions + 1 else q.redemptions) ≤ 1
    by_cases r : reg
    · simp [r, red r]
    · simpa only [r, ite_false] using And.intro redLo redHi
  refine ⟨inc, started, ?_, consumed, pendingA, pendingB, ?_, bounds.1, bounds.2,
    waterLo, waterHi, slot, fun h => (running h).elim⟩
  · intro x hx
    rcases Iff.mp (union_singleton q.committed (identityOf q q.work.ceremonyId) x) hx with old | new
    · exact commits x old
    · rw [new]
      exact used
  · have notIdle : ("committed" : String) ≠ "idle" := by simp
    have notReserved : ("committed" : String) ≠ "reserved" := by simp
    have added : (commitAfter q q.work.ceremonyId reg updated).committed (identityOf q q.work.ceremonyId) :=
      Iff.mpr (union_singleton q.committed _ _) (Or.inr rfl)
    simp only [workInvariant, commitAfter, notIdle, ite_false]
    exact ⟨id, kind, current, used, Or.inr ⟨Or.inl (by simp), added⟩,
      fun h => (notReserved h).elim⟩

private def commitSuccess (q : State) (i : Input) : Change :=
  let reg := i.kind = "register"
  let updated : Subject :=
    if reg then { q.subject with credential := "L", keyBytes := "L", counter := 0 }
    else { q.subject with counter := q.work.asserted }
  let facts : Evidence :=
    { ownerFacts q with
      took := q.consumed (identityOf q i.ceremonyId)
      priorCommits := 0
      priorRedemptions := q.redemptions
      invite := q.invite
      verified := q.work.snapshot
      liveSubject := q.subject
      asserted := q.work.asserted }
  emit (commitAfter q i.ceremonyId reg updated) "committed"
    (if reg then "enrolled" else "counter_committed") facts

private theorem commit_success_ok {p q : State} {i : Input}
    (hq : I q) (preRunning : ¬ p.stopped) (running : ¬ q.stopped)
    (sameOwner : q.owner = p.owner) (op : i.op = "commit")
    (id : i.ceremonyId = q.work.ceremonyId) (active : q.work.phase ≠ "idle")
    (authority : ownerCurrent q ∧ requestCurrent q i.lease)
    (store : i.storeLock = "acquired") (host : i.hostLock = "acquired")
    (deadline : i.ceremonyTime = "before")
    (invitation : i.kind = "register" → i.inviteTime = "before")
    (eligible : i.kind = "register" →
      q.invite = "exact" ∧ q.subject.uuid = "U" ∧ q.subject.enabled ∧ q.redemptions = 0)
    (room : i.kind = "register" → i.population ≠ "full")
    (key : i.kind ≠ "register" → sameKey q.work.snapshot q.subject)
    (count : i.kind ≠ "register" →
      q.subject.counter = q.work.snapshot.counter ∧ countAllowed q.subject.counter q.work.asserted) :
    Good (post p i (commitSuccess q i)) := by
  let w := post p i (commitSuccess q i)
  have afterI : I w.s :=
    commit_after_I (i.kind = "register") _ id hq running active (fun h => (eligible h).2.2.2)
  have phaseInvariant : workInvariant q := hq.2.2.2.2.2.2.1
  simp only [workInvariant, active, ite_false] at phaseInvariant
  have took : w.observed.took := by
    change q.consumed (identityOf q i.ceremonyId)
    rw [id]
    exact phaseInvariant.2.2.2.1
  have seen : observesOwner i := Iff.mpr (commit_observes op) ⟨host, store⟩
  have exactOwner : w.observed.owner = "exact" :=
    (post_owner_ordinary (p := p) (c := commitSuccess q i) seen (by simp [op])).trans
      (sameOwner.symm.trans authority.1.1)
  have ownerSafe : ¬ setOfList ["replaced", "missing", "uncertain"] w.observed.owner := by
    simp [exactOwner, setOfList]
  have tags : w.effect = "enrolled" ∨ w.effect = "counter_committed" := by
    change (if i.kind = "register" then "enrolled" else "counter_committed") = "enrolled" ∨
      (if i.kind = "register" then "enrolled" else "counter_committed") = "counter_committed"
    by_cases reg : i.kind = "register" <;> simp [reg]
  have enrollIsRegister : w.effect = "enrolled" → i.kind = "register" := by
    intro h
    by_cases reg : i.kind = "register"
    · exact reg
    · change (if i.kind = "register" then "enrolled" else "counter_committed") = "enrolled" at h
      rw [ite_eq_right reg] at h
      have distinct : ("counter_committed" : String) ≠ "enrolled" := by simp
      exact (distinct h).elim
  have counterIsLogin : w.effect = "counter_committed" → i.kind ≠ "register" := by
    intro h reg
    change (if i.kind = "register" then "enrolled" else "counter_committed") = "counter_committed" at h
    rw [ite_eq_left reg] at h
    have distinct : ("enrolled" : String) ≠ "counter_committed" := by simp
    exact distinct h
  have result : w.result ≠ "aborted_clean" ∧ w.result ≠ "successor_eligible" := by
    change ("committed" : String) ≠ "aborted_clean" ∧ "committed" ≠ "successor_eligible"
    simp
  apply good_of_events afterI
  refine commit_events w op result (Or.inr tags) preRunning running ownerSafe
    (Or.inr rfl) ?_ (Or.inr deadline) ?_ ?_ ?_
    (Or.inr ⟨took, exactOwner, preRunning, authority.2.1.1.1, store, host⟩) ?_
  · by_cases h : w.effect = "enrolled"
    · exact Or.inr (eligible (enrollIsRegister h)).2.2.2
    · exact Or.inl h
  · by_cases h : w.effect = "enrolled"
    · exact Or.inr (invitation (enrollIsRegister h))
    · exact Or.inl h
  · by_cases h : w.effect = "counter_committed"
    · obtain ⟨uuid, credential, algorithm, bytes, length, backup, enabled⟩ := key (counterIsLogin h)
      exact Or.inr ⟨enabled, uuid, credential, algorithm, bytes, length, backup⟩
    · exact Or.inl h
  · by_cases h : w.effect = "counter_committed"
    · obtain ⟨equal, allowed⟩ := count (counterIsLogin h)
      refine Or.inr ⟨equal.symm, ?_⟩
      rcases allowed with ⟨priorZero, assertedZero⟩ | increased
      · exact Or.inl ⟨assertedZero, priorZero⟩
      · exact Or.inr increased
    · exact Or.inl h
  · by_cases h : w.effect = "enrolled"
    · have reg := enrollIsRegister h
      obtain ⟨invite, uuid, enabled, _⟩ := eligible reg
      exact Or.inr ⟨invite, uuid, enabled, room reg⟩
    · exact Or.inl h

private theorem commit_decision_ok {p q : State} {i : Input}
    (hq : I q) (preRunning : ¬ p.stopped) (running : ¬ q.stopped)
    (sameOwner : q.owner = p.owner) (op : i.op = "commit")
    (id : i.ceremonyId = q.work.ceremonyId)
    (phase : setOfList ["checked", "committed"] q.work.phase)
    (noLoss : ¬ (observesOwner i ∧ p.owner ≠ "exact")) :
    Good (post p i (commitDecision q i "none")) := by
  have unchangedOk (result : String)
      (tags : result ≠ "aborted_clean" ∧ result ≠ "successor_eligible") :
      Good (post p i (unchanged q result)) :=
    commit_unchanged_ok hq preRunning running op noLoss tags
  have refuseOk (result : String)
      (tags : result ≠ "aborted_clean" ∧ result ≠ "successor_eligible") :
      Good (post p i (refuseWork q result)) :=
    commit_unchanged_ok (clear_I hq) preRunning running op noLoss tags
  have noEqualDeadline : ("none" : String) ≠ "equalDeadline" := by simp
  have noEqualInvitation : ("none" : String) ≠ "equalInvitation" := by simp
  have noDoubleRedeem : ("none" : String) ≠ "doubleRedeem" := by simp
  have noChangedSubject : ("none" : String) ≠ "changedSubject" := by simp
  have noStaleCount : ("none" : String) ≠ "staleCount" := by simp
  have notFalse : (¬ False) = True := propext ⟨fun _ => trivial, fun _ h => h⟩
  -- Simplify the two equality-based time exceptions. Keep the other
  -- mutation guards in their generated form for the branch proofs below.
  simp only [commitDecision, noEqualDeadline, noEqualInvitation, and_false, notFalse, and_true]
  by_cases prior : q.committed (identityOf q i.ceremonyId)
  · have nonzero : (1 : Int) ≠ 0 ∧ ("none" : String) ≠ "repeatCeremony" := by simp
    rw [ite_eq_left prior, ite_eq_left nonzero]
    exact unchangedOk "already_committed" (by simp)
  have zero : ¬ ((0 : Int) ≠ 0 ∧ ("none" : String) ≠ "repeatCeremony") := by simp
  have verified : ¬ ¬ setOfList ["checked", "committed"] q.work.phase := fun absent => absent phase
  rw [ite_eq_right prior, ite_eq_right zero, ite_eq_right verified]
  have checked : q.work.phase = "checked" := by
    rcases (show q.work.phase = "checked" ∨ q.work.phase = "committed" from by
      simpa [setOfList] using phase) with h | retry
    · exact h
    · have recorded := commit_retry_recorded hq.2.2.2.2.2.2.1 phase retry
      exact (prior (by rw [id]; exact recorded)).elim
  have active : q.work.phase ≠ "idle" := by simp [checked]
  by_cases badStore : i.storeLock ≠ "acquired"
  · rw [ite_eq_left badStore]
    exact refuseOk "store_unavailable" (by simp)
  rw [ite_eq_right badStore]
  by_cases badHost : i.hostLock ≠ "acquired"
  · rw [ite_eq_left badHost]
    exact refuseOk "host_unavailable" (by simp)
  rw [ite_eq_right badHost]
  by_cases badAuthority : ¬ (ownerCurrent q ∧ requestCurrent q i.lease)
  · rw [ite_eq_left badAuthority]
    exact refuseOk "authority_lost" (by simp)
  rw [ite_eq_right badAuthority]
  by_cases badClock : i.ceremonyTime = "clock_failure" ∨ i.inviteTime = "clock_failure"
  · rw [ite_eq_left badClock]
    exact refuseOk "clock_failure" (by simp)
  rw [ite_eq_right badClock]
  by_cases expired : i.ceremonyTime ≠ "before"
  · rw [ite_eq_left expired]
    exact refuseOk "expired_ceremony" (by simp)
  rw [ite_eq_right expired]
  by_cases inviteExpired : i.kind = "register" ∧ i.inviteTime ≠ "before"
  · rw [ite_eq_left inviteExpired]
    exact refuseOk "expired_invitation" (by simp)
  rw [ite_eq_right inviteExpired]
  by_cases badInvite : i.kind = "register" ∧
      (((q.invite ≠ "exact" ∨ q.subject.uuid ≠ "U") ∨ ¬ q.subject.enabled) ∨
        (q.redemptions ≠ 0 ∧ ("none" : String) ≠ "doubleRedeem"))
  · rw [ite_eq_left badInvite]
    exact refuseOk "invite_refused" (by simp)
  rw [ite_eq_right badInvite]
  by_cases existing : i.kind = "register" ∧ q.registered
  · rw [ite_eq_left existing]
    exact refuseOk "credential_exists" (by simp)
  rw [ite_eq_right existing]
  by_cases full : i.kind = "register" ∧ i.population = "full"
  · rw [ite_eq_left full]
    exact refuseOk "key_capacity" (by simp)
  rw [ite_eq_right full]
  by_cases changedKey : (i.kind ≠ "register" ∧ ¬ sameKey q.work.snapshot q.subject) ∧
      ("none" : String) ≠ "changedSubject"
  · rw [ite_eq_left changedKey]
    exact refuseOk "subject_changed" (by simp)
  rw [ite_eq_right changedKey]
  by_cases changedCount : (i.kind ≠ "register" ∧
      (q.subject.counter ≠ q.work.snapshot.counter ∨ ¬ countAllowed q.subject.counter q.work.asserted)) ∧
      ("none" : String) ≠ "staleCount"
  · rw [ite_eq_left changedCount]
    exact refuseOk "counter_changed" (by simp)
  rw [ite_eq_right changedCount]
  suffices success : Good (post p i (commitSuccess q i)) by
    -- Reduce the generated and helper conditionals in the same branch before
    -- comparing their state updates and pre-write evidence.
    by_cases reg : i.kind = "register"
    · simpa only [commitSuccess, commitAfter, reg, ite_true] using success
    · simpa only [commitSuccess, commitAfter, reg, ite_false] using success
  refine commit_success_ok hq preRunning running sameOwner op id active
    (not_not.mp badAuthority) (not_not.mp badStore) (not_not.mp badHost)
    (not_not.mp expired) ?_ ?_ ?_ ?_ ?_
  · intro reg
    exact not_not.mp (fun h => inviteExpired ⟨reg, h⟩)
  · intro reg
    exact ⟨not_not.mp (fun h => badInvite ⟨reg, Or.inl (Or.inl (Or.inl h))⟩),
      not_not.mp (fun h => badInvite ⟨reg, Or.inl (Or.inl (Or.inr h))⟩),
      not_not.mp (fun h => badInvite ⟨reg, Or.inl (Or.inr h)⟩),
      not_not.mp (fun h => badInvite ⟨reg, Or.inr ⟨h, noDoubleRedeem⟩⟩)⟩
  · intro reg population
    exact full ⟨reg, population⟩
  · intro login
    exact not_not.mp (fun h => changedKey ⟨⟨login, h⟩, noChangedSubject⟩)
  · intro login
    exact ⟨not_not.mp (fun h => changedCount ⟨⟨login, Or.inl h⟩, noStaleCount⟩),
      not_not.mp (fun h => changedCount ⟨⟨login, Or.inr h⟩, noStaleCount⟩)⟩

private theorem commit_cut {p : State} {i : Input}
    (hp : I p) (running : Running p)
    (op : i.op = "commit") (id : i.ceremonyId = p.work.ceremonyId)
    (phase : setOfList ["checked", "committed"] p.work.phase) : Cut p i := by
  have notPin : ¬ (i.op = "replaceOwner" ∨ i.op = "observeOwner") := by simp [op]
  have notOptions : i.op ≠ "options" := by simp [op]
  have notTake : i.op ≠ "take" := by simp [op]
  have notVerify : i.op ≠ "verify" := by simp [op]
  apply ordinary_cut hp notPin
  intro noLoss
  let q := sampleInvitationTime p i
  apply finish_cut (c := commitDecision q i "none")
  · simp only [AccountBinding.decide, ite_eq_right notPin, ite_eq_right noLoss,
      ite_eq_right notOptions, ite_eq_right notTake, ite_eq_right notVerify, ite_eq_left op] <;> rfl
  · have workFrame : q.work = p.work := by
      change (sampleInvitationTime p i).work = p.work
      rw [sample_frame p i]
    have ownerFrame : q.owner = p.owner := by
      change (sampleInvitationTime p i).owner = p.owner
      rw [sample_frame p i]
    have runningFrame : ¬ q.stopped := by
      change ¬ (sampleInvitationTime p i).stopped
      rw [sample_frame p i] <;> exact running
    exact commit_decision_ok (sample_I hp) running runningFrame ownerFrame op
      (by rw [workFrame]; exact id) (by rw [workFrame]; exact phase) noLoss

theorem commitStep_ok : Pres Running commitStep := by
  intro p w hp running edge
  -- Eliminating the actual action keeps the cut and population domains in the edge.
  -- The decision proof covers any sample or population admitted by those choices.
  unfold commitStep at edge
  obtain ⟨sample, _sampleInCuts, sampledEdge⟩ := holds_choose edge
  obtain ⟨phase, alternatives⟩ := holds_tested sampledEdge
  rcases holds_any alternatives with ordinary | capacity
  · unfold commitFinish at ordinary
    let i := commitInput p.work sample.ceremonyTime sample.inviteTime sample.storeLock sample.hostLock
    exact commit_cut (i := i) hp running rfl rfl phase w ordinary
  · obtain ⟨population, _populationInCuts, capacityEdge⟩ := holds_choose capacity
    obtain ⟨_checked, registerEdge⟩ := holds_tested capacityEdge
    obtain ⟨_register, applied⟩ := holds_tested registerEdge
    let i : Input :=
      { commitInput p.work "before" "before" "acquired" "acquired" with population := population }
    exact commit_cut (i := i) hp running rfl rfl phase w applied

#print axioms commitStep_ok

end
end AccountBinding.Preservation
