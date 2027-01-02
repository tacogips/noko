// One drone, two processes that may own it, an observer and a user who cancels
// (docs/migration/noko-delegate-agents.md, section 12). `lock` is the run lock:
// 0 is free. Every change of `row` carries the event and result that
// odin/delegate.step must accept; `refused` carries one it must refuse.
module delegate {
  type Step = { op: str, ev: str, res: str, actor: int }
  type Authority = { revision: int, life: str, scope: int, captured: int, capturedScope: int,
                     grant: bool, reason: str, launchViolation: bool, claimViolation: bool }
  var auth: Authority

  var inp: Step
  var row: str
  var lock: int
  var owner: int
  var launches: int
  var settlements: int
  var crashed: bool
  var cancelReq: bool
  var endState: str
  var launchedAfterCrash: bool
  // A crashed process is gone; it never takes a lock again.
  var dead: Set[int]

  pure val Owners: Set[int] = Set(1, 2)
  pure val Results: Set[str] = Set("completed", "truncated", "failedError", "cancelled", "unknown")
  pure val Active: Set[str] = Set("starting", "running")

  val eligible = auth.life == "active" and auth.grant
  val matching = auth.scope == auth.capturedScope and auth.revision == auth.captured
  val permitted = eligible and matching and not(cancelReq)
  val refusal = if (auth.scope != auth.capturedScope) "topic_wrong_owner"
                else if (auth.revision != auth.captured) "topic_stale"
                else if (auth.life != "active") "topic_inactive"
                else if (cancelReq) "cancelled"
                else "launch_grant_invalid"

  pure def isTerminal(s: str): bool = Results.contains(s)

  action init = all {
    inp' = { op: "init", ev: "", res: "", actor: 0 },
    row' = "none",
    lock' = 0,
    owner' = 0,
    launches' = 0,
    settlements' = 0,
    crashed' = false,
    cancelReq' = false,
    endState' = "",
    launchedAfterCrash' = false,
    dead' = Set(),
    auth' = { revision: 1, life: "active", scope: 1, captured: 0, capturedScope: 0,
              grant: true, reason: "", launchViolation: false, claimViolation: false },
  }

  action unchangedExcept(op: str): bool = all {
    inp' = { op: op, ev: "", res: "", actor: 0 },
    row' = row,
    settlements' = settlements,
    endState' = endState,
  }

  action enqueue = all {
    row == "none", eligible,
    inp' = { op: "insert", ev: "", res: "queued", actor: 0 },
    row' = "queued",
    auth' = { ...auth, captured: auth.revision, capturedScope: auth.scope },
    lock' = lock, owner' = owner, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action takeLock(o: int): bool = all {
    lock == 0,
    not(dead.contains(o)),
    row != "none" or o == 1,
    inp' = { op: "lock", ev: "", res: "", actor: o },
    row' = row, settlements' = settlements, endState' = endState,
    auth' = auth,
    lock' = o,
    owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  // The direct sender holds the lock and inserts the row as Starting.
  action insertStarted = all {
    row == "none",
    lock != 0, eligible,
    inp' = { op: "insert", ev: "", res: "starting", actor: 0 },
    row' = "starting",
    owner' = lock,
    auth' = { ...auth, captured: auth.revision, capturedScope: auth.scope },
    lock' = lock, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action claim = all {
    row == "queued",
    lock != 0, permitted,
    auth' = { ...auth, claimViolation: auth.claimViolation or not(permitted) },
    inp' = { op: "event", ev: "claim", res: "queued", actor: 0 },
    row' = "starting",
    owner' = lock,
    lock' = lock, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  // Only the process that made the transition into Starting launches, once.
  action launch = all {
    row == "starting", permitted,
    auth' = { ...auth, launchViolation: auth.launchViolation or not(
      matching and auth.life == "active" and auth.grant and not(cancelReq)
      and row == "starting" and lock == owner and launches == 0) },
    owner != 0,
    lock == owner,
    launches == 0,
    unchangedExcept("launch"),
    launches' = launches + 1,
    launchedAfterCrash' = (launchedAfterCrash or crashed), dead' = dead,
    lock' = lock, owner' = owner, crashed' = crashed, cancelReq' = cancelReq,
  }

  action firstEvent = all {
    auth' = auth,
    row == "starting",
    lock == owner, owner != 0,
    launches == 1,
    inp' = { op: "event", ev: "firstEvent", res: "queued", actor: 0 },
    row' = "running",
    lock' = lock, owner' = owner, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action settle(r: str): bool = all {
    auth' = auth,
    Active.contains(row),
    lock == owner, owner != 0,
    launches == 1,
    r == "cancelled" implies cancelReq,
    inp' = { op: "event", ev: "settle", res: r, actor: 0 },
    row' = r,
    settlements' = settlements + 1,
    endState' = r,
    lock' = 0,
    owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action crash = all {
    auth' = auth,
    lock != 0,
    unchangedExcept("crash"),
    dead' = dead.union(Set(lock)),
    lock' = 0,
    // Only the loss of an active drone's owner forbids a later launch.
    crashed' = (crashed or Active.contains(row)),
    owner' = owner, launches' = launches, cancelReq' = cancelReq, launchedAfterCrash' = launchedAfterCrash,
  }

  // An observer that finds the lock free settles an active row as lost.
  action observeLost = all {
    auth' = auth,
    Active.contains(row),
    lock == 0,
    inp' = { op: "event", ev: "ownerLost", res: "queued", actor: 0 },
    row' = "unknown",
    settlements' = settlements + 1,
    endState' = "unknown",
    lock' = 0, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action requestCancel = all {
    auth' = auth,
    Active.contains(row),
    not(cancelReq),
    unchangedExcept("cancel"),
    cancelReq' = true,
    lock' = lock, owner' = owner, launches' = launches, crashed' = crashed,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action withdraw = all {
    auth' = auth,
    row == "queued",
    inp' = { op: "event", ev: "withdraw", res: "queued", actor: 0 },
    row' = "cancelled",
    settlements' = settlements + 1,
    endState' = "cancelled",
    lock' = lock, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  // A second writer that lost the race: the event is refused and nothing moves.
  action refused(ev: str, r: str): bool = all {
    auth' = auth,
    isTerminal(row) or (ev == "claim" and Active.contains(row)),
    inp' = { op: "refused", ev: ev, res: r, actor: 0 },
    row' = row,
    lock' = lock, owner' = owner, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action authorityEdit(op: str): bool = all {
    not(isTerminal(row)),
    (op == "pause" and auth.life == "active") or (op == "resume" and auth.life == "paused"),
    unchangedExcept(op),
    auth' = { ...auth, life: if (op == "pause") "paused" else "active", revision: auth.revision + 1 },
    lock' = lock, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action restart = all {
    row == "queued", lock == 0,
    unchangedExcept("restart"),
    auth' = auth,
    lock' = lock, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action authorityChanged(op: str): bool = all {
    row == "queued" or (row == "starting" and launches == 0),
    (op == "swap" and auth.scope == 1) or (op == "revoke" and auth.grant),
    unchangedExcept(op),
    auth' = { ...auth, scope: if (op == "swap") 2 else auth.scope, grant: op != "revoke" and auth.grant },
    lock' = lock, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action deniedAdmission(route: str): bool = all {
    row == "none", not(eligible), route == "queued" or lock != 0,
    inp' = { op: "denyInsert", ev: "", res: route, actor: 0 },
    row' = row, settlements' = settlements, endState' = endState,
    auth' = { ...auth, reason: if (auth.life != "active") "topic_inactive" else "launch_grant_invalid" },
    lock' = lock, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action deniedClaim = all {
    row == "queued", lock != 0, not(permitted),
    inp' = { op: "denyClaim", ev: "withdraw", res: "queued", actor: 0 },
    row' = "cancelled", settlements' = settlements + 1, endState' = "cancelled",
    auth' = { ...auth, reason: refusal },
    lock' = 0, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action deniedStart = all {
    row == "starting", lock == owner, lock != 0, launches == 0, not(permitted),
    inp' = { op: "denyStart", ev: "settle", res: if (cancelReq) "cancelled" else "failedError", actor: 0 },
    row' = if (cancelReq) "cancelled" else "failedError", settlements' = settlements + 1,
    endState' = if (cancelReq) "cancelled" else "failedError",
    auth' = { ...auth, reason: if (cancelReq) "cancelled" else refusal },
    lock' = 0, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action step = any {
    enqueue,
    authorityEdit("pause"), authorityEdit("resume"),
    authorityChanged("swap"), authorityChanged("revoke"), restart,
    deniedAdmission("queued"), deniedAdmission("starting"), deniedClaim, deniedStart,
    { nondet o = Owners.oneOf() takeLock(o) },
    insertStarted,
    claim,
    launch,
    firstEvent,
    { nondet r = Results.oneOf() settle(r) },
    crash,
    observeLost,
    requestCancel,
    withdraw,
    { nondet e = Set("claim", "withdraw", "firstEvent", "settle", "ownerLost").oneOf()
      nondet r = Results.oneOf()
      refused(e, r) },
  }

  val atMostOneLaunch = launches <= 1
  val launchLeftQueued = launches == 1 implies (row != "none" and row != "queued")
  val settledOnce = settlements <= 1
  val terminalStays = endState == "" or row == endState
  val noLaunchAfterCrash = not(launchedAfterCrash)
  val safe = atMostOneLaunch and launchLeftQueued and settledOnce and terminalStays and noLaunchAfterCrash
    and not(auth.launchViolation) and not(auth.claimViolation)
    and (auth.captured > 0 and auth.captured < auth.revision implies not(permitted))

  run completedTest =
    init.then(takeLock(1)).then(insertStarted).then(launch).then(firstEvent).then(settle("completed"))
      .expect(row == "completed" and launches == 1 and settlements == 1)
      .then(refused("settle", "failedError"))
      .expect(row == "completed")

  run lostTest =
    init.then(takeLock(1)).then(insertStarted).then(launch).then(crash).then(observeLost)
      .expect(row == "unknown" and launches == 1)
      .then(refused("claim", "completed"))
      .expect(row == "unknown" and launches == 1 and safe)

  run cancelQueuedTest =
    init.then(enqueue).then(withdraw)
      .expect(row == "cancelled" and launches == 0)
      .then(refused("claim", "completed"))
      .expect(row == "cancelled")

  run cancelRunningTest =
    init.then(enqueue).then(takeLock(2)).then(claim).then(launch).then(firstEvent).then(requestCancel)
      .then(settle("cancelled"))
      .expect(row == "cancelled" and launches == 1 and settlements == 1)

  run raceTest =
    init.then(enqueue).then(takeLock(1)).then(claim)
      .then(refused("claim", "completed"))
      .then(launch).then(settle("truncated"))
      .then(refused("ownerLost", "completed"))
      .expect(row == "truncated" and launches == 1 and settlements == 1 and safe)
  run pausedAdmissionTest =
    init.then(authorityEdit("pause")).then(deniedAdmission("queued")).then(takeLock(1))
      .then(deniedAdmission("starting")).expect(row == "none" and launches == 0)
  run pausedDirectStartTest =
    init.then(takeLock(1)).then(insertStarted).then(authorityEdit("pause")).then(deniedStart)
      .expect(row == "failedError" and launches == 0 and auth.reason == "topic_stale")
  run pausedClaimTest =
    init.then(enqueue).then(authorityEdit("pause")).then(restart).then(takeLock(2)).then(deniedClaim)
      .expect(row == "cancelled" and launches == 0)
  run staleClaimTest =
    init.then(enqueue).then(authorityEdit("pause")).then(authorityEdit("resume"))
      .then(takeLock(2)).then(deniedClaim).expect(row == "cancelled" and launches == 0 and auth.life == "active")
  run pausedClaimedStartTest =
    init.then(enqueue).then(takeLock(2)).then(claim).then(authorityEdit("pause")).then(deniedStart)
      .expect(row == "failedError" and launches == 0)
  run revokedStartTest =
    init.then(enqueue).then(takeLock(2)).then(claim).then(authorityChanged("revoke")).then(deniedStart)
      .expect(launches == 0 and auth.reason == "launch_grant_invalid")
  run replacedOwnerTest =
    init.then(enqueue).then(authorityChanged("swap")).then(takeLock(2)).then(deniedClaim)
      .expect(launches == 0 and auth.reason == "topic_wrong_owner")
  run cancelStartingTest =
    init.then(enqueue).then(takeLock(2)).then(claim).then(requestCancel).then(deniedStart)
      .expect(launches == 0 and auth.reason == "cancelled")
  run startThenPauseTest =
    init.then(takeLock(1)).then(insertStarted).then(launch).then(authorityEdit("pause")).then(settle("completed"))
      .expect(launches == 1 and auth.life == "paused")
  run resumedProgressTest =
    init.then(authorityEdit("pause")).then(authorityEdit("resume")).then(enqueue).then(takeLock(2))
      .then(claim).then(launch).then(settle("completed")).expect(launches == 1 and row == "completed")
}
