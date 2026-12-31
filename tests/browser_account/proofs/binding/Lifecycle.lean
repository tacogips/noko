import Common

namespace AccountBinding.Preservation

noncomputable section
open Classical
local instance (p : Prop) : Decidable p := Classical.propDecidable p

-- The result and effect exclusions discharge inactive event obligations.
-- Each caller supplies the deletion and authority conditions.
private theorem quiet_post {p q : State} {i : Input} {r e : String} {f : Evidence}
    (hi : I q)
    (result : ¬ setOfList ["mapped", "successor_eligible", "aborted_clean"] r)
    (effect : ¬ setOfList ["enrolled", "counter_committed", "lease_matched", "slot_reserved",
      "row_inserted", "insertion_debt", "activated"] e)
    (logout : reviveLogoutSafe (post p i (emit q r e f)))
    (sticky : p.stopped → i.op ≠ "restart" → q.stopped)
    (noStart : q.stopped → p.stopped)
    (owner : i.hostLock ≠ "acquired" ∨
      (post p i (emit q r e f)).observed.owner = "exact") :
    Good (post p i (emit q r e f)) := by
  have resultTags :
      r ≠ "mapped" ∧ r ≠ "successor_eligible" ∧ r ≠ "aborted_clean" := by
    simpa [setOfList] using result
  obtain ⟨mapped, successor, abort⟩ := resultTags
  have effectTags :
      e ≠ "enrolled" ∧ e ≠ "counter_committed" ∧ e ≠ "lease_matched" ∧
      e ≠ "slot_reserved" ∧ e ≠ "row_inserted" ∧ e ≠ "insertion_debt" ∧
      e ≠ "activated" := by
    simpa [setOfList] using effect
  obtain ⟨enroll, counter, lease, reserve, inserted, debt, activated⟩ := effectTags
  have noCommit : ¬ didCommit (post p i (emit q r e f)) := by
    change ¬ setOfList ["enrolled", "counter_committed"] e
    simp [setOfList, enroll, counter]
  have noInsertion : ¬ setOfList ["row_inserted", "insertion_debt"] e := by
    simp [setOfList, inserted, debt]
  apply good_of_events hi
  refine { repeatCeremony := Or.inl noCommit
           redemption := Or.inl enroll
           deadline := Or.inl noCommit
           invitation := Or.inl enroll
           subject := Or.inl counter
           counter := Or.inl counter
           cookie := Or.inl (Or.inr mapped)
           login := Or.inl successor
           lease := Or.inl lease
           reservation := Or.inl reserve
           eviction := Or.inl reserve
           logout := logout
           commit := Or.inl noCommit
           enrollment := Or.inl enroll
           insertion := fun h => (noInsertion h).elim
           abort := Or.inl abort
           activation := Or.inl activated
           stickyStop := fun h => sticky h.1 h.2
           acquiredOnStop := fun h => (h.1 (noStart h.2)).elim
           observedLoss := ?_ }
  intro h
  rcases owner with unavailable | exactOwner
  · exact (unavailable h.1).elim
  · have observed := h.2
    rw [exactOwner] at observed
    simp [setOfList] at observed

private theorem quiet_same_stop {p q : State} {i : Input} {r e : String} {f : Evidence}
    (hi : I q) (stopped : q.stopped = p.stopped)
    (result : ¬ setOfList ["mapped", "successor_eligible", "aborted_clean"] r)
    (effect : ¬ setOfList ["enrolled", "counter_committed", "lease_matched", "slot_reserved",
      "row_inserted", "insertion_debt", "activated"] e)
    (logout : reviveLogoutSafe (post p i (emit q r e f)))
    (owner : i.hostLock ≠ "acquired" ∨
      (post p i (emit q r e f)).observed.owner = "exact") :
    Good (post p i (emit q r e f)) :=
  quiet_post hi result effect logout (fun h _ => Eq.mpr stopped h) (Eq.mp stopped) owner

private theorem quiet_unchanged {p q : State} {i : Input} {r : String}
    (hi : I q) (stopped : q.stopped = p.stopped)
    (result : ¬ setOfList ["mapped", "successor_eligible", "aborted_clean"] r)
    (logout : reviveLogoutSafe (post p i (unchanged q r)))
    (owner : i.hostLock ≠ "acquired" ∨ (post p i (unchanged q r)).observed.owner = "exact") :
    Good (post p i (unchanged q r)) :=
  quiet_same_stop (e := "none") (f := noEvidence) hi stopped result
    (by simp [setOfList]) logout owner

private theorem put_nonowned_I {p : State} {h row : String}
    (hp : I p) (hh : hashes h) (old : rowAt p h ≠ "owned") (newRow : row ≠ "owned") :
    I (putRow p h row) := by
  rcases hp with ⟨inc, started, commits, consumed, pendingA, pendingB, work, redLo, redHi,
    waterLo, waterHi, ⟨rowA, rowB, slot⟩, stopped⟩
  rcases hashes_cases hh with rfl | rfl
  · have notHeld : ¬ (p.slot.hash = "hashA" ∧ p.slot.phase ≠ "empty") :=
      fun held => old (by simpa [rowAt] using Iff.mpr rowA held)
    rw [show putRow p "hashA" row = { p with rowA := row } by simp [putRow]]
    exact ⟨inc, started, commits, consumed, pendingA, pendingB, work, redLo, redHi,
      waterLo, waterHi, ⟨⟨fun h => (newRow h).elim, fun h => (notHeld h).elim⟩, rowB, slot⟩,
      stopped⟩
  · have notHeld : ¬ (p.slot.hash = "hashB" ∧ p.slot.phase ≠ "empty") :=
      fun held => old (by simpa [rowAt] using Iff.mpr rowB held)
    rw [show putRow p "hashB" row = { p with rowB := row } by simp [putRow]]
    exact ⟨inc, started, commits, consumed, pendingA, pendingB, work, redLo, redHi,
      waterLo, waterHi, ⟨rowA, ⟨fun h => (newRow h).elim, fun h => (notHeld h).elim⟩, slot⟩,
      stopped⟩

private theorem delete_unconfirmed_safe {p : State} {hash fault : String}
    (hp : I p) (hh : hashes hash)
    (allowed : ¬ (rowAt p hash = "owned" ∧
      ¬ (p.slot.hash = hash ∧ p.slot.phase = "retired"))) :
    reviveLogoutSafe (post p (deleteInput hash fault) (unchanged p "logout_unconfirmed")) := by
  by_cases sameHash : p.slot.hash = hash
  · have notLive : p.slot.phase ≠ "live" := by
      intro live
      have nonempty : p.slot.phase ≠ "empty" := by simp [live]
      have owned : rowAt p hash = "owned" := Iff.mpr (owned_at hp hh) ⟨sameHash, nonempty⟩
      exact allowed ⟨owned, fun held => by simpa [live] using held.2⟩
    simp [reviveLogoutSafe, post, unchanged, notLive]
  · simp [reviveLogoutSafe, post, unchanged, deleteInput, sameHash]

private theorem delete_decision_good {p : State} {hash fault : String} (hp : I p)
    (hh : hashes hash) :
    Good (post p (deleteInput hash fault) (deleteDecision p (deleteInput hash fault) "none")) := by
  let i := deleteInput hash fault
  let held : Prop := p.slot.hash = hash ∧ p.slot.phase = "retired"
  let blocked : Prop := rowAt p hash = "owned" ∧ ¬ held
  let confirmed : Prop := setOfList ["confirmed", "absent"] fault
  change Good (post p i
    (if blocked then unchanged p "retirement_required"
      else if confirmed then
        emit (if held then eraseOwned p else putRow p hash "absent")
          "signed_out" "cookie_cleared" (slotFacts p hash)
      else if (held ∧ p.slot.kind = "login") ∧ "none" = "reviveLogout" then
        emit { p with slot := { p.slot with phase := "live" } }
          "logout_unconfirmed" "reactivated" (slotFacts p hash)
      else unchanged p "logout_unconfirmed"))
  have noHost : i.hostLock ≠ "acquired" := by simp [i, deleteInput, noInput]
  by_cases refuse : blocked
  · simp only [refuse, ite_true]
    exact quiet_unchanged hp rfl (by simp [setOfList])
      (by simp [reviveLogoutSafe, post, unchanged]) (Or.inl noHost)
  · simp only [refuse, ite_false]
    by_cases erased : confirmed
    · simp only [erased, ite_true]
      by_cases holdsSlot : held
      · simp only [holdsSlot, ite_true]
        have nonempty : p.slot.phase ≠ "empty" := by
          have retired : p.slot.phase = "retired" := holdsSlot.2
          simp [retired]
        exact quiet_same_stop (erase_I hp nonempty)
          (by
            by_cases ha : p.slot.hash = "hashA" <;> simp [eraseOwned, putRow, ha])
          (by simp [setOfList]) (by simp [setOfList])
          (by simp [reviveLogoutSafe, post, emit]) (Or.inl noHost)
      · simp only [holdsSlot, ite_false]
        have nonowned : rowAt p hash ≠ "owned" := fun owned => refuse ⟨owned, holdsSlot⟩
        have frame : (putRow p hash "absent").stopped = p.stopped := by
          rcases hashes_cases hh with rfl | rfl <;> simp [putRow]
        exact quiet_same_stop (put_nonowned_I hp hh nonowned (by simp)) frame
          (by simp [setOfList]) (by simp [setOfList])
          (by simp [reviveLogoutSafe, post, emit]) (Or.inl noHost)
    · have noRevival : ¬ ((held ∧ p.slot.kind = "login") ∧ "none" = "reviveLogout") := by
        simp
      simp only [erased, noRevival, ite_false]
      exact quiet_unchanged hp rfl (by simp [setOfList])
        (delete_unconfirmed_safe hp hh refuse) (Or.inl noHost)

theorem deletionStep_ok : Pres Both deletionStep := by
  intro p w hp _ hw
  unfold deletionStep at hw
  obtain ⟨hash, hh, choice⟩ := holds_choose hw
  obtain ⟨fault, _faultInDomain, edge⟩ := holds_choose choice
  unfold deleteRow at edge
  obtain ⟨_, applied⟩ := holds_tested edge
  have cut : Cut p (deleteInput hash fault) :=
    finish_cut
      (by simp [AccountBinding.decide, observesOwner, deleteInput, noInput])
      (delete_decision_good hp hh)
  exact cut w applied

private theorem owner_replace_cut {p : State} (hp : I p) (pins : String) :
    Cut p { noInput with op := "replaceOwner", rawClass := pins } := by
  let i : Input := { noInput with op := "replaceOwner", rawClass := pins }
  change Cut p i
  apply finish_cut (c := unchanged { p with owner := pins } "owner_observed")
  · rw [decide_pin (Or.inl (show i.op = "replaceOwner" from rfl))]
    simp [pinDecision, i]
  · exact quiet_unchanged (owner_I pins hp) rfl (by simp [setOfList])
      (by simp [reviveLogoutSafe, post, unchanged])
      (Or.inl (by simp [i, noInput]))

private theorem owner_observe_cut {p : State} (hp : I p) (pins : String) :
    Cut p { noInput with op := "observeOwner", rawClass := pins, hostLock := "acquired" } := by
  let i : Input := { noInput with op := "observeOwner", rawClass := pins, hostLock := "acquired" }
  change Cut p i
  have op : i.op = "observeOwner" := rfl
  have seen : observesOwner i := by simp [observesOwner, i, setOfList]
  by_cases pin : pins = "exact"
  · apply finish_cut (c := unchanged { p with owner := pins } "owner_observed")
    · rw [decide_pin (Or.inr op)]
      simp [pinDecision, i, pin]
    · have exactOwner :
          (post p i (unchanged { p with owner := pins } "owner_observed")).observed.owner =
            "exact" := (post_owner_observed seen op).trans pin
      exact quiet_unchanged (owner_I pins hp) rfl (by simp [setOfList])
        (by simp [reviveLogoutSafe, post, unchanged]) (Or.inr exactOwner)
  · exact observed_pin_loss_cut hp op seen pin

theorem ownerStep_ok : Pres Both ownerStep := by
  intro p w hp _ hw
  unfold ownerStep at hw
  obtain ⟨op, hops, choice⟩ := holds_choose hw
  obtain ⟨pins, _pinInDomain, edge⟩ := holds_choose choice
  have casesOp : op = "replaceOwner" ∨ op = "observeOwner" := by
    simpa [setOfList] using hops
  rcases casesOp with rfl | rfl
  · apply owner_replace_cut hp pins w
    simpa [sampleOwner, noInput] using edge
  · apply owner_observe_cut hp pins w
    simpa [sampleOwner] using edge

theorem idleCut_ok : Pres Both idleCut := by
  intro p w hp _ hw
  let i : Input := { noInput with op := "idle" }
  have cut : Cut p i := by
    apply finish_cut (c := unchanged p "idle")
    · simp [AccountBinding.decide, observesOwner, i, noInput]
    · exact quiet_unchanged hp rfl (by simp [setOfList])
        (by simp [reviveLogoutSafe, post, unchanged]) (Or.inl (by simp [i, noInput]))
  exact cut w hw

private def restartedState (p : State) (a b : String) : State :=
  { p with
    rowA := a
    rowB := b
    slot := noSlot
    incarnation := 2
    owner := "exact"
    stopped := False
    ceremonyA := noCeremony
    ceremonyB := noCeremony
    work := noWork }

private theorem restarted_I {p : State} {a b : String} (hp : I p)
    (initialIncarnation : p.incarnation = 1) (rowA : a ≠ "owned") (rowB : b ≠ "owned") :
    I (restartedState p a b) := by
  rcases hp with ⟨_, started, commits, consumed, _, _, _, redLo, redHi,
    waterLo, waterHi, _, _⟩
  refine ⟨Or.inr rfl, ?_, commits, consumed, ?_, ?_, ?_, redLo, redHi,
    waterLo, waterHi, ?_, ?_⟩
  · intro id used
    have earlier : id = "A1" ∨ id = "B1" := by
      simpa [initialIncarnation] using started id used
    exact earlier.elim Or.inl (fun h => Or.inr (Or.inl h))
  · simp [pendingInvariant, pending, restartedState, noCeremony]
  · simp [pendingInvariant, pending, restartedState, noCeremony]
  · simp [workInvariant, restartedState, noWork]
  · simp [slotInvariant, restartedState, noSlot, rowA, rowB]
  · simp [restartedState]

private theorem restart_post {p : State} {a b e : String} (hp : I p)
    (initialIncarnation : p.incarnation = 1) (rowA : a ≠ "owned") (rowB : b ≠ "owned")
    (effect : ¬ setOfList ["enrolled", "counter_committed", "lease_matched", "slot_reserved",
      "row_inserted", "insertion_debt", "activated"] e) :
    Good (post p { noInput with op := "restart", fault := "crash" }
      (emit (restartedState p a b) "restarted" e (slotFacts p p.slot.hash))) := by
  apply quiet_post (r := "restarted") (restarted_I hp initialIncarnation rowA rowB)
    (by simp [setOfList]) effect
  · simp [reviveLogoutSafe, post, emit]
  · intro _ notRestart
    exact (notRestart rfl).elim
  · intro stopped
    change False at stopped
    exact False.elim stopped
  · exact Or.inl (by simp [noInput])

private theorem restart_decision_good {p : State} (hp : I p)
    (initialIncarnation : p.incarnation = 1) :
    Good (post p { noInput with op := "restart", fault := "crash" } (restartDecision p)) := by
  have modeledA : hashes "hashA" := by simp [hashes, setOfList]
  have modeledB : hashes "hashB" := by simp [hashes, setOfList]
  have ownedA := owned_at hp modeledA
  have ownedB := owned_at hp modeledB
  by_cases empty : p.slot.phase = "empty"
  · have rowA : p.rowA ≠ "owned" := by simpa [rowAt, empty] using ownedA
    have rowB : p.rowB ≠ "owned" := by simpa [rowAt, empty] using ownedB
    simpa [restartDecision, empty, restartedState, cancelWork] using
      (restart_post hp initialIncarnation rowA rowB (e := "none") (by simp [setOfList]))
  · have hash : hashes p.slot.hash := by
      obtain ⟨_, _, _, _, _, _, _, _, _, _, _, ⟨_, _, slot⟩, _⟩ := hp
      simp only [empty, ite_false] at slot
      exact slot.2.1
    rcases hashes_cases hash with hashA | hashB
    · have rowB : p.rowB ≠ "owned" := by simpa [rowAt, hashA] using ownedB
      simpa [restartDecision, empty, restartedState, cancelWork, putRow, hashA] using
        (restart_post hp initialIncarnation (show "stranded" ≠ "owned" by simp) rowB
          (e := "row_stranded") (by simp [setOfList]))
    · have rowA : p.rowA ≠ "owned" := by simpa [rowAt, hashB] using ownedA
      simpa [restartDecision, empty, restartedState, cancelWork, putRow, hashB] using
        (restart_post hp initialIncarnation rowA (show "stranded" ≠ "owned" by simp)
          (e := "row_stranded") (by simp [setOfList]))

theorem crashRestart_ok : Pres Both crashRestart := by
  intro p w hp _ hw
  unfold crashRestart at hw
  obtain ⟨initialIncarnation, applied⟩ := holds_tested hw
  let i : Input := { noInput with op := "restart", fault := "crash" }
  have cut : Cut p i :=
    finish_cut (by simp [AccountBinding.decide, observesOwner, i, noInput])
      (restart_decision_good hp initialIncarnation)
  exact cut w applied

theorem externalStep_ok : Pres Running externalStep := by
  intro p w hp _ hw
  unfold externalStep at hw
  rcases holds_any hw with subject | rest
  · obtain ⟨field, _subjectInDomain, edge⟩ := holds_choose subject
    let i : Input := { noInput with op := "subjectChanged", rawClass := field }
    let q : State := { p with subject := changedSubjectFrom p.stored field }
    have cut : Cut p i := by
      apply finish_cut (c := unchanged q "store_changed")
      · simp [AccountBinding.decide, observesOwner, i, noInput, q]
      · exact quiet_unchanged (show I q from hp) rfl (by simp [setOfList])
          (by simp [reviveLogoutSafe, post, unchanged])
          (Or.inl (by simp [i, noInput]))
    exact cut w edge
  · rcases holds_any rest with revoke | rest
    · unfold revokeEnrolled at revoke
      obtain ⟨_registered, edge⟩ := holds_tested revoke
      let i : Input := { noInput with op := "revokeEnrolled", rawClass := "L" }
      let q : State := { p with registered := False, stored := subjectU, subject := subjectU }
      have cut : Cut p i := by
        apply finish_cut (c := emit q "enrolled_key_revoked" "external_revocation" noEvidence)
        · simp [AccountBinding.decide, observesOwner, i, noInput, q]
        · exact quiet_same_stop (show I q from hp) rfl (by simp [setOfList])
            (by simp [setOfList]) (by simp [reviveLogoutSafe, post, emit])
            (Or.inl (by simp [i, noInput]))
      exact cut w edge
    · rcases holds_any rest with invite | owner
      · obtain ⟨field, _inviteInDomain, edge⟩ := holds_choose invite
        let i : Input := { noInput with op := "inviteChanged", rawClass := field }
        let q : State := { p with invite := field }
        have cut : Cut p i := by
          apply finish_cut (c := unchanged q "invite_observed")
          · simp [AccountBinding.decide, observesOwner, i, noInput, q]
          · exact quiet_unchanged (show I q from hp) rfl (by simp [setOfList])
              (by simp [reviveLogoutSafe, post, unchanged])
              (Or.inl (by simp [i, noInput]))
        exact cut w edge
      · exact ownerStep_ok p w hp trivial owner

private theorem observe_existing_row_ok {row : String} (nonowned : row ≠ "owned") :
    Pres Running (fun p => observeExistingRow p row) := by
  intro p w hp _ hw
  change Holds w (observeExistingRow p row) at hw
  unfold observeExistingRow at hw
  obtain ⟨started, guarded⟩ := holds_tested hw
  obtain ⟨_absent, edge⟩ := holds_tested guarded
  have empty : p.slot.phase = "empty" := by
    by_cases phase : p.slot.phase = "empty"
    · exact phase
    · obtain ⟨_, _, _, _, _, _, _, _, _, _, _, ⟨_, _, slot⟩, _⟩ := hp
      simp only [phase, ite_false] at slot
      obtain ⟨_, _, _, _, _, id, began⟩ := slot
      rw [started] at began
      simp [setOfList] at began
  have hh : hashes "hashB" := by simp [hashes, setOfList]
  have old : rowAt p "hashB" ≠ "owned" := fun h =>
    (Iff.mp (owned_at hp hh) h).2 empty
  let i : Input :=
    { noInput with
      op := "priorRow"
      hash := "hashB"
      rawClass := row
      population := "room" }
  have cut : Cut p i := by
    apply finish_cut (c := emit (putRow p "hashB" row) "prior_row" "external_row" noEvidence)
    · simp [AccountBinding.decide, observesOwner, i, noInput]
    · exact quiet_same_stop (put_nonowned_I hp hh old nonowned) (by simp [putRow])
        (by simp [setOfList]) (by simp [setOfList]) (by simp [reviveLogoutSafe, post, emit])
        (Or.inl (by simp [i, noInput]))
  exact cut w edge

theorem loadPriorRow_ok : Pres Running loadPriorRow :=
  observe_existing_row_ok (show "prior" ≠ "owned" by simp)

theorem observeDeviceRow_ok : Pres Running (fun p => observeExistingRow p "device") :=
  observe_existing_row_ok (show "device" ≠ "owned" by simp)

#print axioms deletionStep_ok
#print axioms ownerStep_ok
#print axioms crashRestart_ok
#print axioms idleCut_ok
#print axioms externalStep_ok
#print axioms loadPriorRow_ok
#print axioms observeDeviceRow_ok

end
end AccountBinding.Preservation
