import Common

namespace AccountBinding.Preservation

noncomputable section
open Classical
local instance (p : Prop) : Decidable p := Classical.propDecidable p

-- A held slot supplies the hash domain even when the input chooser also
-- permits "none", as in status and logout.
private theorem session_held_hash {p : State} (hp : I p)
    (nonempty : p.slot.phase ≠ "empty") : hashes p.slot.hash := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, ⟨_, _, slot⟩, _⟩ := hp
  simp only [nonempty, ite_false] at slot
  exact slot.2.1

private theorem session_row_owned {p : State} {h : String} (hp : I p)
    (nonempty : p.slot.phase ≠ "empty") (matching : p.slot.hash = h) :
    rowAt p h = "owned" := by
  have domain : hashes h := by
    rw [← matching]
    exact session_held_hash hp nonempty
  exact (owned_at hp domain).mpr ⟨matching, nonempty⟩

private theorem session_nonempty {p : State} {phase : String}
    (h : p.slot.phase = phase) (ne : phase ≠ "empty") : p.slot.phase ≠ "empty" :=
  fun empty => ne (h.symm.trans empty)

private theorem session_activate_I {p : State} (hp : I p) (running : Running p)
    (provisional : p.slot.phase = "provisional") :
    I { p with slot := { p.slot with phase := "live" } } := by
  have nonempty := session_nonempty provisional (by simp)
  rcases hp with ⟨inc, started, commits, consumed, pendingA, pendingB, work, redLo, redHi,
    waterLo, waterHi, ⟨rowA, rowB, slot⟩, _⟩
  refine ⟨inc, started, commits, consumed, pendingA, pendingB, ?_, redLo, redHi,
    waterLo, waterHi, ?_, fun stopped => (running stopped).elim⟩
  · unfold workInvariant at work ⊢
    by_cases idle : p.work.phase = "idle"
    · simpa only [idle, ite_true] using work
    · simp only [idle, ite_false] at work ⊢
      obtain ⟨id, kind, current, used, order, reserved⟩ := work
      exact ⟨id, kind, current, used, order, fun hr => (nonempty (reserved hr).1).elim⟩
  · simp only [nonempty, ite_false] at slot
    have a : p.rowA = "owned" ↔ p.slot.hash = "hashA" := by
      simpa [nonempty] using rowA
    have b : p.rowB = "owned" ↔ p.slot.hash = "hashB" := by
      simpa [nonempty] using rowB
    obtain ⟨_, hash, current, positive, bounded, history⟩ := slot
    change
      (p.rowA = "owned" ↔ p.slot.hash = "hashA" ∧ "live" ≠ "empty") ∧
      (p.rowB = "owned" ↔ p.slot.hash = "hashB" ∧ "live" ≠ "empty") ∧
      (if "live" = "empty" then ({ p.slot with phase := "live" } : Slot) = noSlot
       else ("live" = "provisional" ∨ "live" = "live" ∨ "live" = "retired") ∧
         hashes p.slot.hash ∧ p.slot.lease.incarnation = p.incarnation ∧
         0 < p.slot.lease.slotId ∧ p.slot.lease.slotId ≤ p.highWater ∧ ∃ id, p.started id)
    simpa [a, b] using
      (show hashes p.slot.hash ∧ p.slot.lease.incarnation = p.incarnation ∧
         0 < p.slot.lease.slotId ∧ p.slot.lease.slotId ≤ p.highWater ∧ ∃ id, p.started id from
        ⟨hash, current, positive, bounded, history⟩)

private theorem session_lease_eq {carried actual : Lease}
    (inc : actual.incarnation = carried.incarnation)
    (gen : actual.generation = carried.generation)
    (ticket : actual.ticket = carried.ticket) (id : actual.slotId = carried.slotId) :
    carried = actual := by
  cases carried with
  | mk carriedInc carriedGen carriedTicket carriedId =>
    cases actual with
    | mk actualInc actualGen actualTicket actualId =>
      change actualInc = carriedInc at inc
      change actualGen = carriedGen at gen
      change actualTicket = carriedTicket at ticket
      change actualId = carriedId at id
      cases inc
      cases gen
      cases ticket
      cases id
      rfl

-- Ordinary session decisions preserve the stop bit. The five event checks
-- below can be active even though no session effect commits or inserts a row.
private structure SessionChecks (w : Valuation) : Prop where
  cookie : cookieReentrySafe w
  login : registerLoginSafe w
  lease : reuseSlotSafe w
  abort : w.result ≠ "aborted_clean" ∨
    (rowAt w.s w.inp.hash = "absent" ∧ w.s.slot.phase = "empty")
  activation : deliveryBeforeActivation w

private theorem session_observed_loss {p : State} {i : Input} {c : Change}
    (ordinary : i.op ≠ "observeOwner") (noLoss : ¬ (observesOwner i ∧ p.owner ≠ "exact"))
    (unobserved : i.hostLock = "acquired" → ¬ observesOwner i → c.observed.owner = "none") :
    ((post p i c).inp.hostLock = "acquired" ∧
      setOfList ["replaced", "missing", "uncertain"] (post p i c).observed.owner) →
      (post p i c).s.stopped ∧ (post p i c).result = "authority_lost" := by
  rintro ⟨host, bad⟩
  by_cases seen : observesOwner i
  · have owner : p.owner = "exact" :=
      Classical.byContradiction (fun ne => noLoss ⟨seen, ne⟩)
    rw [post_owner_ordinary (c := c) seen ordinary, owner] at bad
    simp [setOfList] at bad
  · rw [post_owner_unobserved (c := c) seen, unobserved host seen] at bad
    simp [setOfList] at bad

private theorem session_good {p : State} {i : Input} {q : State}
    {result effect : String} {facts : Evidence}
    (hp : I q) (sameStop : q.stopped = p.stopped)
    (ordinary : i.op ≠ "observeOwner") (noLoss : ¬ (observesOwner i ∧ p.owner ≠ "exact"))
    (unobserved : i.hostLock = "acquired" → ¬ observesOwner i → facts.owner = "none")
    (effectDomain : setOfList
      ["none", "retired", "row_deleted", "activated", "advisory_name", "lease_matched",
        "cookie_cleared"] effect)
    (noRevive : result ≠ "logout_unconfirmed")
    (checks : SessionChecks (post p i (emit q result effect facts))) :
    Good (post p i (emit q result effect facts)) := by
  have inactive : ¬ setOfList ["enrolled", "counter_committed"] effect ∧
      effect ≠ "enrolled" ∧ effect ≠ "counter_committed" ∧ effect ≠ "slot_reserved" ∧
      ¬ setOfList ["row_inserted", "insertion_debt"] effect := by
    simp [setOfList] at effectDomain
    rcases effectDomain with e | e | e | e | e | e | e <;>
      simp [setOfList, e]
  obtain ⟨commit, enroll, counter, reserve, insert⟩ := inactive
  refine good_of_events (w := post p i (emit q result effect facts)) hp ?_
  exact {
    repeatCeremony := Or.inl commit
    redemption := Or.inl enroll
    deadline := Or.inl commit
    invitation := Or.inl enroll
    subject := Or.inl counter
    counter := Or.inl counter
    cookie := checks.cookie
    login := checks.login
    lease := checks.lease
    reservation := Or.inl reserve
    eviction := Or.inl reserve
    logout := Or.inl (Or.inl (Or.inr noRevive))
    commit := Or.inl commit
    enrollment := Or.inl enroll
    insertion := fun h => (insert h).elim
    abort := checks.abort
    activation := checks.activation
    stickyStop := fun h => Eq.mpr sameStop h.1
    acquiredOnStop := fun h => (h.1 (Eq.mp sameStop h.2)).elim
    observedLoss := session_observed_loss ordinary noLoss unobserved }

-- Refusals without slot facts report "none" when the owner is unobserved.
private theorem session_unchanged {p : State} {i : Input} {result : String}
    (hp : I p) (ordinary : i.op ≠ "observeOwner")
    (noLoss : ¬ (observesOwner i ∧ p.owner ≠ "exact"))
    (quiet : ¬ setOfList ["mapped", "successor_eligible", "aborted_clean", "logout_unconfirmed"]
      result) : Good (post p i (unchanged p result)) := by
  have excluded : result ≠ "mapped" ∧ result ≠ "successor_eligible" ∧
      result ≠ "aborted_clean" ∧ result ≠ "logout_unconfirmed" := by
    simpa [setOfList] using quiet
  obtain ⟨mapped, successor, abort, revive⟩ := excluded
  change Good (post p i (emit p result "none" noEvidence))
  refine session_good (p := p) (i := i) hp rfl ordinary noLoss (fun _ _ => rfl) (by simp [setOfList]) revive ?_
  constructor
  · exact Or.inl (Or.inr mapped)
  · exact Or.inl successor
  · exact Or.inl (by simp [post, emit])
  · exact Or.inl abort
  · exact Or.inl (by simp [post, emit])

private theorem session_retired {p : State} {i : Input} {result : String}
    (hp : I p) (nonempty : p.slot.phase ≠ "empty") (ordinary : i.op ≠ "observeOwner")
    (noLoss : ¬ (observesOwner i ∧ p.owner ≠ "exact"))
    (seen : i.hostLock = "acquired" → observesOwner i)
    (localResult : setOfList ["cleanup_pending", "signed_out", "binding_refused"] result) :
    Good (post p i (emit (retire p) result "retired" (slotFacts p i.hash))) := by
  simp [setOfList] at localResult
  rcases localResult with rfl | rfl | rfl <;>
    refine session_good (p := p) (i := i) (retire_I hp nonempty) rfl ordinary noLoss
      (fun host miss => (miss (seen host)).elim) (by simp [setOfList]) (by simp) ?_ <;>
    constructor <;>
    simp [post, emit, cookieReentrySafe, registerLoginSafe, reuseSlotSafe,
      deliveryBeforeActivation]

private theorem session_deliver_seen {i : Input} (op : i.op = "deliver")
    (host : i.hostLock = "acquired") : observesOwner i := by
  simp [observesOwner, op, host, setOfList]

private theorem session_logout_seen {i : Input} (op : i.op = "logout")
    (host : i.hostLock = "acquired") : observesOwner i := by
  simp [observesOwner, op, host, setOfList]

private theorem session_both_locks_seen {i : Input}
    (op : i.op = "status" ∨ i.op = "eligibility")
    (store : i.storeLock = "acquired") (host : i.hostLock = "acquired") :
    observesOwner i := by
  rcases op with status | eligibility
  · simp [observesOwner, status, store, host, setOfList]
  · simp [observesOwner, eligibility, store, host, setOfList]

private theorem session_delivery_cut {p : State} {i : Input} (hp : I p)
    (running : Running p) (op : i.op = "deliver") (hash : i.hash = p.slot.hash)
    (domain : deliveries i.fault) : Cut p i := by
  have ordinary : i.op ≠ "observeOwner" := by simp [op]
  refine ordinary_cut (i := i) hp (by simp [op]) ?_
  intro loss
  refine finish_cut (p := p) (i := i) (c := deliverDecision p i)
    (by simp [AccountBinding.decide, op, loss]) ?_
  have seen := session_deliver_seen (i := i) op
  simp only [deliverDecision]
  by_cases stale : p.slot.phase ≠ "provisional" ∨ p.slot.lease ≠ i.lease
  · simp only [ite_eq_left stale]
    exact session_unchanged hp ordinary loss (by simp [setOfList])
  simp only [ite_eq_right stale]
  have provisional : p.slot.phase = "provisional" :=
    Classical.byContradiction (fun bad => stale (Or.inl bad))
  have lease : i.lease = p.slot.lease :=
    (Classical.byContradiction (fun bad => stale (Or.inr bad)) :
      p.slot.lease = i.lease).symm
  have nonempty := session_nonempty provisional (by simp)
  by_cases clean : i.fault = "abort_clean"
  · simp only [ite_eq_left clean]
    have sameStop : (eraseOwned p).stopped = p.stopped := by
      by_cases firstRow : p.slot.hash = "hashA" <;> simp [eraseOwned, putRow, firstRow]
    refine session_good (p := p) (i := i) (erase_I hp nonempty) sameStop ordinary loss
      (fun host miss => (miss (seen host)).elim) (by simp [setOfList]) (by simp) ?_
    have erased : rowAt (eraseOwned p) i.hash = "absent" := by
      rw [hash]
      exact erase_row hp nonempty
    exact ⟨Or.inl (Or.inr (by simp [post, emit])), Or.inl (by simp [post, emit]),
      Or.inl (by simp [post, emit]), Or.inr ⟨erased, rfl⟩,
      Or.inl (by simp [post, emit])⟩
  simp only [ite_eq_right clean]
  by_cases noHost : i.hostLock ≠ "acquired"
  · simp only [ite_eq_left noHost]
    exact session_unchanged hp ordinary loss (by simp [setOfList])
  simp only [ite_eq_right noHost]
  have host : i.hostLock = "acquired" := Classical.byContradiction noHost
  by_cases retireSlot : (((i.fault = "abort_busy" ∨ i.fault = "release_failed") ∨
      i.sessionTime ≠ "before") ∨ ¬ ownerCurrent p) ∨ ¬ sameKey p.slot.subject p.subject
  · simp only [ite_eq_left retireSlot]
    exact session_retired hp nonempty ordinary loss seen (by simp [setOfList])
  simp only [ite_eq_right retireSlot]
  by_cases pendingDelivery : i.fault = "pending"
  · simp only [ite_eq_left pendingDelivery]
    exact session_unchanged hp ordinary loss (by simp [setOfList])
  simp only [ite_eq_right pendingDelivery]
  have complete : i.fault = "complete" := by
    have busy : i.fault ≠ "abort_busy" :=
      fun h => retireSlot (Or.inl (Or.inl (Or.inl (Or.inl h))))
    have release : i.fault ≠ "release_failed" :=
      fun h => retireSlot (Or.inl (Or.inl (Or.inl (Or.inr h))))
    simpa [deliveries, setOfList, pendingDelivery, release, clean, busy] using domain
  have before : i.sessionTime = "before" := Classical.byContradiction
    (fun bad => retireSlot (Or.inl (Or.inl (Or.inr bad))))
  have current : ownerCurrent p := Classical.byContradiction
    (fun bad => retireSlot (Or.inl (Or.inr bad)))
  have owned := session_row_owned hp nonempty hash.symm
  let q : State := { p with slot := { p.slot with phase := "live" } }
  have owner : (post p i (emit q "delivered" "activated" (slotFacts p i.hash))).observed.owner =
      "exact" :=
    (post_owner_ordinary (c := emit q "delivered" "activated" (slotFacts p i.hash))
      (seen host) ordinary).trans current.1
  refine session_good (p := p) (i := i) (session_activate_I hp running provisional)
    rfl ordinary loss
    (fun lock miss => (miss (seen lock)).elim) (by simp [setOfList]) (by simp) ?_
  exact ⟨Or.inl (Or.inr (by simp [post, emit])), Or.inl (by simp [post, emit]),
    Or.inl (by simp [post, emit]), Or.inl (by simp [post, emit]),
    Or.inr ⟨op, complete, lease, before, host, provisional, owned, owner, running, rfl⟩⟩

private theorem session_cookie_cut {p : State} {i : Input} (hp : I p)
    (op : i.op = "status") : Cut p i := by
  have ordinary : i.op ≠ "observeOwner" := by simp [op]
  refine ordinary_cut (i := i) hp (by simp [op]) ?_
  intro loss
  refine finish_cut (p := p) (i := i) (c := statusDecision p i "none")
    (by simp [AccountBinding.decide, op, loss]) ?_
  simp only [statusDecision]
  by_cases unavailable : (((¬ ownerCurrent p ∨ i.hostLock ≠ "acquired") ∨
      i.storeLock ≠ "acquired") ∨ i.sessionTime = "clock_failure")
  · simp only [ite_eq_left unavailable]
    exact session_unchanged hp ordinary loss (by simp [setOfList])
  simp only [ite_eq_right unavailable]
  have store : i.storeLock = "acquired" :=
    Classical.byContradiction (fun bad => unavailable (Or.inl (Or.inr bad)))
  have seen := session_both_locks_seen (i := i) (Or.inl op) store
  by_cases expire : (p.slot.phase = "live" ∧ p.slot.hash = i.hash) ∧
      (i.sessionTime ≠ "before" ∨ ¬ sameKey p.slot.subject p.subject)
  · simp only [ite_eq_left expire]
    exact session_retired hp (session_nonempty expire.1.1 (by simp)) ordinary loss seen
      (by simp [setOfList])
  simp only [ite_eq_right expire]
  by_cases matching : p.slot.phase = "live" ∧ p.slot.hash = i.hash
  · simp only [ite_eq_left matching]
    have owned := session_row_owned hp (session_nonempty matching.1 (by simp)) matching.2
    refine session_good (p := p) (i := i) hp rfl ordinary loss (fun host miss => (miss (seen host)).elim)
      (by simp [setOfList]) (by simp) ?_
    exact ⟨Or.inr ⟨matching.1, matching.2, owned, rfl⟩, Or.inl (by simp [post, emit]),
      Or.inl (by simp [post, emit]), Or.inl (by simp [post, emit]),
      Or.inl (by simp [post, emit])⟩
  simp only [ite_eq_right matching]
  have noAdopt : ¬ (((("none" : String) = "cookieReentry" ∧ p.slot.phase = "empty") ∧
      i.sessionTime = "before") ∧ setOfList ["prior", "stranded"] (rowAt p i.hash)) := by
    simp
  simp only [ite_eq_right noAdopt]
  exact session_unchanged hp ordinary loss (by simp [setOfList])

private theorem session_eligibility_cut {p : State} {i : Input} (hp : I p)
    (op : i.op = "eligibility") : Cut p i := by
  have ordinary : i.op ≠ "observeOwner" := by simp [op]
  refine ordinary_cut (i := i) hp (by simp [op]) ?_
  intro loss
  refine finish_cut (p := p) (i := i) (c := accessDecision p i "none")
    (by simp [AccountBinding.decide, op, loss]) ?_
  simp only [accessDecision]
  by_cases stale : ((p.slot.phase ≠ "live" ∨ p.slot.hash ≠ i.hash) ∨
      ¬ ((p.slot.lease.incarnation = i.lease.incarnation ∧
        p.slot.lease.generation = i.lease.generation) ∧ p.slot.lease.ticket = i.lease.ticket)) ∨
      (p.slot.lease.slotId ≠ i.lease.slotId ∧ ("none" : String) ≠ "reuseSlot")
  · simp only [ite_eq_left stale]
    exact session_unchanged hp ordinary loss (by simp [setOfList])
  simp only [ite_eq_right stale]
  have live : p.slot.phase = "live" :=
    Classical.byContradiction (fun bad => stale (Or.inl (Or.inl (Or.inl bad))))
  have connected : (p.slot.lease.incarnation = i.lease.incarnation ∧
      p.slot.lease.generation = i.lease.generation) ∧ p.slot.lease.ticket = i.lease.ticket :=
    Classical.byContradiction (fun bad => stale (Or.inl (Or.inr bad)))
  have slotId : p.slot.lease.slotId = i.lease.slotId :=
    Classical.byContradiction (fun bad => stale (Or.inr ⟨bad, by simp⟩))
  have lease := session_lease_eq connected.1.1 connected.1.2 connected.2 slotId
  by_cases unavailable : (((¬ ownerCurrent p ∨ i.hostLock ≠ "acquired") ∨
      i.storeLock ≠ "acquired") ∨ i.sessionTime = "clock_failure")
  · simp only [ite_eq_left unavailable]
    exact session_unchanged hp ordinary loss (by simp [setOfList])
  simp only [ite_eq_right unavailable]
  have store : i.storeLock = "acquired" :=
    Classical.byContradiction (fun bad => unavailable (Or.inl (Or.inr bad)))
  have seen := session_both_locks_seen (i := i) (Or.inr op) store
  by_cases expire : i.sessionTime ≠ "before" ∨ ¬ sameKey p.slot.subject p.subject
  · simp only [ite_eq_left expire]
    exact session_retired hp (session_nonempty live (by simp)) ordinary loss seen
      (by simp [setOfList])
  simp only [ite_eq_right expire]
  by_cases lifecycle : p.slot.kind ≠ "login" ∧ ("none" : String) ≠ "registerLogin"
  · simp only [ite_eq_left lifecycle]
    refine session_good (p := p) (i := i) hp rfl ordinary loss (fun host miss => (miss (seen host)).elim)
      (by simp [setOfList]) (by simp) ?_
    exact ⟨Or.inl (Or.inr (by simp [post, emit])), Or.inl (by simp [post, emit]),
      Or.inr lease, Or.inl (by simp [post, emit]), Or.inl (by simp [post, emit])⟩
  simp only [ite_eq_right lifecycle]
  have login : p.slot.kind = "login" :=
    Classical.byContradiction (fun bad => lifecycle ⟨bad, by simp⟩)
  refine session_good (p := p) (i := i) hp rfl ordinary loss (fun host miss => (miss (seen host)).elim)
    (by simp [setOfList]) (by simp) ?_
  exact ⟨Or.inl (Or.inr (by simp [post, emit])), Or.inr login, Or.inr lease,
    Or.inl (by simp [post, emit]), Or.inl (by simp [post, emit])⟩

private theorem session_logout_cut {p : State} {i : Input} (hp : I p)
    (op : i.op = "logout") : Cut p i := by
  have ordinary : i.op ≠ "observeOwner" := by simp [op]
  refine ordinary_cut (i := i) hp (by simp [op]) ?_
  intro loss
  refine finish_cut (p := p) (i := i) (c := logoutDecision p i)
    (by simp [AccountBinding.decide, op, loss]) ?_
  have seen := session_logout_seen (i := i) op
  simp only [logoutDecision]
  by_cases unavailable : ¬ ownerCurrent p ∨ i.hostLock ≠ "acquired"
  · simp only [ite_eq_left unavailable]
    exact session_unchanged hp ordinary loss (by simp [setOfList])
  simp only [ite_eq_right unavailable]
  by_cases matching : p.slot.hash = i.hash ∧ setOfList ["live", "provisional"] p.slot.phase
  · simp only [ite_eq_left matching]
    have nonempty : p.slot.phase ≠ "empty" := by
      intro empty
      have phase := matching.2
      simp [setOfList, empty] at phase
    exact session_retired hp nonempty ordinary loss seen (by simp [setOfList])
  simp only [ite_eq_right matching]
  by_cases absent : rowAt p i.hash = "absent"
  · simp only [ite_eq_left absent]
    refine session_good (p := p) (i := i) hp rfl ordinary loss (fun host miss => (miss (seen host)).elim)
      (by simp [setOfList]) (by simp) ?_
    constructor <;>
      simp [post, emit, cookieReentrySafe, registerLoginSafe, reuseSlotSafe,
        deliveryBeforeActivation]
  simp only [ite_eq_right absent]
  exact session_unchanged hp ordinary loss (by simp [setOfList])

private theorem session_deliver {p : State} {w : Valuation} {carried : Lease}
    {fault clock fence : String} (hp : I p) (running : Running p)
    (domain : deliveries fault) (edge : Holds w (deliver p carried fault clock fence)) :
    Good w := by
  unfold deliver at edge
  obtain ⟨_nonempty, input⟩ := holds_tested edge
  exact session_delivery_cut (i := deliveryInput p.slot carried fault clock fence)
    hp running rfl rfl domain w input

private theorem session_cookie {p : State} {w : Valuation} {hash clock store fence : String}
    (hp : I p) (edge : Holds w (checkCookie p hash clock store fence "none")) : Good w :=
  session_cookie_cut (i := cookieInput hash clock store fence) hp rfl w edge

private theorem session_eligibility {p : State} {w : Valuation} {carried : Lease}
    {clock store fence : String} (hp : I p)
    (edge : Holds w (probeEligibility p carried clock store fence "none")) : Good w :=
  session_eligibility_cut (i := accessInput p.slot carried clock store fence) hp rfl w edge

theorem deliveryStep_ok : Pres Running deliveryStep := by
  intro p w hp running edge
  unfold deliveryStep at edge
  rcases holds_any edge with exactDelivery | rest
  · obtain ⟨fault, domain, action⟩ := holds_choose exactDelivery
    exact session_deliver (carried := p.slot.lease) (fault := fault) (clock := "before")
      (fence := "acquired") hp running domain action
  rcases holds_any rest with alteredLease | rest
  · obtain ⟨difference, _domain, action⟩ := holds_choose alteredLease
    exact session_deliver (carried := leaseVariant p.slot.lease difference) (fault := "complete")
      (clock := "before") (fence := "acquired") hp running (by simp [deliveries, setOfList]) action
  rcases holds_any rest with later | unavailable
  · obtain ⟨clock, _domain, action⟩ := holds_choose later
    exact session_deliver (carried := p.slot.lease) (fault := "complete") (clock := clock)
      (fence := "acquired") hp running (by simp [deliveries, setOfList]) action
  · obtain ⟨fence, _domain, action⟩ := holds_choose unavailable
    exact session_deliver (carried := p.slot.lease) (fault := "complete") (clock := "before")
      (fence := fence) hp running (by simp [deliveries, setOfList]) action

theorem cookieStep_ok : Pres Running cookieStep := by
  intro p w hp _running edge
  unfold cookieStep at edge
  rcases holds_any edge with ordinary | checked
  · obtain ⟨hash, _domain, action⟩ := holds_choose ordinary
    exact session_cookie (hash := hash) (clock := "before") (store := "acquired")
      (fence := "acquired") hp action
  obtain ⟨_live, rest⟩ := holds_tested checked
  rcases holds_any rest with later | rest
  · obtain ⟨clock, _domain, action⟩ := holds_choose later
    exact session_cookie (hash := p.slot.hash) (clock := clock) (store := "acquired")
      (fence := "acquired") hp action
  rcases holds_any rest with storeBusy | hostBusy
  · obtain ⟨store, _domain, action⟩ := holds_choose storeBusy
    exact session_cookie (hash := p.slot.hash) (clock := "before") (store := store)
      (fence := "acquired") hp action
  · obtain ⟨fence, _domain, action⟩ := holds_choose hostBusy
    exact session_cookie (hash := p.slot.hash) (clock := "before") (store := "acquired")
      (fence := fence) hp action

theorem eligibilityStep_ok : Pres Running eligibilityStep := by
  intro p w hp _running edge
  unfold eligibilityStep at edge
  obtain ⟨_nonempty, alternatives⟩ := holds_tested edge
  rcases holds_any alternatives with leaseChoice | rest
  · obtain ⟨difference, _domain, action⟩ := holds_choose leaseChoice
    exact session_eligibility (carried := leaseVariant p.slot.lease difference) (clock := "before")
      (store := "acquired") (fence := "acquired") hp action
  rcases holds_any rest with later | rest
  · obtain ⟨clock, _domain, action⟩ := holds_choose later
    exact session_eligibility (carried := p.slot.lease) (clock := clock)
      (store := "acquired") (fence := "acquired") hp action
  rcases holds_any rest with storeBusy | hostBusy
  · obtain ⟨store, _domain, action⟩ := holds_choose storeBusy
    exact session_eligibility (carried := p.slot.lease) (clock := "before")
      (store := store) (fence := "acquired") hp action
  · obtain ⟨fence, _domain, action⟩ := holds_choose hostBusy
    exact session_eligibility (carried := p.slot.lease) (clock := "before")
      (store := "acquired") (fence := fence) hp action

theorem logoutStep_ok : Pres Running logoutStep := by
  intro p w hp _running edge
  unfold logoutStep at edge
  obtain ⟨hash, _hashDomain, locksChoice⟩ := holds_choose edge
  obtain ⟨fence, _lockDomain, action⟩ := holds_choose locksChoice
  exact session_logout_cut (i := logoutInput hash fence) hp rfl w action

#print axioms deliveryStep_ok
#print axioms cookieStep_ok
#print axioms eligibilityStep_ok
#print axioms logoutStep_ok

end
end AccountBinding.Preservation
