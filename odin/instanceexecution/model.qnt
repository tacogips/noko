// Quint model of local instance execution over two keys and two definition
// versions (docs/migration/noko-local-instance-execution.md). Every step records
// its operation and inputs. odin/instanceexecution/replay drives the production
// decision with only those inputs and compares every observable.
module model {
  type Execution = { session: int, revision: int, digest: int, phase: str, label: int }

  var op: str
  var inKey: int
  var inExpected: int
  var inSession: int
  var inDigest: int
  var inApplied: int
  var inOutcome: str
  var inJournaled: bool
  var inAuth: bool
  var inFull: bool
  var inLabel: int
  var live: List[bool]
  var row: List[int]
  var birth: List[int]
  var selRev: List[int]
  var selDigest: List[int]
  var history: List[List[Execution]]
  var last: int
  var why: str
  var fx: str

  pure val ABSENT: Execution = { session: 0, revision: 0, digest: 0, phase: "none", label: 0 }

  pure def isActive(p: str): bool = p == "starting" or p == "running" or p == "cancelling"

  action init: bool = all {
    op' = "init", inKey' = 0, inExpected' = 0, inSession' = 0, inDigest' = 0, inApplied' = 0,
    inOutcome' = "completed", inJournaled' = false, inAuth' = true, inFull' = false, inLabel' = 0,
    live' = [true, true],
    row' = [1, 1],
    birth' = [1, 2],
    selRev' = [0, 0],
    selDigest' = [0, 0],
    history' = [[], []],
    last' = 0,
    why' = "none",
    fx' = "none",
  }

  action operate(name: str, key: int, expected: int, session: int, digest: int, applied: int, outcome: str,
                 journaled: bool, auth: bool, full: bool, label: int): bool = {
    val items = history[key]
    val heldList = items.select(e => isActive(e.phase))
    val busy = heldList.length() > 0
    val found = items.select(e => e.session == session and session != 0)
    val target = if (found.length() > 0) found[0] else ABSENT
    val missing = target.session == 0
    val reason =
      if (not(auth)) "denied"
      else if (name == "reload")
        if (not(live[key])) "notFound"
        else if (expected != row[key]) "stale"
        else if (busy) "busy"
        else if (selRev[key] == 0 and digest != birth[key]) "mismatch"
        else "none"
      else if (name == "run")
        if (not(live[key])) "notFound"
        else if (expected != row[key]) "stale"
        else if (busy) "busy"
        else if (selRev[key] == 0 or selRev[key] != row[key]) "unselected"
        else if (full) "exhausted"
        else "none"
      else if (missing) "notFound"
      else if (name == "start")
        if (target.phase != "starting") "stale"
        else if (not(live[key]) or row[key] != target.revision or selDigest[key] != target.digest) "stale"
        else "none"
      else if (name == "cancel")
        if (expected != target.revision) "stale"
        else if (not(isActive(target.phase))) "settled"
        else if (not(journaled)) "unavailable"
        else "none"
      else if (name == "settle")
        if (isActive(outcome)) "invalid"
        else if (not(isActive(target.phase)) and target.phase != outcome) "settled"
        else "none"
      else
        if (not(isActive(target.phase))) "settled"
        else if (journaled) "busy"
        else "none"
    val change =
      if (reason != "none") "none"
      else if (name == "reload")
        if (selRev[key] == row[key] and selDigest[key] == applied) "none" else "select"
      else if (name == "run") "reserve"
      else if (name == "start") "update"
      else if (name == "cancel")
        if (target.phase == "cancelling") "signal" else "update"
      else if (name == "settle")
        if (isActive(target.phase)) "update" else "none"
      else "release"
    val nextPhase =
      if (name == "start") "running"
      else if (name == "cancel") "cancelling"
      else outcome
    val updated =
      { session: target.session, revision: target.revision, digest: target.digest, phase: nextPhase,
        label: if (name == "cancel") label else target.label }
    val nextItems =
      if (change == "reserve")
        items.append({ session: last + 1, revision: row[key], digest: selDigest[key], phase: "starting", label: 0 })
      else if (change == "update")
        items.foldl([], (acc, e) => acc.append(if (e.session == session) updated else e))
      else if (change == "release") items.select(e => e.session != session)
      else items
    all {
      op' = name, inKey' = key, inExpected' = expected, inSession' = session, inDigest' = digest,
      inApplied' = applied, inOutcome' = outcome, inJournaled' = journaled, inAuth' = auth, inFull' = full, inLabel' = label,
      live' = live, row' = row, birth' = birth,
      selRev' = if (change == "select") selRev.replaceAt(key, row[key]) else selRev,
      selDigest' = if (change == "select") selDigest.replaceAt(key, applied) else selDigest,
      history' = history.replaceAt(key, nextItems),
      last' = if (change == "reserve") last + 1 else last,
      why' = reason,
      fx' = change,
    }
  }

  // Ordinary edits, reopening and a lost publication are store facts around the
  // decision. A lost publication and a reopen change nothing.
  action around(name: str, key: int, digest: int): bool = all {
    op' = name, inKey' = key, inExpected' = 0, inSession' = 0, inDigest' = digest, inApplied' = 0,
    inOutcome' = "completed", inJournaled' = false, inAuth' = true, inFull' = false, inLabel' = 0,
    live' =
      if (name == "remove") live.replaceAt(key, false)
      else if (name == "recreate") live.replaceAt(key, true)
      else live,
    row' =
      if (name == "edit" or name == "remove" or name == "recreate") row.replaceAt(key, row[key] + 1)
      else row,
    birth' = if (name == "recreate") birth.replaceAt(key, digest) else birth,
    selRev' = if (name == "remove") selRev.replaceAt(key, 0) else selRev,
    selDigest' = if (name == "remove") selDigest.replaceAt(key, 0) else selDigest,
    history' = history,
    last' = last,
    why' = "none",
    fx' = "none",
  }

  action reload(key: int, expected: int, digest: int): bool =
    operate("reload", key, expected, 0, digest, digest, "completed", false, true, false, 0)
  action reloadAs(key: int, expected: int, digest: int, applied: int): bool =
    operate("reload", key, expected, 0, digest, applied, "completed", false, true, false, 0)
  action dispatch(key: int, expected: int): bool =
    operate("run", key, expected, 0, 0, 0, "completed", false, true, false, 0)
  action begin(key: int, session: int): bool =
    operate("start", key, 0, session, 0, 0, "completed", false, true, false, 0)
  action stop(key: int, expected: int, session: int, journaled: bool, label: int): bool =
    operate("cancel", key, expected, session, 0, 0, "completed", journaled, true, false, label)
  action finish(key: int, session: int, outcome: str): bool =
    operate("settle", key, 0, session, 0, 0, outcome, true, true, false, 0)
  action rollback(key: int, session: int, journaled: bool): bool =
    operate("abandon", key, 0, session, 0, 0, "completed", journaled, true, false, 0)

  action step: bool = {
    nondet key = 0.to(1).oneOf()
    nondet choice = 0.to(9).oneOf()
    nondet expected = 0.to(3).oneOf()
    nondet session = 0.to(3).oneOf()
    nondet digest = 1.to(2).oneOf()
    nondet applied = 1.to(2).oneOf()
    nondet outcome = Set("completed", "failed", "cancelled", "running").oneOf()
    nondet journaled = Set(true, false).oneOf()
    nondet rare = 0.to(7).oneOf()
    nondet name = Set("edit", "remove", "recreate", "reopen", "uncertain").oneOf()
    val wanted = if (rare > 1) row[key] else expected
    any {
      all { choice <= 1, operate("reload", key, wanted, 0, digest, applied, "completed", false, rare != 0, false, 0) },
      all { choice == 2 or choice == 3, operate("run", key, wanted, 0, 0, 0, "completed", false, true, rare == 1, 0) },
      all { choice == 4, begin(key, session) },
      all { choice == 5, stop(key, expected, session, journaled, digest) },
      all { choice == 6, finish(key, session, outcome) },
      all { choice == 7, rollback(key, session, journaled) },
      all { choice >= 8, name != "edit" and name != "remove" or live[key], name != "recreate" or not(live[key]),
            around(name, key, digest) },
    }
  }

  val safe = all {
    0.to(1).forall(k => history[k].select(e => isActive(e.phase)).length() <= 1),
    0.to(1).forall(k => history[k].indices().forall(i => history[k][i].session > 0 and history[k][i].session <= last)),
    0.to(1).forall(k => (selRev[k] == 0) == (selDigest[k] == 0)),
    fx != "none" implies why == "none",
  }

  run reload_run = init
    .then(dispatch(0, 1)).expect(why == "unselected")
    .then(reload(0, 1, 2)).expect(why == "mismatch")
    .then(reload(0, 1, 1)).expect(fx == "select")
    .then(reload(0, 1, 1)).expect(fx == "none" and why == "none")
    .then(reload(0, 1, 2)).expect(fx == "select" and selDigest[0] == 2)
    .then(reload(1, 1, 2)).expect(fx == "select" and selDigest[0] == 2 and safe)

  run duplicate_run = init
    .then(reload(0, 1, 1))
    .then(dispatch(0, 1)).expect(fx == "reserve")
    .then(dispatch(0, 1)).expect(why == "busy")
    .then(begin(0, 1))
    .then(dispatch(0, 1)).expect(why == "busy")
    .then(reload(0, 1, 2)).expect(why == "busy")
    .then(reload(1, 1, 2)).expect(why == "none")
    .then(dispatch(1, 1)).expect(fx == "reserve" and last == 2 and safe)

  run denial_run = init
    .then(operate("reload", 0, 1, 0, 1, 1, "completed", false, false, false, 0)).expect(why == "denied")
    .then(reload(0, 2, 1)).expect(why == "stale")
    .then(reload(0, 1, 1))
    .then(operate("run", 0, 1, 0, 0, 0, "completed", false, true, true, 0)).expect(why == "exhausted")
    .then(around("edit", 0, 1))
    .then(dispatch(0, 2)).expect(why == "unselected" and last == 0 and safe)

  run stale_completion_run = init
    .then(reload(0, 1, 1))
    .then(dispatch(0, 1)).then(begin(0, 1))
    .then(finish(0, 1, "completed")).expect(fx == "update")
    .then(dispatch(0, 1)).then(begin(0, 2))
    .then(finish(0, 1, "failed")).expect(why == "settled")
    .then(finish(0, 3, "completed")).expect(why == "notFound")
    .then(finish(0, 2, "running")).expect(why == "invalid" and safe)

  run wrong_session_run = init
    .then(reload(0, 1, 1))
    .then(dispatch(0, 1)).then(begin(0, 1))
    .then(stop(0, 1, 2, true, 1)).expect(why == "notFound" and fx == "none")

  run cancel_race_run = init
    .then(reload(0, 1, 1))
    .then(dispatch(0, 1)).then(begin(0, 1))
    .then(stop(0, 1, 1, false, 1)).expect(why == "unavailable")
    .then(stop(0, 1, 1, true, 1)).expect(fx == "update")
    .then(stop(0, 1, 1, true, 2)).expect(fx == "signal" and history[0][0].label == 1)
    .then(finish(0, 1, "completed")).expect(history[0][0].phase == "completed")
    .then(stop(0, 1, 1, true, 2)).expect(why == "settled" and safe)

  run settlement_run = init
    .then(reload(0, 1, 1))
    .then(dispatch(0, 1))
    .then(rollback(0, 1, true)).expect(why == "busy")
    .then(rollback(0, 1, false)).expect(fx == "release")
    .then(dispatch(0, 1)).expect(last == 2)
    .then(around("edit", 0, 1))
    .then(begin(0, 2)).expect(why == "stale")
    .then(stop(0, 1, 2, true, 2)).expect(fx == "update")
    .then(finish(0, 2, "cancelled")).expect(history[0][0].phase == "cancelled" and safe)

  run reopen_run = init
    .then(reload(0, 1, 1))
    .then(dispatch(0, 1)).then(begin(0, 1))
    .then(around("uncertain", 0, 1))
    .then(around("reopen", 0, 1))
    .then(dispatch(0, 1)).expect(why == "busy")
    .then(around("remove", 0, 1))
    .then(around("recreate", 0, 2))
    .then(reload(0, 3, 2)).expect(why == "busy")
    .then(finish(0, 1, "failed"))
    .then(reload(0, 3, 1)).expect(why == "mismatch")
    .then(reload(0, 3, 2)).expect(fx == "select" and safe)

  run patched_selection_run = init
    .then(reloadAs(0, 1, 2, 1)).expect(why == "mismatch")
    .then(reloadAs(0, 1, 1, 2)).expect(fx == "select" and birth[0] == 1 and selDigest[0] == 2)
    .then(reloadAs(0, 1, 1, 2)).expect(fx == "none" and why == "none")
    .then(dispatch(0, 1)).expect(fx == "reserve" and history[0][0].digest == 2)
    .then(begin(0, 1)).expect(fx == "update" and safe)
}
