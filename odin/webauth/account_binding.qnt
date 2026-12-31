// Slice B durable binding projection. Each commit needs a unique take and
// fresh locked authority, deadline and subject facts. An inserted row has
// one owner until deletion or stranding. Only complete released delivery
// creates a mapped session, and only verified login makes a successor eligible.
module account_binding {
  type Lease = { incarnation: int, generation: int, ticket: str, slotId: int }
  type Subject = {
    uuid: str, credential: str, algorithm: str, keyBytes: str,
    keyLength: str, backup: str, enabled: bool, counter: int,
  }
  type Ceremony = { kind: str, challenge: str, lease: Lease }
  type Work = {
    phase: str, ceremonyId: str, ceremony: Ceremony, snapshot: Subject,
    asserted: int, hash: str,
  }
  type Slot = { phase: str, hash: str, kind: str, lease: Lease, subject: Subject }
  type State = {
    incarnation: int, owner: str, stopped: bool,
    ceremonyA: Ceremony, ceremonyB: Ceremony,
    started: Set[str], consumed: Set[str], committed: Set[str],
    redemptions: int, invite: str, inviteAge: str, registered: bool, stored: Subject, subject: Subject, work: Work,
    highWater: int, slot: Slot, rowA: str, rowB: str,
  }
  type Input = {
    op: str, ceremonyId: str, challenge: str, kind: str, route: str,
    rawClass: str, lease: Lease, hash: str, counter: int,
    ceremonyTime: str, inviteTime: str, sessionTime: str,
    storeLock: str, dbLock: str, hostLock: str, fault: str, population: str,
  }
  // Evidence contains observations at the effect cut, never a guard verdict.
  type Evidence = {
    incarnation: int, owner: str, stopped: bool, took: bool,
    priorCommits: int, priorRedemptions: int, invite: str,
    verified: Subject, liveSubject: Subject, asserted: int,
    slot: Slot, highWater: int, row: str,
  }
  type Change = { after: State, result: str, effect: str, observed: Evidence }

  pure val noLease: Lease = { incarnation: 0, generation: 0, ticket: "none", slotId: 0 }
  pure val request: Lease = { incarnation: 1, generation: 1, ticket: "current", slotId: 0 }
  pure val secondRequest: Lease = { incarnation: 1, generation: 2, ticket: "current", slotId: 0 }
  pure val noSubject: Subject = {
    uuid: "none", credential: "none", algorithm: "none", keyBytes: "none",
    keyLength: "none", backup: "none", enabled: false, counter: 0,
  }
  pure val subjectU: Subject = {
    uuid: "U", credential: "K", algorithm: "ES256", keyBytes: "K",
    keyLength: "expected", backup: "eligible", enabled: true, counter: 0,
  }
  pure val noCeremony: Ceremony = { kind: "none", challenge: "none", lease: noLease }
  pure val noWork: Work = {
    phase: "idle", ceremonyId: "none", ceremony: noCeremony,
    snapshot: noSubject, asserted: 0, hash: "none",
  }
  pure val noSlot: Slot = {
    phase: "empty", hash: "none", kind: "none", lease: noLease, subject: noSubject,
  }
  pure val cold: State = {
    incarnation: 1, owner: "exact", stopped: false,
    ceremonyA: noCeremony, ceremonyB: noCeremony,
    started: Set(), consumed: Set(), committed: Set(),
    redemptions: 0, invite: "exact", inviteAge: "before", registered: false, stored: subjectU, subject: subjectU, work: noWork,
    highWater: 0, slot: noSlot, rowA: "absent", rowB: "absent",
  }
  pure val noInput: Input = {
    op: "init", ceremonyId: "none", challenge: "none", kind: "none", route: "none",
    rawClass: "none", lease: noLease, hash: "none", counter: -1,
    ceremonyTime: "none", inviteTime: "none", sessionTime: "none",
    storeLock: "none", dbLock: "none", hostLock: "none", fault: "none", population: "none",
  }
  pure val noEvidence: Evidence = {
    incarnation: 0, owner: "none", stopped: false, took: false,
    priorCommits: 0, priorRedemptions: 0, invite: "none", verified: noSubject,
    liveSubject: noSubject, asserted: -1, slot: noSlot, highWater: 0, row: "none",
  }

  var s: State
  var inp: Input
  var result: str
  var effect: str
  var observed: Evidence

  action init = all {
    s' = cold,
    inp' = noInput,
    result' = "initialized",
    effect' = "none",
    observed' = noEvidence,
  }

  pure val ids = Set("A", "B")
  pure val kinds = Set("register", "login")
  pure val hashes = Set("hashA", "hashB")
  pure val times = Set("before", "equal", "after", "clock_failure")
  pure val locks = Set("acquired", "busy", "uncertain")
  pure val populations = Set("empty", "room", "last", "full")
  pure val counters = Set(0, 1, 2)
  pure val subjectChanges = Set(
    "exact", "uuid", "credential", "algorithm", "key_bytes", "key_length",
    "backup", "disabled", "missing", "counter_zero", "counter_one", "counter_two",
  )
  pure val commitCuts = Set(
    { ceremonyTime: "before", inviteTime: "before", storeLock: "acquired", hostLock: "acquired" },
    { ceremonyTime: "equal", inviteTime: "before", storeLock: "acquired", hostLock: "acquired" },
    { ceremonyTime: "after", inviteTime: "before", storeLock: "acquired", hostLock: "acquired" },
    { ceremonyTime: "clock_failure", inviteTime: "before", storeLock: "acquired", hostLock: "acquired" },
    { ceremonyTime: "before", inviteTime: "equal", storeLock: "acquired", hostLock: "acquired" },
    { ceremonyTime: "before", inviteTime: "after", storeLock: "acquired", hostLock: "acquired" },
    { ceremonyTime: "before", inviteTime: "clock_failure", storeLock: "acquired", hostLock: "acquired" },
    { ceremonyTime: "equal", inviteTime: "equal", storeLock: "acquired", hostLock: "acquired" },
    { ceremonyTime: "before", inviteTime: "before", storeLock: "busy", hostLock: "acquired" },
    { ceremonyTime: "before", inviteTime: "before", storeLock: "uncertain", hostLock: "acquired" },
    { ceremonyTime: "before", inviteTime: "before", storeLock: "acquired", hostLock: "busy" },
    { ceremonyTime: "before", inviteTime: "before", storeLock: "acquired", hostLock: "uncertain" },
    { ceremonyTime: "equal", inviteTime: "equal", storeLock: "busy", hostLock: "uncertain" },
  )
  pure val pinClasses = Set("exact", "replaced", "missing", "uncertain")
  pure val inviteChanges = Set("exact", "wrong_digest", "wrong_uuid", "missing")
  pure val deliveries = Set("pending", "complete", "release_failed", "abort_clean", "abort_busy")
  pure val deletions = Set("confirmed", "absent", "busy", "failed", "substituted")
  pure val rawFinish = Set("verified", "invalid", "uncertain")
  pure val leaseChanges = Set("exact", "slot", "generation", "ticket", "incarnation", "missing")

  pure def pending(p: State, id: str): Ceremony =
    if (id == "A") p.ceremonyA else p.ceremonyB

  pure def putPending(p: State, id: str, c: Ceremony): State =
    if (id == "A") p.with("ceremonyA", c) else p.with("ceremonyB", c)

  pure def identityOf(p: State, id: str): str =
    if (p.incarnation == 1 and id == "A") "A1"
    else if (p.incarnation == 1) "B1"
    else if (id == "A") "A2"
    else "B2"

  pure def rowAt(p: State, hash: str): str =
    if (hash == "hashA") p.rowA else if (hash == "hashB") p.rowB else "absent"

  pure def putRow(p: State, hash: str, row: str): State =
    if (hash == "hashA") p.with("rowA", row) else p.with("rowB", row)

  pure def challengeFor(id: str): str = if (id == "A") "challengeA" else "challengeB"
  pure def finishRoute(kind: str): str = if (kind == "register") "register/finish" else "login/finish"
  pure def optionsRoute(kind: str): str = if (kind == "register") "register/options" else "login/options"
  pure def ownerCurrent(p: State): bool = p.owner == "exact" and not(p.stopped)

  pure def requestCurrent(p: State, carried: Lease): bool =
    carried.incarnation == p.incarnation and
    Set(1, 2).contains(carried.generation) and carried.ticket == "current" and carried.slotId == 0

  pure def countAllowed(prior: int, asserted: int): bool =
    (prior == 0 and asserted == 0) or asserted > prior

  pure def sameKey(verified: Subject, liveSubject: Subject): bool = and {
    verified.uuid == liveSubject.uuid,
    verified.credential == liveSubject.credential,
    verified.algorithm == liveSubject.algorithm,
    verified.keyBytes == liveSubject.keyBytes,
    verified.keyLength == liveSubject.keyLength,
    verified.backup == liveSubject.backup,
    liveSubject.enabled,
  }

  pure def changedSubjectFrom(baseline: Subject, affectedField: str): Subject =
    if (affectedField == "uuid") baseline.with("uuid", "V")
    else if (affectedField == "credential") baseline.with("credential", "L")
    else if (affectedField == "algorithm") baseline.with("algorithm", "Ed25519")
    // The sampled key differs from the durable key even after a commit stores L.
    else if (affectedField == "key_bytes") baseline.with("keyBytes", if (baseline.keyBytes == "L") "K" else "L")
    else if (affectedField == "key_length") baseline.with("keyLength", "different")
    else if (affectedField == "backup") baseline.with("backup", "ineligible")
    else if (affectedField == "disabled") baseline.with("enabled", false)
    else if (affectedField == "missing") noSubject
    else if (affectedField == "counter_zero") baseline.with("counter", 0)
    else if (affectedField == "counter_one") baseline.with("counter", 1)
    else if (affectedField == "counter_two") baseline.with("counter", 2)
    else baseline

  pure def unchanged(p: State, outcome: str): Change =
    { after: p, result: outcome, effect: "none", observed: noEvidence }

  pure def emit(p: State, outcome: str, emitted: str, facts: Evidence): Change =
    { after: p, result: outcome, effect: emitted, observed: facts }

  pure def ownerFacts(p: State): Evidence =
    noEvidence.with("incarnation", p.incarnation).with("owner", p.owner).with("stopped", p.stopped)

  pure def slotFacts(p: State, hash: str): Evidence =
    ownerFacts(p).with("slot", p.slot).with("highWater", p.highWater).with("row", rowAt(p, hash))
      .with("liveSubject", p.subject)

  pure def refuseWork(p: State, outcome: str): Change = unchanged(p.with("work", noWork), outcome)

  pure def optionsInput(id: str, kind: str, carried: Lease, deadline: str, locked: str): Input =
    noInput.with("op", "options").with("ceremonyId", id).with("kind", kind)
      .with("challenge", challengeFor(id)).with("route", optionsRoute(kind)).with("lease", carried)
      .with("inviteTime", if (kind == "register") deadline else "none")
      .with("storeLock", if (kind == "register") locked else "none").with("hostLock", "acquired")

  pure def optionsDecision(p: State, i: Input): Change =
    if (p.stopped or not(requestCurrent(p, i.lease))) unchanged(p, "authority_lost")
    else if (p.started.contains(identityOf(p, i.ceremonyId))) unchanged(p, "identity_used")
    else if (i.kind == "register" and i.storeLock != "acquired") unchanged(p, "store_unavailable")
    else if (i.kind == "register" and i.inviteTime == "clock_failure") unchanged(p, "clock_failure")
    else if (i.kind == "register" and (i.inviteTime != "before" or p.invite != "exact" or
        p.redemptions != 0 or p.subject.uuid != "U" or not(p.subject.enabled))) unchanged(p, "invite_refused")
    else {
      val c = { kind: i.kind, challenge: i.challenge, lease: i.lease }
      val afterState = putPending(p, i.ceremonyId, c).with("started", p.started.union(Set(identityOf(p, i.ceremonyId))))
      emit(afterState, "pending", "options_created", ownerFacts(p))
    }

  pure def takeInput(id: str, kind: str, carried: Lease, deadline: str): Input =
    noInput.with("op", "take").with("ceremonyId", id).with("kind", kind)
      .with("route", finishRoute(kind)).with("lease", carried).with("ceremonyTime", deadline)
      .with("hostLock", "acquired")

  pure def takeDecision(p: State, i: Input): Change =
    val c = pending(p, i.ceremonyId)
    if (not(ownerCurrent(p) and requestCurrent(p, i.lease))) unchanged(p, "authority_lost")
    else if (c.kind == "none") unchanged(p, "missing_ceremony")
    else {
      val removed = putPending(p, i.ceremonyId, noCeremony).with("consumed", p.consumed.union(Set(identityOf(p, i.ceremonyId))))
      val outcome =
        if (i.ceremonyTime == "clock_failure") "clock_failure"
        else if (i.ceremonyTime != "before") "expired_ceremony"
        else if (c.kind != i.kind) "wrong_kind"
        else "taken"
      val work = noWork.with("phase", "taken").with("ceremonyId", i.ceremonyId)
        .with("ceremony", c.with("lease", i.lease))
      emit(if (outcome == "taken") removed.with("work", work) else removed,
        outcome, "ceremony_consumed", ownerFacts(p))
    }

  pure def verifyInput(work: Work, challengeArg: str, raw: str, assertedArg: int): Input =
    noInput.with("op", "verify").with("ceremonyId", work.ceremonyId).with("kind", work.ceremony.kind)
      .with("route", finishRoute(work.ceremony.kind)).with("lease", work.ceremony.lease)
      .with("challenge", challengeArg).with("rawClass", raw)
      .with("counter", if (work.ceremony.kind == "login") assertedArg else -1).with("hostLock", "acquired")

  pure def verificationDecision(p: State, i: Input): Change =
    if (not(ownerCurrent(p))) refuseWork(p, "authority_lost")
    else if (i.rawClass != "verified" or i.challenge != p.work.ceremony.challenge)
      refuseWork(p, "verification_failed")
    else if (i.kind == "login" and (not(p.subject.enabled) or not(countAllowed(p.subject.counter, i.counter))))
      refuseWork(p, "subject_refused")
    else {
      val work = p.work.with("phase", "checked").with("snapshot", p.subject).with("asserted", i.counter)
      unchanged(p.with("work", work), "verified")
    }

  pure def commitInput(work: Work, deadline: str, invitationTime: str, locked: str, fence: str): Input =
    noInput.with("op", "commit").with("ceremonyId", work.ceremonyId).with("kind", work.ceremony.kind)
      .with("route", finishRoute(work.ceremony.kind)).with("lease", work.ceremony.lease)
      .with("ceremonyTime", deadline).with("inviteTime", if (work.ceremony.kind == "register") invitationTime else "none")
      .with("storeLock", locked).with("hostLock", fence)
      .with("population", if (work.ceremony.kind == "register") "room" else "none")

  pure def commitDecision(p: State, i: Input, mutation: str): Change =
    val work = p.work
    val reg = i.kind == "register"
    val identity = identityOf(p, i.ceremonyId)
    val already = if (p.committed.contains(identity)) 1 else 0
    if (already != 0 and mutation != "repeatCeremony") unchanged(p, "already_committed")
    else if (not(Set("checked", "committed").contains(work.phase))) unchanged(p, "unverified")
    else if (i.storeLock != "acquired") refuseWork(p, "store_unavailable")
    else if (i.hostLock != "acquired") refuseWork(p, "host_unavailable")
    else if (not(ownerCurrent(p) and requestCurrent(p, i.lease))) refuseWork(p, "authority_lost")
    else if (i.ceremonyTime == "clock_failure" or i.inviteTime == "clock_failure") refuseWork(p, "clock_failure")
    else if (i.ceremonyTime != "before" and not(i.ceremonyTime == "equal" and mutation == "equalDeadline"))
      refuseWork(p, "expired_ceremony")
    else if (reg and i.inviteTime != "before" and not(i.inviteTime == "equal" and mutation == "equalInvitation"))
      refuseWork(p, "expired_invitation")
    else if (reg and (p.invite != "exact" or p.subject.uuid != "U" or not(p.subject.enabled) or
        (p.redemptions != 0 and mutation != "doubleRedeem"))) refuseWork(p, "invite_refused")
    else if (reg and p.registered) refuseWork(p, "credential_exists")
    else if (reg and i.population == "full") refuseWork(p, "key_capacity")
    else if (not(reg) and not(sameKey(work.snapshot, p.subject)) and mutation != "changedSubject")
      refuseWork(p, "subject_changed")
    else if (not(reg) and (p.subject.counter != work.snapshot.counter or not(countAllowed(p.subject.counter, work.asserted)))
        and mutation != "staleCount") refuseWork(p, "counter_changed")
    else {
      val committedSubject =
        if (reg) p.subject.with("credential", "L").with("keyBytes", "L").with("counter", 0)
        else p.subject.with("counter", work.asserted)
      val facts = ownerFacts(p).with("took", p.consumed.contains(identityOf(p, i.ceremonyId)))
        .with("priorCommits", already).with("priorRedemptions", p.redemptions).with("invite", p.invite)
        .with("verified", work.snapshot).with("liveSubject", p.subject).with("asserted", work.asserted)
      val afterState = p.with("committed", p.committed.union(Set(identity)))
        .with("redemptions", if (reg) p.redemptions + 1 else p.redemptions)
        .with("registered", p.registered or reg)
        .with("stored", committedSubject).with("subject", committedSubject)
        .with("work", work.with("phase", "committed").with("snapshot", committedSubject))
      emit(afterState, "committed", if (reg) "enrolled" else "counter_committed", facts)
    }

  pure def reserveInput(work: Work, hash: str): Input =
    noInput.with("op", "reserve").with("ceremonyId", work.ceremonyId).with("kind", work.ceremony.kind)
      .with("route", finishRoute(work.ceremony.kind)).with("lease", work.ceremony.lease).with("hash", hash)
      .with("hostLock", "acquired")

  pure def reserveDecision(p: State, i: Input, mutation: str): Change =
    if (not(ownerCurrent(p))) refuseWork(p, "authority_lost")
    else if (p.slot.phase == "retired") refuseWork(p, "cleanup_debt")
    else if (p.slot.phase != "empty" and not(p.slot.phase == "live" and mutation == "evictLive"))
      refuseWork(p, "slot_full")
    else if (p.highWater == 2 and mutation != "wrapSlot") refuseWork(p, "slot_exhausted")
    else {
      val identity = if (p.highWater == 2) 0 else p.highWater + 1
      val carried = i.lease.with("slotId", identity)
      val work = p.work.with("phase", "reserved").with("hash", i.hash)
        .with("ceremony", p.work.ceremony.with("lease", carried))
      val cleared = if (p.slot.phase == "live")
        putRow(p, p.slot.hash, "stranded").with("slot", noSlot)
        else p
      emit(cleared.with("highWater", identity).with("work", work), "reserved", "slot_reserved", slotFacts(p, i.hash))
    }

  pure def insertInput(work: Work, population: str, clock: str, store: str, database: str, fence: str, fault: str): Input =
    noInput.with("op", "insert").with("ceremonyId", work.ceremonyId).with("kind", work.ceremony.kind)
      .with("route", finishRoute(work.ceremony.kind)).with("lease", work.ceremony.lease)
      .with("hash", work.hash).with("population", population).with("sessionTime", clock)
      .with("storeLock", store).with("dbLock", database).with("hostLock", fence).with("fault", fault)

  pure def insertDecision(p: State, i: Input): Change =
    if (i.sessionTime != "before") refuseWork(p, i.sessionTime)
    else if (i.storeLock != "acquired") refuseWork(p, "store_unavailable")
    else if (i.dbLock != "acquired") refuseWork(p, "database_unavailable")
    else if (i.hostLock != "acquired") refuseWork(p, "host_unavailable")
    else if (not(ownerCurrent(p))) refuseWork(p, "authority_lost")
    else if (not(sameKey(p.work.snapshot, p.subject))) refuseWork(p, "subject_changed")
    else if (i.population == "full") refuseWork(p, "database_full")
    else if (rowAt(p, i.hash) != "absent") refuseWork(p, "hash_conflict")
    else if (i.fault == "failed") refuseWork(p, "insert_failed")
    else {
      val uncertain = i.fault == "uncertain"
      val binding = { phase: if (uncertain) "retired" else "provisional",
        hash: i.hash, kind: i.kind, lease: i.lease, subject: p.work.snapshot }
      val afterState = putRow(p, i.hash, "owned").with("slot", binding).with("work", noWork)
      val facts = slotFacts(p, i.hash).with("verified", p.work.snapshot)
      emit(afterState, if (uncertain) "insert_uncertain" else "inserted",
        if (uncertain) "insertion_debt" else "row_inserted", facts)
    }

  pure def leaseVariant(carried: Lease, observedDifference: str): Lease =
    if (observedDifference == "slot") carried.with("slotId", if (carried.slotId == 2) 1 else 2)
    else if (observedDifference == "generation") carried.with("generation", if (carried.generation == 2) 1 else 2)
    else if (observedDifference == "ticket") carried.with("ticket", "retired")
    else if (observedDifference == "incarnation") carried.with("incarnation", if (carried.incarnation == 2) 1 else 2)
    else if (observedDifference == "missing") noLease
    else carried

  pure def deliveryInput(binding: Slot, carried: Lease, delivery: str, clock: str, fence: str): Input =
    noInput.with("op", "deliver").with("route", finishRoute(binding.kind))
      .with("lease", carried).with("kind", binding.kind).with("hash", binding.hash)
      .with("fault", delivery).with("sessionTime", clock).with("hostLock", fence)
      .with("dbLock", if (delivery == "abort_clean") "acquired" else if (delivery == "abort_busy") "busy" else "none")

  pure def retire(p: State): State = p.with("slot", p.slot.with("phase", "retired"))

  pure def eraseOwned(p: State): State = putRow(p, p.slot.hash, "absent").with("slot", noSlot)

  pure def deliverDecision(p: State, i: Input): Change =
    val facts = slotFacts(p, i.hash)
    if (p.slot.phase != "provisional" or p.slot.lease != i.lease) unchanged(p, "stale_delivery")
    else if (i.fault == "abort_clean") emit(eraseOwned(p), "aborted_clean", "row_deleted", facts)
    else if (i.hostLock != "acquired") unchanged(p, "host_unavailable")
    else if (i.fault == "abort_busy" or i.fault == "release_failed" or i.sessionTime != "before" or
        not(ownerCurrent(p)) or not(sameKey(p.slot.subject, p.subject)))
      emit(retire(p), "cleanup_pending", "retired", facts)
    else if (i.fault == "pending") unchanged(p, "delivery_pending")
    else {
      val afterState = p.with("slot", p.slot.with("phase", "live"))
      emit(afterState, "delivered", "activated", facts)
    }

  pure def cookieInput(hash: str, clock: str, locked: str, fence: str): Input =
    noInput.with("op", "status").with("route", "status").with("hash", hash).with("sessionTime", clock)
      .with("storeLock", locked).with("hostLock", fence)
      .with("rawClass", if (hash == "none") "absent" else "canonical")

  pure def statusDecision(p: State, i: Input, mutation: str): Change =
    val facts = slotFacts(p, i.hash)
    if (not(ownerCurrent(p)) or i.hostLock != "acquired" or i.storeLock != "acquired" or
        i.sessionTime == "clock_failure") unchanged(p, "unavailable")
    else if (p.slot.phase == "live" and p.slot.hash == i.hash and
        (i.sessionTime != "before" or not(sameKey(p.slot.subject, p.subject))))
      emit(retire(p), "signed_out", "retired", facts)
    else if (p.slot.phase == "live" and p.slot.hash == i.hash) emit(p, "mapped", "advisory_name", facts)
    else if (mutation == "cookieReentry" and p.slot.phase == "empty" and i.sessionTime == "before" and
        Set("prior", "stranded").contains(rowAt(p, i.hash))) {
      val adopted = { phase: "live", hash: i.hash, kind: "login",
        lease: request.with("incarnation", p.incarnation).with("slotId", 1), subject: p.subject }
      val afterState = putRow(p, i.hash, "owned").with("slot", adopted).with("highWater", 1)
      emit(afterState, "mapped", "cookie_adopted", facts)
    } else unchanged(p, "signed_out")

  pure def accessInput(binding: Slot, carried: Lease, clock: str, locked: str, fence: str): Input =
    noInput.with("op", "eligibility").with("route", "reader_probe").with("lease", carried)
      .with("hash", binding.hash).with("sessionTime", clock).with("storeLock", locked).with("hostLock", fence)

  pure def accessDecision(p: State, i: Input, mutation: str): Change =
    val facts = slotFacts(p, i.hash)
    val actual = p.slot.lease
    val sameConnection = actual.incarnation == i.lease.incarnation and actual.generation == i.lease.generation
      and actual.ticket == i.lease.ticket
    if (p.slot.phase != "live" or p.slot.hash != i.hash or not(sameConnection) or
        (actual.slotId != i.lease.slotId and mutation != "reuseSlot"))
      unchanged(p, "stale_binding")
    else if (not(ownerCurrent(p)) or i.hostLock != "acquired" or i.storeLock != "acquired" or
        i.sessionTime == "clock_failure") unchanged(p, "binding_refused")
    else if (i.sessionTime != "before" or not(sameKey(p.slot.subject, p.subject)))
      emit(retire(p), "binding_refused", "retired", facts)
    else if (p.slot.kind != "login" and mutation != "registerLogin")
      emit(p, "lifecycle_only", "lease_matched", facts)
    // This reports eligibility. Slice B still denies the reader operation.
    else emit(p, "successor_eligible", "lease_matched", facts)

  pure def logoutInput(hash: str, fence: str): Input =
    noInput.with("op", "logout").with("route", "logout").with("hash", hash)
      .with("rawClass", if (hash == "none") "absent" else "canonical").with("hostLock", fence)

  pure def logoutDecision(p: State, i: Input): Change =
    if (not(ownerCurrent(p)) or i.hostLock != "acquired") unchanged(p, "unavailable")
    else if (p.slot.hash == i.hash and Set("live", "provisional").contains(p.slot.phase))
      emit(retire(p), "cleanup_pending", "retired", slotFacts(p, i.hash))
    else if (rowAt(p, i.hash) == "absent") emit(p, "signed_out", "cookie_cleared", slotFacts(p, i.hash))
    else unchanged(p, "cleanup_pending")

  pure def deleteInput(hash: str, deletion: str): Input =
    noInput.with("op", "deleteRow").with("route", "logout").with("hash", hash).with("fault", deletion)
      .with("dbLock", if (deletion == "busy") "busy" else if (deletion == "substituted") "uncertain" else "acquired")

  pure def deleteDecision(p: State, i: Input, mutation: str): Change =
    val facts = slotFacts(p, i.hash)
    val held = p.slot.hash == i.hash and p.slot.phase == "retired"
    if (rowAt(p, i.hash) == "owned" and not(held)) unchanged(p, "retirement_required")
    else if (Set("confirmed", "absent").contains(i.fault)) {
      val afterState = if (held) eraseOwned(p) else putRow(p, i.hash, "absent")
      emit(afterState, "signed_out", "cookie_cleared", facts)
    } else if (held and p.slot.kind == "login" and mutation == "reviveLogout")
      emit(p.with("slot", p.slot.with("phase", "live")), "logout_unconfirmed", "reactivated", facts)
    else unchanged(p, "logout_unconfirmed")

  pure def cancelWork(p: State): State =
    p.with("ceremonyA", noCeremony).with("ceremonyB", noCeremony).with("work", noWork)

  pure def latchOwnerLoss(p: State): Change =
    val draining = cancelWork(p).with("stopped", true)
    val projected = Set("live", "provisional").contains(p.slot.phase)
    emit(if (projected) retire(draining) else draining, "authority_lost",
      if (projected) "retired" else "none", slotFacts(p, p.slot.hash))

  pure def pinDecision(p: State, i: Input): Change =
    val sampled = p.with("owner", i.rawClass)
    if (i.op == "observeOwner" and i.rawClass != "exact") latchOwnerLoss(sampled)
    else unchanged(sampled, "owner_observed")

  pure def restartDecision(p: State): Change =
    val unmapped = if (p.slot.phase == "empty") p else putRow(p, p.slot.hash, "stranded")
    val afterState = cancelWork(unmapped).with("slot", noSlot)
      .with("incarnation", 2).with("owner", "exact").with("stopped", false)
    emit(afterState, "restarted", if (p.slot.phase == "empty") "none" else "row_stranded", slotFacts(p, p.slot.hash))

  // Each ceremony keeps its original challenge/deadline identity. The fresh
  // clock is classified against that deadline at take and commit, and a
  // refused finish clears its work. The shared invitation can outlive a
  // finish, so its observed age is monotone across its independent cuts.
  pure def invitationTimeAtLeast(prior: str, sample: str): bool =
    sample == "clock_failure" or prior == "before" or prior == sample or sample == "after"

  pure def samplesInvitation(p: State, i: Input): bool = and {
    i.inviteTime != "none",
    i.storeLock == "acquired",
    i.op == "options" or i.hostLock == "acquired",
    ownerCurrent(p),
  }

  pure def sampleInvitationTime(p: State, i: Input): State =
    if (not(samplesInvitation(p, i)) or i.inviteTime == "clock_failure") p
    else p.with("inviteAge", i.inviteTime)

  // Options, take, verification and reservation include a checked authority
  // observation. At the other cuts, earlier lock failures can prevent it.
  pure def observesOwner(i: Input): bool =
    i.hostLock == "acquired" and (
      Set("take", "verify", "reserve", "deliver", "logout", "observeOwner").contains(i.op) or
      (i.op == "options" and i.kind == "login") or
      (i.storeLock == "acquired" and (
        Set("options", "commit", "status", "eligibility").contains(i.op) or
        (i.op == "insert" and i.dbLock == "acquired" and i.sessionTime == "before")
      ))
    )

  pure def decide(p: State, i: Input, mutation: str): Change =
    if (i.op == "replaceOwner" or i.op == "observeOwner") pinDecision(p, i)
    else if (observesOwner(i) and p.owner != "exact") latchOwnerLoss(p)
    else if (i.op == "options") optionsDecision(sampleInvitationTime(p, i), i)
    else if (i.op == "take") takeDecision(p, i)
    else if (i.op == "verify") verificationDecision(p, i)
    else if (i.op == "commit") commitDecision(sampleInvitationTime(p, i), i, mutation)
    else if (i.op == "reserve") reserveDecision(p, i, mutation)
    else if (i.op == "insert") insertDecision(p, i)
    else if (i.op == "deliver") deliverDecision(p, i)
    else if (i.op == "status") statusDecision(p, i, mutation)
    else if (i.op == "eligibility") accessDecision(p, i, mutation)
    else if (i.op == "logout") logoutDecision(p, i)
    else if (i.op == "deleteRow") deleteDecision(p, i, mutation)
    else if (i.op == "subjectChanged")
      unchanged(p.with("subject", changedSubjectFrom(p.stored, i.rawClass)), "store_changed")
    else if (i.op == "revokeEnrolled")
      emit(p.with("registered", false).with("stored", subjectU).with("subject", subjectU),
        "enrolled_key_revoked", "external_revocation", noEvidence)
    else if (i.op == "inviteChanged") unchanged(p.with("invite", i.rawClass), "invite_observed")
    else if (i.op == "priorRow") emit(putRow(p, i.hash, i.rawClass), "prior_row", "external_row", noEvidence)
    else if (i.op == "restart") restartDecision(p)
    else unchanged(p, "idle")

  // Every simultaneous update uses pre-bound values. In particular the
  // evidence is evaluated on p, before the effect overwrites the live tuple.
  action applyInput(i: Input, mutation: str): bool =
    val p = s
    val cut = i
    val change = decide(p, cut, mutation)
    val afterState = change.after
    val outcome = change.result
    val emitted = change.effect
    val facts = change.observed.with("stopped", p.stopped).with("owner",
      if (not(observesOwner(cut))) change.observed.owner
      else if (cut.op == "observeOwner") cut.rawClass
      else p.owner)
    all {
      not(samplesInvitation(p, cut)) or invitationTimeAtLeast(p.inviteAge, cut.inviteTime),
      s' = afterState,
      inp' = cut,
      result' = outcome,
      effect' = emitted,
      observed' = facts,
    }

  action startOptions(id: str, kind: str, carried: Lease, deadline: str, locked: str): bool =
    applyInput(optionsInput(id, kind, carried, deadline, locked), "none")

  action takeCeremony(id: str, kind: str, carried: Lease, deadline: str): bool = all {
    s.work.phase == "idle",
    applyInput(takeInput(id, kind, carried, deadline), "none"),
  }

  action verifyFinish(challengeArg: str, raw: str, assertedArg: int): bool = all {
    s.work.phase == "taken",
    applyInput(verifyInput(s.work, challengeArg, raw, assertedArg), "none"),
  }

  action commitFinish(deadline: str, invitationTime: str, locked: str, fence: str, mutation: str): bool =
    applyInput(commitInput(s.work, deadline, invitationTime, locked, fence), mutation)

  action reserveSlot(hash: str, mutation: str): bool = all {
    s.work.phase == "committed",
    applyInput(reserveInput(s.work, hash), mutation),
  }

  action insertRow(population: str, clock: str, store: str, database: str, fence: str, fault: str): bool = all {
    s.work.phase == "reserved",
    applyInput(insertInput(s.work, population, clock, store, database, fence, fault), "none"),
  }

  action deliver(carried: Lease, delivery: str, clock: str, fence: str): bool = all {
    s.slot.phase != "empty",
    applyInput(deliveryInput(s.slot, carried, delivery, clock, fence), "none"),
  }

  action checkCookie(hash: str, clock: str, locked: str, fence: str, mutation: str): bool =
    applyInput(cookieInput(hash, clock, locked, fence), mutation)

  action probeEligibility(carried: Lease, clock: str, locked: str, fence: str, mutation: str): bool =
    applyInput(accessInput(s.slot, carried, clock, locked, fence), mutation)

  action logout(hash: str, fence: str): bool = applyInput(logoutInput(hash, fence), "none")
  action deleteRow(hash: str, deletion: str, mutation: str): bool = all {
    hashes.contains(hash),
    applyInput(deleteInput(hash, deletion), mutation),
  }

  action sampleSubject(affectedField: str): bool =
    applyInput(noInput.with("op", "subjectChanged").with("rawClass", affectedField), "none")

  action revokeEnrolled: bool = all {
    s.registered,
    applyInput(noInput.with("op", "revokeEnrolled").with("rawClass", "L"), "none"),
  }

  action sampleInvite(affectedField: str): bool =
    applyInput(noInput.with("op", "inviteChanged").with("rawClass", affectedField), "none")

  action sampleOwner(op: str, pins: str): bool =
    applyInput(noInput.with("op", op).with("rawClass", pins)
      .with("hostLock", if (op == "observeOwner") "acquired" else "none"), "none")

  action observeExistingRow(rowKind: str): bool = all {
    s.started == Set(),
    s.rowB == "absent",
    applyInput(noInput.with("op", "priorRow").with("hash", "hashB").with("rawClass", rowKind)
      .with("population", "room"), "none"),
  }

  action loadPriorRow: bool = observeExistingRow("prior")

  action crashRestart: bool = all {
    s.incarnation == 1,
    applyInput(noInput.with("op", "restart").with("fault", "crash"), "none"),
  }

  action idleCut: bool = applyInput(noInput.with("op", "idle"), "none")

  pure def withIncarnation(carried: Lease, incarnation: int): Lease =
    carried.with("incarnation", incarnation)

  // Finite observations vary one field at a time, with paired failures where
  // precedence is observable. No input chooses a resulting verdict.
  action step: bool = any {
    all {
      s.stopped,
      any {
        idleCut,
        ownerStep,
        optionsStep,
        deletionStep,
        crashRestart,
      },
    },
    all {
      not(s.stopped),
      any {
        optionsStep,
        takeStep,
        verificationStep,
        commitStep,
        reservationStep,
        insertionStep,
        deliveryStep,
        cookieStep,
        eligibilityStep,
        deletionStep,
        logoutStep,
        externalStep,
        loadPriorRow,
        observeExistingRow("device"),
        crashRestart,
        idleCut,
      },
    },
  }

  action optionsStep: bool = {
    nondet id = ids.oneOf()
    nondet kind = kinds.oneOf()
    nondet clock = times.oneOf()
    nondet locked = locks.oneOf()
    startOptions(id, kind, withIncarnation(request, s.incarnation), clock, locked)
  }

  action takeStep: bool = {
    nondet id = ids.oneOf()
    nondet kind = kinds.oneOf()
    nondet clock = times.oneOf()
    nondet carried = Set(withIncarnation(request, s.incarnation), withIncarnation(secondRequest, s.incarnation),
      noLease, withIncarnation(request, if (s.incarnation == 1) 2 else 1),
      withIncarnation(request, s.incarnation).with("ticket", "retired")).oneOf()
    takeCeremony(id, kind, carried, clock)
  }

  action verificationStep: bool = {
    nondet challengeArg = Set("challengeA", "challengeB", "missing").oneOf()
    nondet raw = rawFinish.oneOf()
    nondet assertedArg = counters.oneOf()
    verifyFinish(challengeArg, raw, assertedArg)
  }

  action commitStep: bool = {
    nondet sample = commitCuts.oneOf()
    all {
      Set("checked", "committed").contains(s.work.phase),
      any {
        commitFinish(sample.ceremonyTime, sample.inviteTime, sample.storeLock, sample.hostLock, "none"),
        {
          nondet population = Set("empty", "last", "full").oneOf()
          val cut = commitInput(s.work, "before", "before", "acquired", "acquired")
          all {
            s.work.phase == "checked",
            s.work.ceremony.kind == "register",
            applyInput(cut.with("population", population), "none"),
          }
        },
      },
    }
  }

  action reservationStep: bool = {
    nondet hash = hashes.oneOf()
    reserveSlot(hash, "none")
  }

  action insertionStep: bool = any {
    {
      nondet population = populations.oneOf()
      insertRow(population, "before", "acquired", "acquired", "acquired", "confirmed")
    },
    {
      nondet clock = Set("clock_failure", "ttl_overflow").oneOf()
      insertRow("room", clock, "acquired", "acquired", "acquired", "confirmed")
    },
    {
      nondet store = Set("busy", "uncertain").oneOf()
      insertRow("room", "before", store, "acquired", "acquired", "confirmed")
    },
    {
      nondet database = Set("busy", "uncertain").oneOf()
      insertRow("room", "before", "acquired", database, "acquired", "confirmed")
    },
    {
      nondet fence = Set("busy", "uncertain").oneOf()
      insertRow("room", "before", "acquired", "acquired", fence, "confirmed")
    },
    {
      nondet fault = Set("failed", "uncertain").oneOf()
      insertRow("room", "before", "acquired", "acquired", "acquired", fault)
    },
    insertRow("full", "ttl_overflow", "acquired", "busy", "uncertain", "failed"),
  }

  action deliveryStep: bool = any {
    {
      nondet delivery = deliveries.oneOf()
      deliver(s.slot.lease, delivery, "before", "acquired")
    },
    {
      nondet observedDifference = leaseChanges.exclude(Set("exact")).oneOf()
      deliver(leaseVariant(s.slot.lease, observedDifference), "complete", "before", "acquired")
    },
    {
      nondet clock = times.exclude(Set("before")).oneOf()
      deliver(s.slot.lease, "complete", clock, "acquired")
    },
    {
      nondet fence = Set("busy", "uncertain").oneOf()
      deliver(s.slot.lease, "complete", "before", fence)
    },
  }

  action cookieStep: bool = any {
    {
      nondet hash = hashes.union(Set("none")).oneOf()
      checkCookie(hash, "before", "acquired", "acquired", "none")
    },
    all {
      s.slot.phase == "live",
      any {
        {
          nondet clock = times.exclude(Set("before")).oneOf()
          checkCookie(s.slot.hash, clock, "acquired", "acquired", "none")
        },
        {
          nondet locked = Set("busy", "uncertain").oneOf()
          checkCookie(s.slot.hash, "before", locked, "acquired", "none")
        },
        {
          nondet fence = Set("busy", "uncertain").oneOf()
          checkCookie(s.slot.hash, "before", "acquired", fence, "none")
        },
      },
    },
  }

  action eligibilityStep: bool = all {
    s.slot.phase != "empty",
    any {
      {
        nondet observedDifference = leaseChanges.oneOf()
        probeEligibility(leaseVariant(s.slot.lease, observedDifference), "before", "acquired", "acquired", "none")
      },
      {
        nondet clock = times.exclude(Set("before")).oneOf()
        probeEligibility(s.slot.lease, clock, "acquired", "acquired", "none")
      },
      {
        nondet locked = Set("busy", "uncertain").oneOf()
        probeEligibility(s.slot.lease, "before", locked, "acquired", "none")
      },
      {
        nondet fence = Set("busy", "uncertain").oneOf()
        probeEligibility(s.slot.lease, "before", "acquired", fence, "none")
      },
    },
  }

  action logoutStep: bool = {
    nondet hash = hashes.union(Set("none")).oneOf()
    nondet fence = locks.oneOf()
    logout(hash, fence)
  }

  action deletionStep: bool = {
    nondet hash = hashes.oneOf()
    nondet deletion = deletions.oneOf()
    deleteRow(hash, deletion, "none")
  }

  action ownerStep: bool = {
    nondet op = Set("replaceOwner", "observeOwner").oneOf()
    nondet pins = pinClasses.oneOf()
    sampleOwner(op, pins)
  }

  action externalStep: bool = any {
    {
      nondet affectedField = subjectChanges.oneOf()
      sampleSubject(affectedField)
    },
    revokeEnrolled,
    {
      nondet affectedField = inviteChanges.oneOf()
      sampleInvite(affectedField)
    },
    ownerStep,
  }

  val didCommit = Set("enrolled", "counter_committed").contains(effect)

  val repeatCeremonySafe = not(didCommit) or observed.priorCommits == 0

  val doubleRedeemSafe = s.redemptions <= 1 and (effect != "enrolled" or observed.priorRedemptions == 0)

  val equalDeadlineSafe = not(didCommit) or inp.ceremonyTime == "before"

  val equalInvitationSafe = effect != "enrolled" or inp.inviteTime == "before"

  val changedSubjectSafe = effect != "counter_committed" or and {
    observed.liveSubject.enabled,
    observed.verified.uuid == observed.liveSubject.uuid,
    observed.verified.credential == observed.liveSubject.credential,
    observed.verified.algorithm == observed.liveSubject.algorithm,
    observed.verified.keyBytes == observed.liveSubject.keyBytes,
    observed.verified.keyLength == observed.liveSubject.keyLength,
    observed.verified.backup == observed.liveSubject.backup,
  }

  val staleCountSafe = effect != "counter_committed" or and {
    observed.verified.counter == observed.liveSubject.counter,
    (observed.asserted == 0 and observed.liveSubject.counter == 0) or
      observed.asserted > observed.liveSubject.counter,
  }

  val cookieReentrySafe = inp.op != "status" or result != "mapped" or and {
    observed.slot.phase == "live",
    observed.slot.hash == inp.hash,
    observed.row == "owned",
    s.slot == observed.slot,
  }

  val registerLoginSafe = result != "successor_eligible" or observed.slot.kind == "login"

  val reuseSlotSafe = effect != "lease_matched" or inp.lease == observed.slot.lease

  val wrapSlotSafe = effect != "slot_reserved" or and {
    s.highWater > 0,
    s.highWater > observed.highWater,
    s.work.ceremony.lease.slotId == s.highWater,
  }

  val evictLiveSafe = effect != "slot_reserved" or observed.slot.phase == "empty"

  val reviveLogoutSafe = inp.op != "deleteRow" or
    result != "logout_unconfirmed" or s.slot.phase != "live" or s.slot.hash != inp.hash

  val committedAfterTake = and {
    s.committed.subseteq(s.consumed),
    s.consumed.subseteq(s.started),
    not(didCommit) or and {
      observed.took,
      observed.owner == "exact",
      not(observed.stopped),
      inp.lease.incarnation == observed.incarnation,
      inp.storeLock == "acquired",
      inp.hostLock == "acquired",
    },
    effect != "enrolled" or and {
      observed.invite == "exact",
      observed.liveSubject.uuid == "U",
      observed.liveSubject.enabled,
      inp.population != "full",
    },
  }

  val ownedRows = and {
    (s.rowA == "owned") == (s.slot.hash == "hashA" and s.slot.phase != "empty"),
    (s.rowB == "owned") == (s.slot.hash == "hashB" and s.slot.phase != "empty"),
    s.slot.phase == "empty" or and {
      s.slot.lease.slotId > 0,
      s.slot.lease.slotId <= s.highWater,
      s.slot.lease.incarnation == s.incarnation,
    },
    Set("row_inserted", "insertion_debt").contains(effect) implies and {
      observed.slot.phase == "empty",
      observed.row == "absent",
      observed.owner == "exact",
      not(observed.stopped),
      inp.sessionTime == "before",
      sameKey(observed.verified, observed.liveSubject),
      inp.lease.slotId > 0,
      s.committed.contains(identityOf(s, inp.ceremonyId)),
      inp.population != "full",
      inp.storeLock == "acquired",
      inp.dbLock == "acquired",
      inp.hostLock == "acquired",
    },
    result != "aborted_clean" or (rowAt(s, inp.hash) == "absent" and s.slot.phase == "empty"),
  }

  val deliveryBeforeActivation = effect != "activated" or and {
    inp.op == "deliver",
    inp.fault == "complete",
    inp.lease == observed.slot.lease,
    inp.sessionTime == "before",
    inp.hostLock == "acquired",
    observed.slot.phase == "provisional",
    observed.row == "owned",
    observed.owner == "exact",
    not(observed.stopped),
    s.slot.phase == "live",
  }

  val authorityLossSafe = and {
    (observed.stopped and inp.op != "restart") implies s.stopped,
    (not(observed.stopped) and s.stopped) implies inp.hostLock == "acquired",
    (inp.hostLock == "acquired" and Set("replaced", "missing", "uncertain").contains(observed.owner)) implies
      (s.stopped and result == "authority_lost"),
    s.stopped implies (s.ceremonyA == noCeremony and s.ceremonyB == noCeremony and s.work == noWork),
  }

  val safe = and {
    repeatCeremonySafe, doubleRedeemSafe, equalDeadlineSafe, equalInvitationSafe,
    changedSubjectSafe, staleCountSafe, cookieReentrySafe, registerLoginSafe,
    reuseSlotSafe, wrapSlotSafe, evictLiveSafe, reviveLogoutSafe,
    committedAfterTake, ownedRows, deliveryBeforeActivation, authorityLossSafe,
    s.highWater >= 0 and s.highWater <= 2,
    not(s.stopped) or not(Set("provisional", "live").contains(s.slot.phase)),
  }

  action optionsOK(id: str, kind: str): bool =
    startOptions(id, kind, withIncarnation(request, s.incarnation), "before", "acquired")

  action takeOK(id: str, kind: str): bool =
    takeCeremony(id, kind, withIncarnation(request, s.incarnation), "before")

  action verifyOK(id: str, count: int): bool = verifyFinish(challengeFor(id), "verified", count)

  action commitOK(mutation: str): bool = commitFinish("before", "before", "acquired", "acquired", mutation)

  action insertOK: bool = insertRow("room", "before", "acquired", "acquired", "acquired", "confirmed")
  action deliverOK: bool = deliver(s.slot.lease, "complete", "before", "acquired")
  action abortClean: bool = deliver(s.slot.lease, "abort_clean", "before", "acquired")
  action probeOK(carried: Lease, mutation: str): bool = probeEligibility(carried, "before", "acquired", "acquired", mutation)
  action statusOK(hash: str, mutation: str): bool = checkCookie(hash, "before", "acquired", "acquired", mutation)
  action logoutOK: bool = logout(s.slot.hash, "acquired")
  action deleteOK: bool = deleteRow(s.slot.hash, "confirmed", "none")

  action checkedFinish(id: str, kind: str, count: int): bool =
    optionsOK(id, kind).expect(result == "pending" and safe)
      .then(takeOK(id, kind)).expect(result == "taken" and safe)
      .then(verifyOK(id, count)).expect(result == "verified" and safe)

  action committedFinish(id: str, kind: str, count: int): bool =
    checkedFinish(id, kind, count).then(commitOK("none")).expect(result == "committed" and safe)

  action insertedFinish(hash: str): bool =
    reserveSlot(hash, "none").expect(result == "reserved" and safe)
      .then(insertOK).expect(result == "inserted" and s.slot.phase == "provisional" and safe)

  action liveFinish(id: str, kind: str, count: int, hash: str): bool =
    committedFinish(id, kind, count).then(insertedFinish(hash))
      .then(deliverOK).expect(result == "delivered" and s.slot.phase == "live" and safe)

  action retireAndDelete: bool =
    logoutOK.expect(result == "cleanup_pending" and s.slot.phase == "retired" and safe)
      .then(deleteOK).expect(result == "signed_out" and s.slot.phase == "empty" and safe)

  action checkedRegistration = init.then(checkedFinish("A", "register", 0))
  action checkedAssertion = init.then(checkedFinish("A", "login", 0))
  action loginA = init.then(liveFinish("A", "login", 0, "hashA"))
  action registeredA = init.then(liveFinish("A", "register", 0, "hashA"))
  action reused = loginA.then(retireAndDelete).then(liveFinish("B", "login", 0, "hashB"))

  action sharedInvitation = init.then(optionsOK("A", "register")).expect(result == "pending")
    .then(optionsOK("B", "register")).expect(result == "pending" and s.ceremonyA.kind == "register" and safe)

  action spentInvitation = sharedInvitation.then(takeOK("A", "register")).expect(result == "taken")
    .then(verifyOK("A", 0)).expect(result == "verified")
    .then(commitOK("none")).expect(effect == "enrolled" and s.redemptions == 1 and safe)
    .then(insertedFinish("hashA")).then(abortClean).expect(result == "aborted_clean" and safe)
    .then(revokeEnrolled).expect(result == "enrolled_key_revoked" and s.redemptions == 1 and safe)
    .then(takeOK("B", "register")).expect(result == "taken")
    .then(verifyOK("B", 0)).expect(result == "verified" and safe)

  action thirdCommit = reused.then(retireAndDelete).then(crashRestart)
    .expect(s.incarnation == 2 and s.highWater == 2 and safe)
    .then(committedFinish("A", "login", 0))

  run enrollOnce_run = registeredA
    .expect(s.redemptions == 1 and s.committed == Set("A1") and s.slot.kind == "register" and safe)

  run twoOptions_run = sharedInvitation
    .expect(s.ceremonyA.challenge == "challengeA" and s.ceremonyB.challenge == "challengeB" and safe)
    .then(takeOK("B", "register")).expect(result == "taken" and s.ceremonyA.kind == "register")
    .then(verifyOK("B", 0)).expect(result == "verified")
    .then(commitOK("none")).expect(effect == "enrolled" and s.committed == Set("B1") and safe)
    .then(insertedFinish("hashB")).then(abortClean).expect(result == "aborted_clean" and safe)
    .then(revokeEnrolled).expect(result == "enrolled_key_revoked" and safe)
    .then(takeOK("A", "register")).expect(result == "taken")
    .then(verifyOK("A", 0)).expect(result == "verified")
    .then(commitOK("none")).expect(result == "invite_refused" and s.redemptions == 1 and safe)

  run repeatedTake_run = init.then(optionsOK("A", "login")).expect(result == "pending")
    .then(takeCeremony("A", "login", request, "equal"))
    .expect(result == "expired_ceremony" and effect == "ceremony_consumed" and safe)
    .then(takeOK("A", "login"))
    .expect(result == "missing_ceremony" and effect == "none" and s.consumed == Set("A1") and safe)

  run wrongKind_run = init.then(optionsOK("A", "register")).expect(result == "pending")
    .then(takeOK("A", "login"))
    .expect(result == "wrong_kind" and s.ceremonyA == noCeremony and s.consumed == Set("A1") and safe)
    .then(takeOK("A", "register")).expect(result == "missing_ceremony" and safe)

  run expiredTake_run = init.then(optionsOK("A", "login")).expect(result == "pending")
    .then(takeCeremony("A", "login", request, "after"))
    .expect(result == "expired_ceremony" and s.consumed == Set("A1") and s.work == noWork and safe)

  run equalCommit_run = checkedAssertion
    .then(commitFinish("equal", "before", "acquired", "acquired", "none"))
    .expect(result == "expired_ceremony" and s.committed == Set() and safe)
    .then(committedFinish("B", "login", 0))
    .then(reserveSlot("hashA", "none")).expect(result == "reserved" and safe)
    .then(insertRow("room", "ttl_overflow", "acquired", "acquired", "acquired", "confirmed"))
    .expect(result == "ttl_overflow" and effect == "none" and s.rowA == "absent" and s.slot == noSlot and safe)
    .then(crashRestart).expect(s.incarnation == 2 and safe)
    .then(committedFinish("A", "login", 0))
    .then(reserveSlot("hashA", "none")).expect(result == "reserved" and safe)
    .then(sampleOwner("replaceOwner", "missing")).expect(not(s.stopped) and safe)
    .then(insertOK)
    .expect(result == "authority_lost" and observed.owner == "missing" and s.stopped and
      effect == "none" and s.work == noWork and s.rowA == "absent" and s.slot == noSlot and safe)

  run expiredInvite_run = checkedRegistration
    .then(commitFinish("before", "after", "acquired", "acquired", "none"))
    .expect(result == "expired_invitation" and s.redemptions == 0 and safe)

  run changedOwner_run = checkedAssertion
    .then(sampleOwner("replaceOwner", "replaced")).expect(s.owner == "replaced" and safe)
    .then(commitOK("none"))
    .expect(result == "authority_lost" and observed.owner == "replaced" and s.stopped and
      s.work == noWork and s.committed == Set() and safe)
    .then(sampleOwner("replaceOwner", "exact")).expect(s.owner == "exact" and s.stopped and safe)
    .then(optionsOK("B", "login")).expect(result == "authority_lost" and effect == "none" and safe)
    .then(sampleOwner("observeOwner", "missing"))
    .expect(s.stopped and s.ceremonyB == noCeremony and effect == "none" and safe)
    .then(idleCut).expect(s.stopped and effect == "none" and safe)
    .then(crashRestart).expect(s.incarnation == 2 and not(s.stopped) and safe)
    .then(checkedFinish("A", "login", 0)).then(optionsOK("B", "login")).expect(result == "pending" and safe)
    .then(sampleOwner("replaceOwner", "replaced")).expect(s.owner == "replaced" and safe)
    .then(commitFinish("before", "before", "acquired", "busy", "none"))
    .expect(result == "host_unavailable" and effect == "none" and observed.owner == "none" and
      not(s.stopped) and s.work == noWork and s.ceremonyB.kind == "login" and safe)
    .then(sampleOwner("replaceOwner", "exact"))
    .expect(not(s.stopped) and s.ceremonyB.kind == "login" and safe)
    .then(takeOK("B", "login")).expect(result == "taken" and safe)

  run changedKey_run = checkedAssertion.then(sampleSubject("key_bytes"))
    .expect(s.stored.keyBytes == "K" and s.work.snapshot == s.stored and
      s.subject == s.stored.with("keyBytes", "L") and safe)
    .then(commitOK("none"))
    .expect(result == "subject_changed" and effect == "none" and s.work == noWork and
      s.committed == Set() and s.rowA == "absent" and s.rowB == "absent" and s.slot == noSlot and safe)
    .then(committedFinish("B", "login", 0))
    .expect(effect == "counter_committed" and s.committed == Set("B1") and s.stored.keyBytes == "L" and
      s.work.snapshot == s.stored and s.subject == s.stored and safe)
    .then(reserveSlot("hashA", "none")).expect(result == "reserved" and safe)
    .then(sampleSubject("key_bytes"))
    .expect(inp.op == "subjectChanged" and inp.rawClass == "key_bytes" and
      s.stored.keyBytes == "L" and s.work.snapshot == s.stored and
      s.subject == s.stored.with("keyBytes", "K") and safe)
    .then(insertOK)
    .expect(result == "subject_changed" and effect == "none" and s.work == noWork and
      s.committed == Set("B1") and s.rowA == "absent" and s.rowB == "absent" and s.slot == noSlot and safe)

  run zeroCounter_run = checkedAssertion.then(commitOK("none"))
    .expect(effect == "counter_committed" and observed.liveSubject.counter == 0 and s.subject.counter == 0 and safe)

  run risingCounter_run = init.then(sampleSubject("counter_one")).expect(s.subject.counter == 1)
    .then(committedFinish("A", "login", 2))
    .expect(observed.liveSubject.counter == 1 and s.subject.counter == 2 and safe)

  run staleCounter_run = checkedAssertion.then(sampleSubject("counter_one"))
    .expect(s.work.snapshot.counter == 0 and s.subject.counter == 1 and safe)
    .then(commitOK("none")).expect(result == "counter_changed" and s.subject.counter == 1 and safe)

  run issueLogin_run = init.then(committedFinish("A", "login", 0)).then(insertedFinish("hashA"))
    .then(probeOK(s.slot.lease, "none")).expect(result == "stale_binding" and safe)
    .then(deliver(s.slot.lease, "pending", "before", "acquired"))
    .expect(result == "delivery_pending" and s.slot.phase == "provisional" and safe)
    .then(deliverOK).expect(effect == "activated" and safe)
    .then(probeOK(s.slot.lease, "none")).expect(result == "successor_eligible" and safe)
    .then(committedFinish("B", "login", 0)).expect(s.slot.hash == "hashA" and safe)
    .then(reserveSlot("hashB", "none")).expect(result == "slot_full" and safe)
    .then(sampleOwner("replaceOwner", "replaced")).expect(not(s.stopped) and s.slot.phase == "live" and safe)
    .then(logout("hashA", "busy"))
    .expect(result == "unavailable" and effect == "none" and not(s.stopped) and s.slot.phase == "live" and safe)
    .then(statusOK("hashA", "none"))
    .expect(result == "authority_lost" and effect == "retired" and observed.slot.phase == "live" and
      s.stopped and s.slot.phase == "retired" and s.rowA == "owned" and safe)

  run registerOnly_run = registeredA.then(statusOK("hashA", "none"))
    .expect(result == "mapped" and safe)
    .then(probeOK(s.slot.lease, "none")).expect(result == "lifecycle_only" and safe)

  run oldRow_run = init.then(loadPriorRow).expect(s.rowB == "prior" and safe)
    .then(statusOK("hashB", "none")).expect(result == "signed_out" and s.slot == noSlot and safe)
    .then(committedFinish("A", "login", 0))
    .then(reserveSlot("hashB", "none")).expect(result == "reserved" and safe)
    .then(insertOK).expect(result == "hash_conflict" and s.rowB == "prior" and safe)
    .then(committedFinish("B", "login", 0))
    .then(reserveSlot("hashA", "none")).expect(result == "reserved" and safe)
    .then(insertRow("room", "before", "uncertain", "acquired", "acquired", "confirmed"))
    .expect(result == "store_unavailable" and inp.storeLock == "uncertain" and observed.owner == "none" and
      effect == "none" and not(s.stopped) and s.rowA == "absent" and s.rowB == "prior" and s.slot == noSlot and safe)

  run fullDatabase_run = init.then(loadPriorRow).expect(s.rowB == "prior")
    .then(committedFinish("A", "login", 0))
    .then(reserveSlot("hashA", "none")).expect(result == "reserved" and safe)
    .then(insertRow("full", "before", "acquired", "acquired", "acquired", "confirmed"))
    .expect(result == "database_full" and s.rowA == "absent" and s.rowB == "prior" and safe)
    .then(committedFinish("B", "login", 0))
    .then(reserveSlot("hashA", "none")).expect(result == "reserved" and safe)
    .then(insertRow("room", "before", "busy", "acquired", "acquired", "confirmed"))
    .expect(result == "store_unavailable" and inp.storeLock == "busy" and observed.owner == "none" and
      effect == "none" and not(s.stopped) and s.rowA == "absent" and s.rowB == "prior" and s.slot == noSlot and safe)

  run exhaustedSlot_run = thirdCommit.then(reserveSlot("hashA", "none"))
    .expect(result == "slot_exhausted" and s.highWater == 2 and s.slot == noSlot and safe)

  run physicalReuse_run = reused
    .expect(s.slot.lease.slotId == 2 and s.rowA == "absent" and s.rowB == "owned" and safe)
    .then(probeOK(s.slot.lease.with("slotId", 1), "none")).expect(result == "stale_binding" and safe)
    .then(probeOK(s.slot.lease, "none")).expect(result == "successor_eligible" and safe)

  run deleteConfirmed_run = loginA.then(retireAndDelete)
    .expect(effect == "cookie_cleared" and s.rowA == "absent" and s.highWater == 1 and safe)
    .then(statusOK("hashA", "none")).expect(result == "signed_out" and safe)
    .then(committedFinish("B", "login", 0)).then(insertedFinish("hashB"))
    .then(deliver(s.slot.lease, "complete", "before", "busy"))
    .expect(result == "host_unavailable" and effect == "none" and not(s.stopped) and s.slot.phase == "provisional" and safe)
    .then(deliverOK).expect(effect == "activated" and safe)

  run deleteFailed_run = loginA.then(logoutOK).expect(s.slot.phase == "retired" and safe)
    .then(deleteRow("hashA", "failed", "none"))
    .expect(result == "logout_unconfirmed" and effect == "none" and s.rowA == "owned" and s.slot.phase == "retired" and safe)
    .then(deliverOK).expect(result == "stale_delivery" and s.slot.phase == "retired" and safe)
    .then(deleteOK).expect(result == "signed_out" and s.rowA == "absent" and safe)

  run crashRestart_run = init.then(loadPriorRow).expect(s.rowB == "prior" and safe)
    .then(committedFinish("A", "login", 0)).then(insertedFinish("hashA"))
    .then(deliver(s.slot.lease, "release_failed", "before", "acquired"))
    .expect(result == "cleanup_pending" and s.slot.phase == "retired" and safe)
    .then(deleteRow("hashA", "substituted", "none"))
    .expect(result == "logout_unconfirmed" and s.rowA == "owned" and s.rowB == "prior" and safe)
    .then(crashRestart)
    .expect(s.incarnation == 2 and s.rowA == "stranded" and s.slot == noSlot and s.highWater == 1 and safe)
    .then(statusOK("hashA", "none")).expect(result == "signed_out" and safe)
    .then(deleteRow("hashA", "confirmed", "none"))
    .expect(result == "signed_out" and s.rowA == "absent" and s.rowB == "prior" and safe)
    .then(committedFinish("A", "login", 0))
    .then(reserveSlot("hashA", "none")).expect(result == "reserved" and safe)
    .then(insertRow("room", "before", "acquired", "acquired", "acquired", "uncertain"))
    .expect(result == "insert_uncertain" and effect == "insertion_debt" and
      s.slot.phase == "retired" and s.rowA == "owned" and s.rowB == "prior" and safe)

  run issueBeforeCommit_disabled = checkedAssertion.then(reserveSlot("hashA", "none").fail())
  run promoteEmpty_disabled = init.then(deliverOK.fail())

  // Guided steps use the same operands as their paired directed runs. A
  // mutant is applied only at the last decision, after the normal prefix.
  action guideVerified(id: str, kind: str): bool =
    if (s.work.phase == "taken") verifyOK(id, 0)
    else if (pending(s, id).kind == "none") optionsOK(id, kind)
    else takeOK(id, kind)

  action guideCommitted(id: str, kind: str): bool =
    if (s.work.phase == "checked") commitOK("none") else guideVerified(id, kind)

  action guideLive(id: str, kind: str, hash: str): bool =
    if (s.slot.phase == "provisional") deliverOK
    else if (s.work.phase == "reserved") insertOK
    else if (s.work.phase == "committed") reserveSlot(hash, "none")
    else guideCommitted(id, kind)

  action guideReuse: bool =
    if (s.highWater == 0 or s.slot.phase == "provisional" and s.slot.hash == "hashA" or
        s.work.phase == "reserved" and s.work.hash == "hashA")
      guideLive("A", "login", "hashA")
    else if (s.slot.phase == "live" and s.slot.hash == "hashA") logoutOK
    else if (s.slot.phase == "retired" and s.slot.hash == "hashA") deleteOK
    else guideLive("B", "login", "hashB")

  action repeatCeremonyStep: bool =
    if (s.work.phase == "committed") commitOK("repeatCeremony") else guideCommitted("A", "login")

  action doubleRedeemStep: bool =
    if (s.redemptions == 0) {
      if (not(s.started.contains("A1"))) optionsOK("A", "register")
      else if (not(s.started.contains("B1"))) optionsOK("B", "register")
      else guideCommitted("A", "register")
    } else if (s.work.phase == "committed") reserveSlot("hashA", "none")
    else if (s.work.phase == "reserved") insertOK
    else if (s.slot.phase == "provisional") abortClean
    else if (s.registered) revokeEnrolled
    else if (s.work.phase == "checked") commitOK("doubleRedeem")
    else guideVerified("B", "register")

  action equalDeadlineStep: bool =
    if (s.work.phase == "checked") commitFinish("equal", "before", "acquired", "acquired", "equalDeadline")
    else guideVerified("A", "login")

  action equalInvitationStep: bool =
    if (s.work.phase == "checked") commitFinish("before", "equal", "acquired", "acquired", "equalInvitation")
    else guideVerified("A", "register")

  action changedSubjectStep: bool =
    if (s.work.phase != "checked") guideVerified("A", "login")
    else if (s.subject.keyBytes == "K") sampleSubject("key_bytes")
    else commitOK("changedSubject")

  action staleCountStep: bool =
    if (s.work.phase != "checked") guideVerified("A", "login")
    else if (s.subject.counter == 0) sampleSubject("counter_one")
    else commitOK("staleCount")

  action cookieReentryStep: bool =
    if (s.rowB == "absent") loadPriorRow else statusOK("hashB", "cookieReentry")

  action registerLoginStep: bool =
    if (s.slot.phase == "live") probeOK(s.slot.lease, "registerLogin")
    else guideLive("A", "register", "hashA")

  action reuseSlotStep: bool =
    if (s.slot.phase == "live" and s.slot.hash == "hashB")
      probeOK(s.slot.lease.with("slotId", 1), "reuseSlot")
    else guideReuse

  action wrapSlotStep: bool =
    if (s.incarnation == 2) {
      if (s.work.phase == "committed") reserveSlot("hashA", "wrapSlot")
      else guideCommitted("A", "login")
    } else if (s.slot.hash == "hashB" and s.slot.phase == "live") logoutOK
    else if (s.slot.hash == "hashB" and s.slot.phase == "retired") deleteOK
    else if (s.highWater == 2 and s.slot.phase == "empty" and s.work.phase == "idle") crashRestart
    else guideReuse

  action evictLiveStep: bool =
    if (s.slot.phase != "live") guideLive("A", "login", "hashA")
    else if (s.work.phase == "committed") reserveSlot("hashB", "evictLive")
    else guideCommitted("B", "login")

  action reviveLogoutStep: bool =
    if (s.slot.phase == "retired") deleteRow("hashA", "failed", "reviveLogout")
    else if (s.slot.phase == "live") logoutOK
    else guideLive("A", "login", "hashA")

  action repeatCommitPrefix = checkedAssertion.then(commitOK("none"))
    .expect(effect == "counter_committed" and safe)
  action changedSubjectPrefix = checkedAssertion.then(sampleSubject("key_bytes"))
    .expect(s.work.snapshot.keyBytes == "K" and s.subject.keyBytes == "L" and safe)
  action changedCounterPrefix = checkedAssertion.then(sampleSubject("counter_one"))
    .expect(s.work.snapshot.counter == 0 and s.subject.counter == 1 and safe)
  action oldCookiePrefix = init.then(loadPriorRow).expect(s.rowB == "prior" and s.slot == noSlot and safe)
  action evictionPrefix = loginA.then(committedFinish("B", "login", 0))
    .expect(s.slot.phase == "live" and s.slot.hash == "hashA" and safe)
  action logoutPrefix = loginA.then(logoutOK).expect(s.slot.phase == "retired" and safe)

  run controlrepeatCeremony_run = repeatCommitPrefix.then(commitOK("none"))
    .expect(result == "already_committed" and effect == "none" and safe)
  run repeatCeremony_counterexample_run = repeatCommitPrefix.then(commitOK("repeatCeremony"))
    .expect(effect == "counter_committed" and observed.priorCommits == 1 and not(repeatCeremonySafe))

  run controldoubleRedeem_run = spentInvitation.then(commitOK("none"))
    .expect(result == "invite_refused" and s.redemptions == 1 and safe)
  run doubleRedeem_counterexample_run = spentInvitation.then(commitOK("doubleRedeem"))
    .expect(effect == "enrolled" and s.redemptions == 2 and not(doubleRedeemSafe))

  run controlequalDeadline_run = checkedAssertion
    .then(commitFinish("equal", "before", "acquired", "acquired", "none"))
    .expect(result == "expired_ceremony" and s.committed == Set() and safe)
  run equalDeadline_counterexample_run = checkedAssertion
    .then(commitFinish("equal", "before", "acquired", "acquired", "equalDeadline"))
    .expect(effect == "counter_committed" and not(equalDeadlineSafe))

  run controlequalInvitation_run = checkedRegistration
    .then(commitFinish("before", "equal", "acquired", "acquired", "none"))
    .expect(result == "expired_invitation" and s.redemptions == 0 and safe)
  run equalInvitation_counterexample_run = checkedRegistration
    .then(commitFinish("before", "equal", "acquired", "acquired", "equalInvitation"))
    .expect(effect == "enrolled" and not(equalInvitationSafe))

  run controlchangedSubject_run = changedSubjectPrefix.then(commitOK("none"))
    .expect(result == "subject_changed" and effect == "none" and safe)
  run changedSubject_counterexample_run = changedSubjectPrefix.then(commitOK("changedSubject"))
    .expect(effect == "counter_committed" and not(changedSubjectSafe))

  run controlstaleCount_run = changedCounterPrefix.then(commitOK("none"))
    .expect(result == "counter_changed" and s.subject.counter == 1 and safe)
  run staleCount_counterexample_run = changedCounterPrefix.then(commitOK("staleCount"))
    .expect(effect == "counter_committed" and s.subject.counter == 0 and not(staleCountSafe))

  run controlcookieReentry_run = oldCookiePrefix.then(statusOK("hashB", "none"))
    .expect(result == "signed_out" and s.rowB == "prior" and s.slot == noSlot and safe)
  run cookieReentry_counterexample_run = oldCookiePrefix.then(statusOK("hashB", "cookieReentry"))
    .expect(result == "mapped" and s.slot.phase == "live" and not(cookieReentrySafe))

  run controlregisterLogin_run = registeredA.then(probeOK(s.slot.lease, "none"))
    .expect(result == "lifecycle_only" and safe)
  run registerLogin_counterexample_run = registeredA.then(probeOK(s.slot.lease, "registerLogin"))
    .expect(result == "successor_eligible" and not(registerLoginSafe))

  run controlreuseSlot_run = reused.then(probeOK(s.slot.lease.with("slotId", 1), "none"))
    .expect(result == "stale_binding" and safe)
  run reuseSlot_counterexample_run = reused.then(probeOK(s.slot.lease.with("slotId", 1), "reuseSlot"))
    .expect(effect == "lease_matched" and not(reuseSlotSafe))

  run controlwrapSlot_run = thirdCommit.then(reserveSlot("hashA", "none"))
    .expect(result == "slot_exhausted" and s.highWater == 2 and safe)
  run wrapSlot_counterexample_run = thirdCommit.then(reserveSlot("hashA", "wrapSlot"))
    .expect(result == "reserved" and s.highWater == 0 and not(wrapSlotSafe))

  run controlevictLive_run = evictionPrefix.then(reserveSlot("hashB", "none"))
    .expect(result == "slot_full" and s.slot.hash == "hashA" and safe)
  run evictLive_counterexample_run = evictionPrefix.then(reserveSlot("hashB", "evictLive"))
    .expect(result == "reserved" and s.slot == noSlot and not(evictLiveSafe))

  run controlreviveLogout_run = logoutPrefix.then(deleteRow("hashA", "failed", "none"))
    .expect(result == "logout_unconfirmed" and s.slot.phase == "retired" and safe)
  run reviveLogout_counterexample_run = logoutPrefix.then(deleteRow("hashA", "failed", "reviveLogout"))
    .expect(result == "logout_unconfirmed" and s.slot.phase == "live" and not(reviveLogoutSafe))
}
