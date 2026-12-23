module model {
  pure val CEREMONY_TTL = 3
  pure val MAX_PENDING = 1
  pure val MAX_STARTS = 3
  pure val START_WINDOW = 5
  pure val MAX_SESSIONS = 2

  var clock: int
  var kindA: str
  var kindB: str
  var deadlineA: int
  var deadlineB: int
  var starts: List[int]
  var sessions: int
  var enrolled: bool
  var revoked: bool
  var userActive: bool
  var signCount: int
  var op: str
  var slot: int
  var incoming: int
  var outcome: str

  pure def livePending(kind: str, deadline: int, now: int): bool =
    kind != "none" and now < deadline

  pure def admitted(isEnabled: bool, isEnrolled: bool, isRevoked: bool): bool =
    isEnabled and isEnrolled and not(isRevoked)

  action init: bool = all {
    clock' = 0,
    kindA' = "none",
    kindB' = "none",
    deadlineA' = 0,
    deadlineB' = 0,
    starts' = [],
    sessions' = 0,
    enrolled' = false,
    revoked' = false,
    userActive' = true,
    signCount' = 0,
    op' = "init",
    slot' = 0,
    incoming' = 0,
    outcome' = "ok",
  }

  action keepCredential: bool = all {
    enrolled' = enrolled,
    revoked' = revoked,
    userActive' = userActive,
    signCount' = signCount,
  }

  action keepCeremonies: bool = all {
    kindA' = kindA,
    kindB' = kindB,
    deadlineA' = deadlineA,
    deadlineB' = deadlineB,
    starts' = starts,
  }

  action noteAction(name: str, at: int, count: int, result: str): bool = all {
    op' = name,
    slot' = at,
    incoming' = count,
    outcome' = result,
  }

  // A new ceremony uses a fresh ID, so a live slot is never overwritten.
  action startCeremony(at: int, kind: str, name: str): bool =
    val liveA = livePending(kindA, deadlineA, clock)
    val liveB = livePending(kindB, deadlineB, clock)
    val prunedA = if (liveA) kindA else "none"
    val prunedB = if (liveB) kindB else "none"
    val count = (if (liveA) 1 else 0) + (if (liveB) 1 else 0)
    val recent = starts.select(t => clock - t < START_WINDOW)
    val full = count >= MAX_PENDING
    val limited = length(recent) >= MAX_STARTS
    val granted = not(full) and not(limited)
    all {
      if (at == 0) not(liveA) or full else not(liveB) or full,
      kindA' = if (granted and at == 0) kind else prunedA,
      kindB' = if (granted and at == 1) kind else prunedB,
      deadlineA' = if (granted and at == 0) clock + CEREMONY_TTL else deadlineA,
      deadlineB' = if (granted and at == 1) clock + CEREMONY_TTL else deadlineB,
      starts' = if (full) starts else if (limited) recent else recent.append(clock),
      clock' = clock,
      sessions' = sessions,
      keepCredential,
      noteAction(name, at, 0, if (granted) "ok" else "capacity"),
    }

  action startRegistration(at: int): bool = startCeremony(at, "registration", "startRegistration")

  action startLogin(at: int): bool = startCeremony(at, "login", "startLogin")

  // A present ceremony is removed before expiry, kind and subject are judged.
  action finishCeremony(at: int, kind: str, count: int, name: str): bool =
    val held = if (at == 0) kindA else kindB
    val deadline = if (at == 0) deadlineA else deadlineB
    val result =
      if (held == "none") "expired"
      else if (clock >= deadline) "expired"
      else if (held != kind) "invalid"
      else if (sessions >= MAX_SESSIONS) "capacity"
      else if (kind == "registration") (if (userActive) "ok" else "unauthorized")
      else if (not(admitted(userActive, enrolled, revoked))) "unauthorized"
      else if (not((signCount == 0 and count == 0) or count > signCount)) "unauthorized"
      else "ok"
    val enrolling = result == "ok" and kind == "registration"
    all {
      kindA' = if (at == 0) "none" else kindA,
      kindB' = if (at == 1) "none" else kindB,
      deadlineA' = deadlineA,
      deadlineB' = deadlineB,
      starts' = starts,
      clock' = clock,
      sessions' = if (result == "ok") sessions + 1 else sessions,
      enrolled' = if (enrolling) true else enrolled,
      revoked' = if (enrolling) false else revoked,
      userActive' = userActive,
      signCount' = if (enrolling) 0 else if (result == "ok") count else signCount,
      noteAction(name, at, count, result),
    }

  action finishRegistration(at: int): bool = finishCeremony(at, "registration", 0, "finishRegistration")

  action finishLogin(at: int, count: int): bool = finishCeremony(at, "login", count, "finishLogin")

  action advanceClock: bool = all {
    clock' = clock + 1,
    sessions' = sessions,
    keepCeremonies,
    keepCredential,
    noteAction("advanceClock", 0, 0, "ok"),
  }

  action revokeCredential: bool = all {
    clock' = clock,
    sessions' = sessions,
    keepCeremonies,
    enrolled' = enrolled,
    revoked' = if (enrolled) true else revoked,
    userActive' = userActive,
    signCount' = signCount,
    noteAction("revokeCredential", 0, 0, if (enrolled) "ok" else "missing"),
  }

  action revokeUser: bool = all {
    clock' = clock,
    sessions' = sessions,
    keepCeremonies,
    enrolled' = enrolled,
    revoked' = revoked,
    userActive' = false,
    signCount' = signCount,
    noteAction("revokeUser", 0, 0, "ok"),
  }

  action checkStatus: bool =
    val good = admitted(userActive, enrolled, revoked)
    all {
      clock' = clock,
      sessions' = if (good) sessions else 0,
      keepCeremonies,
      keepCredential,
      noteAction("checkStatus", 0, 0, if (sessions == 0) "signedOut" else if (good) "ok" else "unauthorized"),
    }

  action logoutSession: bool = all {
    clock' = clock,
    sessions' = if (sessions > 0) sessions - 1 else 0,
    keepCeremonies,
    keepCredential,
    noteAction("logoutSession", 0, 0, "ok"),
  }

  action step: bool =
    nondet at = oneOf(Set(0, 1))
    nondet count = oneOf(Set(0, 1, 2, 3))
    any {
      startRegistration(at),
      startLogin(at),
      finishRegistration(at),
      finishLogin(at, count),
      advanceClock,
      revokeCredential,
      revokeUser,
      checkStatus,
      logoutSession,
    }

  val safe = and {
    sessions >= 0,
    sessions <= MAX_SESSIONS,
    length(starts) <= MAX_STARTS,
    not(livePending(kindA, deadlineA, clock) and livePending(kindB, deadlineB, clock)),
  }

  run replayedCeremony_run =
    init
      .then(startRegistration(0))
      .then(finishRegistration(0))
      .then(finishRegistration(0))
      .expect(outcome == "expired" and sessions == 1)

  run expiryBoundary_run =
    init
      .then(startRegistration(0))
      .then(advanceClock)
      .then(advanceClock)
      .then(advanceClock)
      .then(finishRegistration(0))
      .expect(outcome == "expired" and sessions == 0)

  run revokedCredential_run =
    init
      .then(startRegistration(0))
      .then(finishRegistration(0))
      .then(revokeCredential)
      .then(startLogin(0))
      .then(finishLogin(0, 1))
      .expect(outcome == "unauthorized")
      .then(checkStatus)
      .expect(outcome == "unauthorized" and sessions == 0)

  run disabledUser_run =
    init
      .then(startRegistration(0))
      .then(finishRegistration(0))
      .then(revokeUser)
      .then(checkStatus)
      .expect(outcome == "unauthorized" and sessions == 0)

  run sessionCapacity_run =
    init
      .then(startRegistration(0))
      .then(finishRegistration(0))
      .then(startLogin(0))
      .then(finishLogin(0, 1))
      .then(startLogin(0))
      .then(finishLogin(0, 2))
      .expect(outcome == "capacity" and sessions == 2)
      .then(logoutSession)
      .expect(sessions == 1)

  run counterStall_run =
    init
      .then(startRegistration(0))
      .then(finishRegistration(0))
      .then(logoutSession)
      .then(startLogin(0))
      .then(finishLogin(0, 2))
      .then(startLogin(0))
      .then(finishLogin(0, 2))
      .expect(outcome == "unauthorized")

  run startRate_run =
    init
      .then(startLogin(0))
      .then(finishLogin(0, 1))
      .then(startLogin(0))
      .then(finishLogin(0, 1))
      .then(startLogin(0))
      .then(finishLogin(0, 1))
      .then(startLogin(0))
      .expect(outcome == "capacity")

  run pendingCapacity_run =
    init
      .then(startLogin(0))
      .then(startLogin(1))
      .expect(outcome == "capacity")
      .then(finishRegistration(0))
      .expect(outcome == "invalid")
}
