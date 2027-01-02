// Quint model of the flowrun single-writer scheduler (design.md, "Proof and
// model obligations"). One action per scheduler operation: init, issue,
// success, fail, stop. The post-state records the operation and every input,
// the acceptance bit, the effect that was issued (if any) and every observable.
//
// Fixed small plan, mirrored by odin/flowrun/replay:
//   step 0  literal; output "green" selects step 1, any other output step 2
//   step 1  sink
//   step 2  fanout to worker step 3 over three items with concurrency 1 or 2,
//           join step 4 (a sink)
// The model computes routes itself, from the step and the symbolic output, so
// it does not depend on the plan decoder that the native replay exercises.
//
// `safe` is written from the design text over the recorded history (`hist`,
// `fz`) and never calls the transition guards. Out of model scope: JSON
// decoding, text limits, threads, allocation, signals, Miko. Those have their
// own native tests.
module flowrun {
  type Ticket = { runId: int, serial: int, step: int, wave: int, item: int }

  type St = {
    admitted: bool, runId: int, limit: int, used: int, conc: int,
    term: bool, cause: str,
    hasReady: bool, ready: int,
    hasWave: bool, waveId: int, bs: int, be: int, bopen: bool, items: List[str],
    live: List[Ticket], joins: int, hasFinal: bool
  }

  type Inp = { op: str, t: Ticket, out: str, cause: str, runId: int, limit: int, conc: int }

  type Res = { s: St, acc: bool, has: bool, t: Ticket }

  type Frozen = { set: bool, cause: str, used: int, hasFinal: bool, joins: int }

  var inp: Inp
  var st: St
  var acc: bool
  var effHas: bool
  var effT: Ticket
  var hist: List[Ticket]
  var fz: Frozen

  pure val noT: Ticket = { runId: 0, serial: 0, step: 0, wave: 0, item: 0 }
  pure val noInp: Inp = { op: "init", t: noT, out: "", cause: "", runId: 0, limit: 0, conc: 0 }
  pure val noFz: Frozen = { set: false, cause: "none", used: 0, hasFinal: false, joins: 0 }

  pure def tk(serial: int, step: int, wave: int, idx: int): Ticket =
    { runId: 1, serial: serial, step: step, wave: wave, item: idx }

  pure def initSt(r: int, l: int, c: int): St = {
    admitted: true, runId: r, limit: l, used: 0, conc: c,
    term: false, cause: "none",
    hasReady: true, ready: 0,
    hasWave: false, waveId: 0, bs: 0, be: 0, bopen: false, items: List("Pending", "Pending", "Pending"),
    live: List(), joins: 0, hasFinal: false
  }

  // ---------------------------------------------------------------------
  // Pure helpers
  // ---------------------------------------------------------------------

  pure def isLive(s: St, t: Ticket): bool = s.live.indices().exists(i => s.live[i] == t)

  pure def finishWith(s: St, c: str): St =
    { ...s, term: true, cause: c, hasReady: false, hasWave: false, live: List() }

  pure def noop(s: St): Res = { s: s, acc: false, has: false, t: noT }

  pure def lowestPending(s: St): int =
    range(s.bs, s.be).foldl(-1, (m, i) => if (m < 0 and s.items[i] == "Pending") i else m)

  pure def allDoneIn(items: List[str], lo: int, hi: int): bool =
    range(lo, hi).foldl(true, (a, i) => a and items[i] == "Done")

  pure def minI(a: int, b: int): int = if (a < b) a else b

  // Independent route table: step, symbolic output, concurrency.
  pure def routeKind(step: int, out: str): str =
    if (step == 0) (if (out == "green") "to1" else "to2")
    else if (step == 2) "fanout"
    else "sink"

  // ---------------------------------------------------------------------
  // Transitions
  // ---------------------------------------------------------------------

  pure def issued(s2: St, t: Ticket): Res = { s: s2, acc: true, has: true, t: t }
  pure def accepted(s2: St): Res = { s: s2, acc: true, has: false, t: noT }
  pure def stepLimit(s: St): Res = { s: finishWith(s, "step_limit"), acc: false, has: false, t: noT }

  pure def ordT(s: St): Ticket = { runId: s.runId, serial: s.used + 1, step: s.ready, wave: 0, item: 0 }
  pure def childT(s: St, idx: int): Ticket =
    { runId: s.runId, serial: s.used + 1, step: 3, wave: s.waveId, item: idx }

  // No wave: one ordinary step, funded by one unit.
  pure def issueOrdinary(s: St): Res =
    if (not(s.hasReady) or s.live.length() != 0) noop(s)
    else if (s.used <= s.limit and s.limit - s.used >= 1)
      issued({ ...s, used: s.used + 1, hasReady: false, live: s.live.append(ordT(s)) }, ordT(s))
    else stepLimit(s)

  // Open batch: the lowest pending index while capacity and budget remain.
  pure def issueChild(s: St): Res =
    if (lowestPending(s) < 0) noop(s)
    else if (s.live.length() < s.conc and s.used < s.limit)
      issued({ ...s, used: s.used + 1, items: s.items.replaceAt(lowestPending(s), "Live"),
               live: s.live.append(childT(s, lowestPending(s))) },
             childT(s, lowestPending(s)))
    else noop(s)

  // Closed batch: the whole batch must be funded before its first index issues.
  pure def openBatch(s: St): Res =
    if (s.used <= s.limit and minI(s.conc, 3 - s.bs) <= s.limit - s.used)
      issued({ ...s, used: s.used + 1, be: s.bs + minI(s.conc, 3 - s.bs), bopen: true,
               items: s.items.replaceAt(s.bs, "Live"), live: List(childT(s, s.bs)) },
             childT(s, s.bs))
    else stepLimit(s)

  pure def doIssue(s: St): Res =
    if (s.term or not(s.admitted)) noop(s)
    else if (not(s.hasWave)) issueOrdinary(s)
    else if (s.bopen) issueChild(s)
    else if (s.live.length() == 0 and s.bs < 3) openBatch(s)
    else noop(s)

  pure def doneItems(s: St, t: Ticket): List[str] = s.items.replaceAt(t.item, "Done")

  pure def successChild(s: St, t: Ticket): Res =
    if (allDoneIn(doneItems(s, t), s.bs, s.be))
      (if (s.be == 3)
        accepted({ ...s, items: doneItems(s, t), live: List(), hasReady: true, ready: 4,
                   hasWave: false, joins: s.joins + 1 })
      else
        accepted({ ...s, items: doneItems(s, t), bs: s.be, bopen: false, live: List() }))
    else
      accepted({ ...s, items: doneItems(s, t), live: s.live.select(x => x != t) })

  pure def successOrdinary(s: St, t: Ticket, out: str): Res =
    if (routeKind(t.step, out) == "sink")
      accepted({ ...finishWith(s, "succeeded"), hasFinal: true })
    else if (routeKind(t.step, out) == "to1")
      accepted({ ...s, live: List(), hasReady: true, ready: 1 })
    else if (routeKind(t.step, out) == "to2")
      accepted({ ...s, live: List(), hasReady: true, ready: 2 })
    else
      accepted({ ...s, live: List(), hasReady: false, hasWave: true, waveId: t.serial,
                 bs: 0, be: 0, bopen: false, items: List("Pending", "Pending", "Pending") })

  pure def doSuccess(s: St, t: Ticket, out: str): Res =
    if (s.term or not(isLive(s, t))) noop(s)
    else if (not(s.hasWave)) successOrdinary(s, t, out)
    else successChild(s, t)

  pure def doFail(s: St, t: Ticket, c: str): Res =
    if (s.term or not(isLive(s, t))) noop(s)
    else { s: finishWith(s, if (c == "succeeded") "failed" else c), acc: true, has: false, t: noT }

  pure def doStop(s: St, c: str): Res =
    if (s.term) noop(s)
    else { s: finishWith(s, if (c == "succeeded") "cancelled" else c), acc: true, has: false, t: noT }

  // Ticket candidates: everything ever issued (stale, duplicate, live) and one
  // single-field mutation of each live ticket, plus a fabricated index.
  pure def mutants(t: Ticket): Set[Ticket] =
    Set({ ...t, runId: t.runId + 1 }, { ...t, serial: t.serial + 1 }, { ...t, step: t.step + 1 },
        { ...t, wave: t.wave + 1 }, { ...t, item: t.item + 1 })

  pure def candidates(s: St, h: List[Ticket]): Set[Ticket] =
    h.indices().map(j => h[j]).union(s.live.foldl(Set(), (a, t) => a.union(mutants(t))))
      .union(Set({ runId: s.runId, serial: 1, step: 0, wave: 0, item: 0 }))

  pure def freeze(f: Frozen, s: St): Frozen =
    if (not(f.set) and s.term)
      { set: true, cause: s.cause, used: s.used, hasFinal: s.hasFinal, joins: s.joins }
    else f

  // ---------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------

  action commit(i: Inp, r: Res): bool = all {
    inp' = i,
    st' = r.s,
    acc' = r.acc,
    effHas' = r.has,
    effT' = r.t,
    hist' = if (r.has) hist.append(r.t) else hist,
    fz' = freeze(fz, r.s),
  }

  action initWith(r: int, l: int, c: int): bool = all {
    inp' = { ...noInp, op: "init", runId: r, limit: l, conc: c },
    st' = initSt(r, l, c),
    acc' = true,
    effHas' = false,
    effT' = noT,
    hist' = List(),
    fz' = noFz,
  }

  action init = {
    nondet r = oneOf(Set(1, 2))
    nondet l = oneOf(1.to(6))
    nondet c = oneOf(Set(1, 2))
    initWith(r, l, c)
  }

  action issue: bool = commit({ ...noInp, op: "issue" }, doIssue(st))

  action succeed(t: Ticket, o: str): bool =
    commit({ ...noInp, op: "success", t: t, out: o }, doSuccess(st, t, o))

  action failWith(t: Ticket, c: str): bool =
    commit({ ...noInp, op: "fail", t: t, cause: c }, doFail(st, t, c))

  action stopWith(c: str): bool =
    commit({ ...noInp, op: "stop", cause: c }, doStop(st, c))

  action step = any {
    issue,
    all {
      nondet t = oneOf(candidates(st, hist))
      nondet o = oneOf(Set("green", "red"))
      succeed(t, o)
    },
    all {
      nondet t = oneOf(candidates(st, hist))
      nondet c = oneOf(Set("failed", "succeeded", "cancelled", "timeout", "internal", "out_of_memory"))
      failWith(t, c)
    },
    all {
      nondet c = oneOf(Set("cancelled", "timeout", "succeeded", "internal", "out_of_memory"))
      stopWith(c)
    },
  }

  // ---------------------------------------------------------------------
  // Independent safety predicate, written from the design text
  // ---------------------------------------------------------------------

  val serialsIncrease = hist.indices().exclude(Set(0)).forall(i => hist[i].serial > hist[i - 1].serial)
  val serialsDense = hist.indices().forall(i => hist[i].serial == i + 1)
  val liveWereIssued = st.live.indices().forall(i => hist.indices().exists(j => hist[j] == st.live[i]))
  val liveItems = st.items.indices().filter(i => st.items[i] == "Live").size()

  val safe = and {
    st.used <= st.limit,
    st.limit <= 6,
    hist.length() == st.used,
    serialsIncrease,
    serialsDense,
    st.live.length() <= 2,
    st.live.length() <= st.conc,
    liveWereIssued,
    st.term implies st.live.length() == 0,
    st.joins <= 1,
    // Only a full wave of three successes enables the single join.
    st.joins == 1 implies hist.length() >= 5,
    st.hasFinal iff (st.cause == "succeeded"),
    st.hasWave implies liveItems == st.live.length(),
    // Terminal states are absorbing: nothing recorded at the first terminal
    // state ever changes.
    st.term iff fz.set,
    fz.set implies (st.cause == fz.cause and st.used == fz.used and
                    st.hasFinal == fz.hasFinal and st.joins == fz.joins),
    // A refused action never changes the issued history.
    (not(acc) and inp.op != "init") implies (not(effHas)),
  }

  // ---------------------------------------------------------------------
  // Directed runs for rare paths
  // ---------------------------------------------------------------------

  // green branch, then the sink at the exact budget of two
  run green_run =
    initWith(1, 2, 2).then(issue).then(succeed(tk(1, 0, 0, 0), "green"))
      .then(issue).then(succeed(tk(2, 1, 0, 0), "x"))
      .expect(st.term and st.cause == "succeeded" and st.used == 2 and st.hasFinal)

  // fanout width 2 over three items, children settle out of order, one join
  run fanout_two_run =
    initWith(1, 6, 2).then(issue).then(succeed(tk(1, 0, 0, 0), "red"))
      .then(issue).then(succeed(tk(2, 2, 0, 0), "x"))
      .then(issue).then(issue).then(issue)
      .expect(st.used == 4 and st.live.length() == 2 and not(acc))
      .then(succeed(tk(4, 3, 2, 1), "b"))
      .expect(st.live.length() == 1 and not(st.hasReady))
      .then(succeed(tk(3, 3, 2, 0), "a"))
      .expect(st.bs == 2 and not(st.bopen) and st.live.length() == 0)
      .then(issue).then(succeed(tk(5, 3, 2, 2), "c"))
      .expect(st.hasReady and st.ready == 4 and st.joins == 1 and not(st.hasWave))
      .then(issue).then(succeed(tk(6, 4, 0, 0), "j"))
      .expect(st.term and st.cause == "succeeded" and st.used == 6 and st.joins == 1)

  // width 1: strictly one live child, the next batch only after success
  run fanout_one_run =
    initWith(1, 6, 1).then(issue).then(succeed(tk(1, 0, 0, 0), "red"))
      .then(issue).then(succeed(tk(2, 2, 0, 0), "x"))
      .then(issue).then(issue)
      .expect(st.used == 3 and st.live.length() == 1 and not(acc))
      .then(succeed(tk(3, 3, 2, 0), "a"))
      .then(issue)
      .expect(st.used == 4 and st.be == 2 and st.items == List("Done", "Live", "Pending"))

  // budget 3 funds the source and the fanout trigger but not a batch of two
  run budget_before_batch_run =
    initWith(1, 3, 2).then(issue).then(succeed(tk(1, 0, 0, 0), "red"))
      .then(issue).then(succeed(tk(2, 2, 0, 0), "x"))
      .then(issue)
      .expect(st.term and st.cause == "step_limit" and st.used == 2 and not(effHas))
      .then(issue)
      .expect(st.term and st.used == 2 and st.cause == "step_limit")

  // wrong run, wrong serial, stale after settlement and duplicates change nothing
  run bad_ticket_run =
    initWith(1, 4, 2).then(issue)
      .then(succeed({ ...tk(1, 0, 0, 0), runId: 2 }, "green"))
      .expect(not(acc) and st.live.length() == 1 and not(st.hasReady))
      .then(succeed(tk(2, 0, 0, 0), "green"))
      .expect(not(acc) and st.live.length() == 1)
      .then(failWith(tk(1, 1, 0, 0), "failed"))
      .expect(not(acc) and not(st.term))
      .then(succeed(tk(1, 0, 0, 0), "green"))
      .expect(acc and st.ready == 1)
      .then(succeed(tk(1, 0, 0, 0), "green"))
      .expect(not(acc) and st.ready == 1 and st.live.length() == 0)

  // the first terminal decision freezes everything
  run terminal_run =
    initWith(1, 4, 2).then(issue).then(stopWith("cancelled"))
      .expect(st.term and st.cause == "cancelled" and st.live.length() == 0)
      .then(issue).then(succeed(tk(1, 0, 0, 0), "green")).then(stopWith("timeout"))
      .then(failWith(tk(1, 0, 0, 0), "failed"))
      .expect(st.term and st.cause == "cancelled" and st.used == 1 and not(acc))

  // failure of a child terminates and revokes its sibling
  run child_failure_run =
    initWith(1, 6, 2).then(issue).then(succeed(tk(1, 0, 0, 0), "red"))
      .then(issue).then(succeed(tk(2, 2, 0, 0), "x"))
      .then(issue).then(issue)
      .then(failWith(tk(4, 3, 2, 1), "failed"))
      .expect(st.term and st.cause == "failed" and st.live.length() == 0)
      .then(succeed(tk(3, 3, 2, 0), "a"))
      .expect(not(acc) and st.cause == "failed" and st.joins == 0)
}
