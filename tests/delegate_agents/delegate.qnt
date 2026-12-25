// One drone, two processes that may own it, an observer and a user who cancels
// (docs/migration/noko-delegate-agents.md, section 12). `lock` is the run lock:
// 0 is free. Every change of `row` carries the event and result that
// odin/delegate.step must accept; `refused` carries one it must refuse.
module delegate {
  type Step = { op: str, ev: str, res: str }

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

  pure def isTerminal(s: str): bool = Results.contains(s)

  action init = all {
    inp' = { op: "init", ev: "", res: "" },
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
  }

  action unchangedExcept(op: str): bool = all {
    inp' = { op: op, ev: "", res: "" },
    row' = row,
    settlements' = settlements,
    endState' = endState,
  }

  action enqueue = all {
    row == "none",
    inp' = { op: "insert", ev: "", res: "queued" },
    row' = "queued",
    lock' = lock, owner' = owner, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action takeLock(o: int): bool = all {
    lock == 0,
    not(dead.contains(o)),
    row != "none" or o == 1,
    unchangedExcept("lock"),
    lock' = o,
    owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  // The direct sender holds the lock and inserts the row as Starting.
  action insertStarted = all {
    row == "none",
    lock != 0,
    inp' = { op: "insert", ev: "", res: "starting" },
    row' = "starting",
    owner' = lock,
    lock' = lock, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action claim = all {
    row == "queued",
    lock != 0,
    inp' = { op: "event", ev: "claim", res: "queued" },
    row' = "starting",
    owner' = lock,
    lock' = lock, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  // Only the process that made the transition into Starting launches, once.
  action launch = all {
    Active.contains(row),
    owner != 0,
    lock == owner,
    launches == 0,
    unchangedExcept("launch"),
    launches' = launches + 1,
    launchedAfterCrash' = (launchedAfterCrash or crashed), dead' = dead,
    lock' = lock, owner' = owner, crashed' = crashed, cancelReq' = cancelReq,
  }

  action firstEvent = all {
    row == "starting",
    lock == owner, owner != 0,
    launches == 1,
    inp' = { op: "event", ev: "firstEvent", res: "queued" },
    row' = "running",
    lock' = lock, owner' = owner, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action settle(r: str): bool = all {
    Active.contains(row),
    lock == owner, owner != 0,
    launches == 1,
    r == "cancelled" implies cancelReq,
    inp' = { op: "event", ev: "settle", res: r },
    row' = r,
    settlements' = settlements + 1,
    endState' = r,
    lock' = 0,
    owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action crash = all {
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
    Active.contains(row),
    lock == 0,
    inp' = { op: "event", ev: "ownerLost", res: "queued" },
    row' = "unknown",
    settlements' = settlements + 1,
    endState' = "unknown",
    lock' = 0, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action requestCancel = all {
    Active.contains(row),
    not(cancelReq),
    unchangedExcept("cancel"),
    cancelReq' = true,
    lock' = lock, owner' = owner, launches' = launches, crashed' = crashed,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action withdraw = all {
    row == "queued",
    inp' = { op: "event", ev: "withdraw", res: "queued" },
    row' = "cancelled",
    settlements' = settlements + 1,
    endState' = "cancelled",
    lock' = lock, owner' = owner, launches' = launches, crashed' = crashed, cancelReq' = cancelReq,
    launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  // A second writer that lost the race: the event is refused and nothing moves.
  action refused(ev: str, r: str): bool = all {
    isTerminal(row) or (ev == "claim" and Active.contains(row)),
    inp' = { op: "refused", ev: ev, res: r },
    row' = row,
    lock' = lock, owner' = owner, launches' = launches, settlements' = settlements,
    crashed' = crashed, cancelReq' = cancelReq, endState' = endState, launchedAfterCrash' = launchedAfterCrash, dead' = dead,
  }

  action step = any {
    enqueue,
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
}
