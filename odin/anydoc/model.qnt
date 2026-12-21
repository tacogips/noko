// Independent finite model of the ordered Anydoc batch. It never reads the
// implementation. odin/anydoc/replay drives production `advance` from init with each
// trace input and compares every field of the state, the previous state and the effect.
//
// Zero to three items. Cancellation is sampled only by Poll, which the host issues
// before the first item and between items. A Busy item always finishes and commits
// once, in order. Completion beats a later cancel; a failure under Stop ends the batch;
// terminal phases absorb every event.
module model {
  type St = { phase: str, policy: str, total: int, completed: int, succeeded: int, failed: int }
  type Inp = { kind: str, cancel: bool, policy: str, total: int }

  var st: St
  var prev: St
  var inp: Inp
  var eff: str

  pure def fresh(policy: str, total: int): St =
    { phase: "Idle", policy: policy, total: total, completed: 0, succeeded: 0, failed: 0 }

  pure def isTerminal(s: St): bool =
    s.phase == "Done" or s.phase == "Stopped" or s.phase == "Cancelled"

  pure def adv(s: St, kind: str, cancel: bool): { s: St, e: str } =
    if (isTerminal(s)) { s: s, e: "None" }
    else if (s.phase == "Idle") {
      if (kind != "Poll") { s: s, e: "None" }
      else if (s.completed >= s.total) { s: { ...s, phase: "Done" }, e: "Finished" }
      else if (cancel) { s: { ...s, phase: "Cancelled" }, e: "Finished" }
      else { s: { ...s, phase: "Busy" }, e: "Start_Item" }
    } else {
      if (kind == "Poll") { s: s, e: "None" }
      else {
        val n = if (kind == "Commit_Ok")
                  { ...s, completed: s.completed + 1, succeeded: s.succeeded + 1 }
                else
                  { ...s, completed: s.completed + 1, failed: s.failed + 1 }
        if (kind == "Commit_Failed" and s.policy == "Stop") { s: { ...n, phase: "Stopped" }, e: "Finished" }
        else if (n.completed >= n.total) { s: { ...n, phase: "Done" }, e: "Finished" }
        else { s: { ...n, phase: "Idle" }, e: "Committed" }
      }
    }

  action initWith(policy: str, total: int): bool = all {
    st' = fresh(policy, total),
    prev' = fresh(policy, total),
    inp' = { kind: "Init", cancel: false, policy: policy, total: total },
    eff' = "None"
  }

  action init: bool = {
    nondet p = Set("Stop", "Continue").oneOf()
    nondet n = Set(0, 1, 2, 3).oneOf()
    initWith(p, n)
  }

  action act(kind: str, cancel: bool): bool = {
    val r = adv(st, kind, cancel)
    all {
      prev' = st,
      st' = r.s,
      eff' = r.e,
      inp' = { kind: kind, cancel: cancel, policy: st.policy, total: st.total }
    }
  }

  action step: bool = {
    nondet kind = Set("Poll", "Commit_Ok", "Commit_Failed").oneOf()
    nondet c = Set(true, false).oneOf()
    act(kind, c)
  }

  // ---- invariants -------------------------------------------------------------

  val countsAdd = st.succeeded + st.failed == st.completed
  val inRange = st.completed >= 0 and st.completed <= st.total
  val busyHasWork = st.phase == "Busy" implies st.completed < st.total
  val doneIsComplete = st.phase == "Done" implies st.completed == st.total
  val cancelLeavesSuffix = st.phase == "Cancelled" implies st.completed < st.total
  val stopOnlyUnderStop = st.phase == "Stopped" implies (st.policy == "Stop" and st.failed >= 1)
  val stopHaltsAtFirstError = (st.policy == "Stop" and st.failed >= 1) implies (st.phase == "Stopped" and st.failed == 1)
  val continueNeverStops = st.policy == "Continue" implies st.phase != "Stopped"
  val absorbing = isTerminal(prev) implies st == prev
  val monotone = st.completed >= prev.completed and st.failed >= prev.failed and st.succeeded >= prev.succeeded
  val oneStep = st.completed <= prev.completed + 1
  val safe = countsAdd and inRange and busyHasWork and doneIsComplete and cancelLeavesSuffix and
    stopOnlyUnderStop and stopHaltsAtFirstError and continueNeverStops and absorbing and monotone and oneStep

  // Deliberately false: Quint must find real counterexamples to these.
  val neverCancelled = st.phase != "Cancelled"
  val neverStopped = st.phase != "Stopped"
  val failuresNeverCommit = st.failed == 0

  // ---- reachable scenarios --------------------------------------------------------

  run stop_run = initWith("Stop", 3).then(act("Poll", false)).then(act("Commit_Failed", false))
    .expect(safe and st.phase == "Stopped" and st.completed == 1 and st.failed == 1 and eff == "Finished")
  run stop_after_ok_run = initWith("Stop", 3).then(act("Poll", false)).then(act("Commit_Ok", false))
    .then(act("Poll", false)).then(act("Commit_Failed", false))
    .expect(safe and st.phase == "Stopped" and st.completed == 2 and st.succeeded == 1)
  run continue_run = initWith("Continue", 3).then(act("Poll", false)).then(act("Commit_Failed", false))
    .then(act("Poll", false)).then(act("Commit_Ok", false)).then(act("Poll", false)).then(act("Commit_Ok", false))
    .expect(safe and st.phase == "Done" and st.completed == 3 and st.failed == 1 and st.succeeded == 2 and eff == "Finished")
  run continue_all_fail_run = initWith("Continue", 2).then(act("Poll", false)).then(act("Commit_Failed", false))
    .then(act("Poll", false)).then(act("Commit_Failed", false))
    .expect(safe and st.phase == "Done" and st.failed == 2)
  run cancel_before_run = initWith("Continue", 2).then(act("Poll", true))
    .expect(safe and st.phase == "Cancelled" and st.completed == 0 and eff == "Finished")
  run cancel_before_stop_run = initWith("Stop", 3).then(act("Poll", true))
    .expect(safe and st.phase == "Cancelled" and st.completed == 0)
  run cancel_after_progress_run = initWith("Continue", 3).then(act("Poll", false)).then(act("Commit_Ok", false))
    .then(act("Poll", true))
    .expect(safe and st.phase == "Cancelled" and st.completed == 1 and st.succeeded == 1)
  run cancel_after_failure_run = initWith("Continue", 3).then(act("Poll", false)).then(act("Commit_Failed", false))
    .then(act("Poll", true))
    .expect(safe and st.phase == "Cancelled" and st.completed == 1 and st.failed == 1)
  run complete_beats_cancel_run = initWith("Continue", 1).then(act("Poll", false)).then(act("Commit_Ok", false))
    .then(act("Poll", true))
    .expect(safe and st.phase == "Done" and st.completed == 1 and eff == "None")
  run cancel_while_busy_ignored_run = initWith("Continue", 2).then(act("Poll", false)).then(act("Poll", true))
    .expect(safe and st.phase == "Busy" and eff == "None" and st.completed == 0)
  run terminal_absorbs_run = initWith("Stop", 2).then(act("Poll", false)).then(act("Commit_Failed", false))
    .then(act("Poll", true)).then(act("Commit_Ok", false)).then(act("Poll", false))
    .expect(safe and st.phase == "Stopped" and st.completed == 1 and eff == "None")
  run commit_without_item_run = initWith("Continue", 2).then(act("Commit_Ok", false))
    .expect(safe and st.phase == "Idle" and st.completed == 0 and eff == "None")
  run empty_run = initWith("Stop", 0).then(act("Poll", true))
    .expect(safe and st.phase == "Done" and st.completed == 0 and eff == "Finished")
  run single_run = initWith("Stop", 1).then(act("Poll", false)).then(act("Commit_Ok", false))
    .expect(safe and st.phase == "Done" and st.succeeded == 1)
  run last_failure_under_stop_run = initWith("Stop", 1).then(act("Poll", false)).then(act("Commit_Failed", false))
    .expect(safe and st.phase == "Stopped" and st.completed == 1)
}
