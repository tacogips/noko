// Independent finite model of one `noko document` invocation: admission, the host
// dispatch decision and the ordered batch. It never reads the implementation.
// odin/documentcli/replay drives production resolve, execute (with a counting host) and
// anydoc `advance` from init with each trace input and compares the state, the previous
// state and the effect field by field.
//
// Phases: Start -> (Admit) -> Refused | Admitted -> (Open) -> Root_Failed | Idle, then
// the Anydoc batch phases Idle, Busy, Done, Stopped, Cancelled. A path may be touched only
// by Open, after Admit. Refused and Root_Failed are terminal and absorb every event.
// Table validity is checked on malformed table copies by the catalog package test.
module model {
  type St = {
    phase: str, policy: str, total: int, completed: int, succeeded: int, failed: int,
    op: str, scenario: str, root: str, refusal: str, opens: int, runs: int
  }
  type Inp = { kind: str, cancel: bool, op: str, scenario: str, root: str, policy: str, total: int }

  var st: St
  var prev: St
  var inp: Inp
  var eff: str

  // Whole-invocation admission outcome by scenario; "none" admits.
  pure def refusalOf(sc: str): str =
    if (sc == "ok") "none"
    else if (sc == "id") "unknown_id"
    else if (sc == "version") "unsupported_version"
    else if (sc == "tags") "tag_mismatch"
    else if (sc == "platform") "platform_unavailable"
    else if (sc == "scope") "scope_mismatch"
    else if (sc == "grant") "no_grant"
    else if (sc == "unknown") "unknown_field"
    else if (sc == "duplicate") "duplicate_field"
    else if (sc == "override") "override"
    else if (sc == "wrong_op") "wrong_operation"
    else if (sc == "value") "bad_value"
    else if (sc == "length") "batch_length"
    else if (sc == "count") "rejected:bad_count"
    else if (sc == "name") "rejected:bad_name"
    else if (sc == "dup_name") "rejected:duplicate_name"
    else if (sc == "directory") "bad_directory"
    else "usage"

  pure def rootOf(r: str): str =
    if (r == "ok") "none"
    else if (r == "open") "root:open"
    else if (r == "alias" or r == "child_alias") "root:alias"
    else if (r == "not_local") "root:not_local"
    else if (r == "acl" or r == "child_acl") "root:acl"
    else "root:indeterminate"

  pure def fresh(op: str, sc: str, root: str, policy: str, total: int): St =
    { phase: "Start", policy: policy, total: total, completed: 0, succeeded: 0, failed: 0,
      op: op, scenario: sc, root: root, refusal: "none", opens: 0, runs: 0 }

  pure def isTerminal(s: St): bool =
    s.phase == "Done" or s.phase == "Stopped" or s.phase == "Cancelled" or
    s.phase == "Refused" or s.phase == "Root_Failed"

  pure def batch(s: St, kind: str, cancel: bool): { s: St, e: str } =
    if (isTerminal(s) or s.phase == "Start" or s.phase == "Admitted") { s: s, e: "None" }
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

  pure def adv(s: St, kind: str, cancel: bool): { s: St, e: str } =
    if (kind == "Admit") {
      if (s.phase != "Start") { s: s, e: "None" }
      else if (refusalOf(s.scenario) != "none") { s: { ...s, phase: "Refused", refusal: refusalOf(s.scenario) }, e: "Refuse" }
      else { s: { ...s, phase: "Admitted" }, e: "Admitted" }
    } else if (kind == "Open") {
      if (s.phase != "Admitted") { s: s, e: "None" }
      else if (rootOf(s.root) != "none") { s: { ...s, phase: "Root_Failed", refusal: rootOf(s.root), opens: 1 }, e: "Root_Failed" }
      else { s: { ...s, phase: "Idle", opens: 1, runs: 1 }, e: "Dispatch" }
    } else batch(s, kind, cancel)

  action initWith(op: str, sc: str, root: str, policy: str, total: int): bool = all {
    st' = fresh(op, sc, root, policy, total),
    prev' = fresh(op, sc, root, policy, total),
    inp' = { kind: "Init", cancel: false, op: op, scenario: sc, root: root, policy: policy, total: total },
    eff' = "None"
  }

  action init: bool = {
    nondet op = Set("Detect", "Convert").oneOf()
    nondet sc0 = Set("ok", "id", "version", "tags", "platform", "scope", "grant", "unknown", "duplicate",
                     "override", "wrong_op", "value", "length", "count", "name", "dup_name", "directory", "usage").oneOf()
    nondet root = Set("ok", "open", "alias", "not_local", "acl", "indeterminate", "child_alias", "child_acl").oneOf()
    nondet p = Set("Stop", "Continue").oneOf()
    nondet n = Set(1, 2, 3).oneOf()
    // The wrong-operation field exists only on the detect route.
    val sc = if (sc0 == "wrong_op" and op == "Convert") "ok" else sc0
    initWith(op, sc, root, p, n)
  }

  action act(kind: str, cancel: bool): bool = {
    val r = adv(st, kind, cancel)
    all {
      prev' = st,
      st' = r.s,
      eff' = r.e,
      inp' = { kind: kind, cancel: cancel, op: st.op, scenario: st.scenario, root: st.root, policy: st.policy, total: st.total }
    }
  }

  action step: bool = {
    nondet kind = Set("Admit", "Open", "Poll", "Commit_Ok", "Commit_Failed").oneOf()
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
  val monotone = st.completed >= prev.completed and st.failed >= prev.failed and st.succeeded >= prev.succeeded and
    st.opens >= prev.opens and st.runs >= prev.runs
  val oneStep = st.completed <= prev.completed + 1

  // Nothing touches a path before admission, and a refused call never does.
  val noTouchBeforeOpen = (st.phase == "Start" or st.phase == "Refused" or st.phase == "Admitted") implies (st.opens == 0 and st.runs == 0)
  val refusedIsFinal = st.phase == "Refused" implies (st.refusal != "none" and st.refusal == refusalOf(st.scenario) and st.completed == 0)
  // Exactly one dispatch, only after a successful open; a root failure never dispatches.
  val dispatchOnce = st.runs <= 1 and st.runs <= st.opens and st.opens <= 1
  val rootFailureNeverRuns = st.phase == "Root_Failed" implies (st.runs == 0 and st.opens == 1 and st.refusal == rootOf(st.root))
  val runningWasDispatched = (st.phase == "Idle" or st.phase == "Busy" or st.phase == "Done" or st.phase == "Stopped" or st.phase == "Cancelled") implies
    (st.runs == 1 and st.opens == 1 and st.refusal == "none" and refusalOf(st.scenario) == "none" and rootOf(st.root) == "none")
  val safe = countsAdd and inRange and busyHasWork and doneIsComplete and cancelLeavesSuffix and
    stopOnlyUnderStop and stopHaltsAtFirstError and continueNeverStops and absorbing and monotone and oneStep and
    noTouchBeforeOpen and refusedIsFinal and dispatchOnce and rootFailureNeverRuns and runningWasDispatched

  // Deliberately false: Quint must find real counterexamples to these.
  val neverRefused = st.phase != "Refused"
  val neverRootFailed = st.phase != "Root_Failed"
  val neverCancelled = st.phase != "Cancelled"
  val neverDispatched = st.runs == 0

  // ---- reachable scenarios --------------------------------------------------------

  // One refusal witness per class, on both routes where the route matters.
  run refuse_id_run = initWith("Convert", "id", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "unknown_id" and st.opens == 0 and eff == "Refuse")
  run refuse_version_run = initWith("Detect", "version", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "unsupported_version" and st.opens == 0)
  run refuse_tags_run = initWith("Convert", "tags", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "tag_mismatch")
  run refuse_platform_run = initWith("Detect", "platform", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "platform_unavailable")
  run refuse_scope_run = initWith("Convert", "scope", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "scope_mismatch")
  run refuse_grant_run = initWith("Convert", "grant", "ok", "Stop", 2).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "no_grant" and st.opens == 0)
  run refuse_grant_detect_run = initWith("Detect", "grant", "ok", "Continue", 2).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "no_grant")
  run refuse_unknown_run = initWith("Convert", "unknown", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "unknown_field")
  run refuse_duplicate_run = initWith("Convert", "duplicate", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "duplicate_field")
  run refuse_override_run = initWith("Detect", "override", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "override")
  run refuse_wrong_op_run = initWith("Detect", "wrong_op", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "wrong_operation")
  run refuse_value_run = initWith("Convert", "value", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "bad_value")
  run refuse_length_run = initWith("Convert", "length", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "batch_length")
  run refuse_count_run = initWith("Detect", "count", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "rejected:bad_count")
  run refuse_name_run = initWith("Convert", "name", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "rejected:bad_name")
  run refuse_dup_name_run = initWith("Convert", "dup_name", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "rejected:duplicate_name")
  run refuse_directory_run = initWith("Convert", "directory", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "bad_directory")
  run refuse_usage_run = initWith("Convert", "usage", "ok", "Stop", 1).then(act("Admit", false))
    .expect(safe and st.phase == "Refused" and st.refusal == "usage")
  // A refused call cannot be opened or run afterwards.
  run refused_absorbs_run = initWith("Convert", "grant", "ok", "Continue", 2).then(act("Admit", false))
    .then(act("Open", false)).then(act("Poll", false)).then(act("Commit_Ok", false))
    .expect(safe and st.phase == "Refused" and st.opens == 0 and st.runs == 0 and eff == "None")
  // A path event before admission is ignored.
  run open_before_admit_run = initWith("Convert", "ok", "ok", "Continue", 2).then(act("Open", false))
    .expect(safe and st.phase == "Start" and st.opens == 0 and eff == "None")
  run poll_before_admit_run = initWith("Detect", "ok", "ok", "Stop", 2).then(act("Poll", false))
    .expect(safe and st.phase == "Start" and st.runs == 0 and eff == "None")
  // Root failures: one open, never a dispatch.
  run root_open_run = initWith("Convert", "ok", "open", "Stop", 1).then(act("Admit", false)).then(act("Open", false))
    .expect(safe and st.phase == "Root_Failed" and st.refusal == "root:open" and st.opens == 1 and st.runs == 0)
  run root_alias_run = initWith("Detect", "ok", "alias", "Stop", 1).then(act("Admit", false)).then(act("Open", false))
    .expect(safe and st.phase == "Root_Failed" and st.refusal == "root:alias")
  run root_not_local_run = initWith("Convert", "ok", "not_local", "Stop", 1).then(act("Admit", false)).then(act("Open", false))
    .expect(safe and st.phase == "Root_Failed" and st.refusal == "root:not_local")
  run root_acl_run = initWith("Convert", "ok", "acl", "Stop", 1).then(act("Admit", false)).then(act("Open", false))
    .expect(safe and st.phase == "Root_Failed" and st.refusal == "root:acl")
  run root_indeterminate_run = initWith("Convert", "ok", "indeterminate", "Stop", 1).then(act("Admit", false)).then(act("Open", false))
    .expect(safe and st.phase == "Root_Failed" and st.refusal == "root:indeterminate")
  run child_alias_run = initWith("Convert", "ok", "child_alias", "Stop", 2).then(act("Admit", false)).then(act("Open", false))
    .expect(safe and st.phase == "Root_Failed" and st.refusal == "root:alias" and st.runs == 0)
  run child_acl_run = initWith("Detect", "ok", "child_acl", "Continue", 2).then(act("Admit", false)).then(act("Open", false))
    .expect(safe and st.phase == "Root_Failed" and st.refusal == "root:acl")
  run root_failed_absorbs_run = initWith("Convert", "ok", "alias", "Continue", 2).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Commit_Ok", false))
    .expect(safe and st.phase == "Root_Failed" and st.runs == 0 and eff == "None")
  // Admitted, opened once, one dispatch, ordered batch.
  run stop_run = initWith("Convert", "ok", "ok", "Stop", 3).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Commit_Failed", false))
    .expect(safe and st.phase == "Stopped" and st.completed == 1 and st.failed == 1 and st.runs == 1 and eff == "Finished")
  run stop_after_ok_run = initWith("Detect", "ok", "ok", "Stop", 3).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Commit_Ok", false)).then(act("Poll", false)).then(act("Commit_Failed", false))
    .expect(safe and st.phase == "Stopped" and st.completed == 2 and st.succeeded == 1)
  run continue_run = initWith("Convert", "ok", "ok", "Continue", 3).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Commit_Failed", false)).then(act("Poll", false)).then(act("Commit_Ok", false))
    .then(act("Poll", false)).then(act("Commit_Ok", false))
    .expect(safe and st.phase == "Done" and st.completed == 3 and st.failed == 1 and st.succeeded == 2 and eff == "Finished")
  run single_run = initWith("Detect", "ok", "ok", "Stop", 1).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Commit_Ok", false))
    .expect(safe and st.phase == "Done" and st.succeeded == 1 and st.runs == 1)
  run cancel_before_run = initWith("Convert", "ok", "ok", "Continue", 2).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", true))
    .expect(safe and st.phase == "Cancelled" and st.completed == 0 and st.runs == 1 and eff == "Finished")
  run cancel_after_progress_run = initWith("Detect", "ok", "ok", "Continue", 3).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Commit_Ok", false)).then(act("Poll", true))
    .expect(safe and st.phase == "Cancelled" and st.completed == 1 and st.succeeded == 1)
  run cancel_after_failure_run = initWith("Convert", "ok", "ok", "Continue", 3).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Commit_Failed", false)).then(act("Poll", true))
    .expect(safe and st.phase == "Cancelled" and st.completed == 1 and st.failed == 1)
  run complete_beats_cancel_run = initWith("Convert", "ok", "ok", "Continue", 1).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Commit_Ok", false)).then(act("Poll", true))
    .expect(safe and st.phase == "Done" and st.completed == 1 and eff == "None")
  run cancel_while_busy_ignored_run = initWith("Convert", "ok", "ok", "Continue", 2).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Poll", true))
    .expect(safe and st.phase == "Busy" and eff == "None" and st.completed == 0)
  run terminal_absorbs_run = initWith("Convert", "ok", "ok", "Stop", 2).then(act("Admit", false)).then(act("Open", false))
    .then(act("Poll", false)).then(act("Commit_Failed", false)).then(act("Poll", true)).then(act("Commit_Ok", false))
    .then(act("Open", false)).then(act("Admit", false))
    .expect(safe and st.phase == "Stopped" and st.completed == 1 and st.opens == 1 and st.runs == 1 and eff == "None")
  run second_open_ignored_run = initWith("Detect", "ok", "ok", "Continue", 2).then(act("Admit", false)).then(act("Open", false))
    .then(act("Open", false))
    .expect(safe and st.phase == "Idle" and st.opens == 1 and st.runs == 1 and eff == "None")
}
