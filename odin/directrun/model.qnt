// Admission, caller and target verification and the single bounded invocation
// of `noko run` and `noko workflow-call`
// (docs/migration/noko-legacy-direct-run.md).
//
// Every action records its name and inputs, then the admission, phase, mode,
// bound caller and target, issue and join counts, status and verdict.
// odin/directrun/replay applies each step to the public production decisions
// from the recorded inputs alone and compares every field.
//
// Identities are small integers. `safe` is written from the design text and
// does not call the transition functions. The model says nothing about
// processes or disks.
module directrun {
  type Argv = {
    conflict: bool, unsupported: bool, missing: bool, partialGrant: bool,
    outOfRange: bool, badSnapshot: bool
  }
  type Req = {
    runRight: bool, callerLive: bool, callerMatch: bool, targetLive: bool, targetMatch: bool,
    sameAuthority: bool, distinct_ids: bool, admitted: bool, routeOk: bool,
    caller: int, target: int, maxSteps: int, elapsed: int, timeout: int, cancelled: bool
  }
  type St = {
    admission: str, mode: str, phase: str, bCaller: int, bTarget: int,
    ticket: int, issues: int, joins: int, status: str, verdict: str
  }

  var op: str
  var argv: Argv
  var mode: str
  var req: Req
  var ticketArg: int
  var executed: str
  var lateCancel: bool
  var expired: bool
  var st: St

  pure val NO_ARGV: Argv = {
    conflict: false, unsupported: false, missing: false, partialGrant: false,
    outOfRange: false, badSnapshot: false
  }
  pure val NO_REQ: Req = {
    runRight: false, callerLive: false, callerMatch: false, targetLive: false, targetMatch: false,
    sameAuthority: false, distinct_ids: false, admitted: false, routeOk: false,
    caller: 0, target: 0, maxSteps: 0, elapsed: 0, timeout: 0, cancelled: false
  }
  pure val GOOD: Req = {
    runRight: true, callerLive: true, callerMatch: true, targetLive: true, targetMatch: true,
    sameAuthority: true, distinct_ids: true, admitted: true, routeOk: true,
    caller: 1, target: 2, maxSteps: 3, elapsed: 4, timeout: 5, cancelled: false
  }
  pure val EMPTY: St = {
    admission: "none", mode: "none", phase: "absent", bCaller: 0, bTarget: 0,
    ticket: 0, issues: 0, joins: 0, status: "none", verdict: "none"
  }

  pure def admissionOf(a: Argv): str =
    if (a.conflict) "Conflict"
    else if (a.unsupported) "Unsupported"
    else if (a.missing) "Missing"
    else if (a.partialGrant) "Partial_Grant"
    else if (a.outOfRange) "Out_Of_Range"
    else if (a.badSnapshot) "Bad_Snapshot"
    else "Admit"

  pure def judge(r: Req, reserved: bool, used: int): str =
    if (not(r.runRight)) "Denied"
    else if (not(r.callerLive)) "Caller_Dead"
    else if (not(r.callerMatch)) "Caller_Stale"
    else if (not(r.targetLive)) "Target_Dead"
    else if (not(r.targetMatch)) "Target_Stale"
    else if (not(r.sameAuthority)) "Authority"
    else if (not(r.distinct_ids)) "Self_Call"
    else if (not(r.admitted)) "Not_Admitted"
    else if (not(r.routeOk)) "Route"
    else if (not(reserved)) "Unreserved"
    else if (used >= 1) "Spent"
    else if (r.maxSteps == 0) "No_Budget"
    else if (r.cancelled) "Cancelled"
    else if (r.elapsed >= r.timeout) "Expired"
    else "Issue"

  pure def admitOp(s: St, a: Argv, chosen: str): St =
    val outcome = admissionOf(a)
    { ...s, admission: outcome, mode: if (outcome == "Admit") chosen else "none", verdict: outcome }

  pure def same(s: St, r: Req): bool = s.bCaller == r.caller and s.bTarget == r.target

  pure def reserveOp(s: St, r: Req, ticket: int): St =
    if (s.phase != "absent" or ticket == 0) { ...s, verdict: "Refused" }
    else { ...s, phase: "reserved", bCaller: r.caller, bTarget: r.target, ticket: ticket, verdict: "Reserved" }

  pure def issueOp(s: St, r: Req): St =
    val v = judge(r, s.phase != "absent" and same(s, r), s.issues)
    if (v != "Issue") { ...s, verdict: v }
    else if (s.phase != "reserved") { ...s, verdict: "Spent" }
    else { ...s, phase: "issued", issues: s.issues + 1, verdict: "Issue" }

  pure def joinOp(s: St, ticket: int): St =
    if (s.phase != "issued" or ticket != s.ticket) { ...s, verdict: "Refused" }
    else { ...s, phase: "joined", joins: s.joins + 1, verdict: "Joined" }

  pure def finalStatus(result: str, cancelled: bool, late: bool): str =
    if (cancelled or result == "cancelled") "cancelled"
    else if (late or result == "timed_out") "timed_out"
    else if (result == "completed") "completed"
    else "failed"

  pure def settleOp(s: St, r: Req, ticket: int, result: str, cancelled: bool, late: bool): St =
    if (ticket != s.ticket or not(same(s, r))) { ...s, verdict: "Refused" }
    else if (s.phase != "joined" and not(s.phase == "reserved" and (cancelled or late))) { ...s, verdict: "Refused" }
    else { ...s, phase: "terminal", status: finalStatus(result, cancelled, late), verdict: "Settled" }

  action init = all {
    op' = "init", argv' = NO_ARGV, mode' = "none", req' = NO_REQ, ticketArg' = 0, executed' = "none",
    lateCancel' = false, expired' = false, st' = EMPTY
  }

  action admitArgv(a: Argv, chosen: str): bool = all {
    op' = "admit", argv' = a, mode' = chosen, req' = NO_REQ, ticketArg' = 0, executed' = "none",
    lateCancel' = false, expired' = false, st' = admitOp(st, a, chosen)
  }
  action reserveCall(r: Req, ticket: int): bool = all {
    op' = "reserve", argv' = NO_ARGV, mode' = "none", req' = r, ticketArg' = ticket, executed' = "none",
    lateCancel' = false, expired' = false, st' = reserveOp(st, r, ticket)
  }
  action issueCall(r: Req): bool = all {
    op' = "issue", argv' = NO_ARGV, mode' = "none", req' = r, ticketArg' = 0, executed' = "none",
    lateCancel' = false, expired' = false, st' = issueOp(st, r)
  }
  action joinCall(ticket: int): bool = all {
    op' = "join", argv' = NO_ARGV, mode' = "none", req' = NO_REQ, ticketArg' = ticket, executed' = "none",
    lateCancel' = false, expired' = false, st' = joinOp(st, ticket)
  }
  action settleCall(r: Req, ticket: int, result: str, cancelled: bool, late: bool): bool = all {
    op' = "settle", argv' = NO_ARGV, mode' = "none", req' = r, ticketArg' = ticket, executed' = result,
    lateCancel' = cancelled, expired' = late, st' = settleOp(st, r, ticket, result, cancelled, late)
  }
  // Reading a settled receipt back keeps every durable fact.
  action readbackReceipt = all {
    op' = "readback", argv' = NO_ARGV, mode' = "none", req' = NO_REQ, ticketArg' = 0, executed' = "none",
    lateCancel' = false, expired' = false, st' = { ...st, verdict: "Read" }
  }

  action step = {
    nondet fault = oneOf(Set("none", "right", "callerLive", "callerMatch", "targetLive", "targetMatch",
                             "authority", "self", "admitted", "route", "budget", "cancel", "deadline", "other"))
    nondet defect = oneOf(Set("none", "conflict", "unsupported", "missing", "grant", "range", "snapshot"))
    nondet chosen = oneOf(Set("standalone", "catalog", "call"))
    nondet ticket = oneOf(Set(0, 7, 8))
    nondet result = oneOf(Set("completed", "failed", "cancelled", "timed_out"))
    nondet cancelled = oneOf(Set(false, true))
    nondet late = oneOf(Set(false, true))
    val r = if (fault == "right") { ...GOOD, runRight: false }
      else if (fault == "callerLive") { ...GOOD, callerLive: false }
      else if (fault == "callerMatch") { ...GOOD, callerMatch: false }
      else if (fault == "targetLive") { ...GOOD, targetLive: false }
      else if (fault == "targetMatch") { ...GOOD, targetMatch: false }
      else if (fault == "authority") { ...GOOD, sameAuthority: false }
      else if (fault == "self") { ...GOOD, distinct_ids: false }
      else if (fault == "admitted") { ...GOOD, admitted: false }
      else if (fault == "route") { ...GOOD, routeOk: false }
      else if (fault == "budget") { ...GOOD, maxSteps: 0 }
      else if (fault == "cancel") { ...GOOD, cancelled: true }
      else if (fault == "deadline") { ...GOOD, elapsed: 5 }
      else if (fault == "other") { ...GOOD, target: 3 }
      else GOOD
    val a = if (defect == "conflict") { ...NO_ARGV, conflict: true, unsupported: true }
      else if (defect == "unsupported") { ...NO_ARGV, unsupported: true }
      else if (defect == "missing") { ...NO_ARGV, missing: true }
      else if (defect == "grant") { ...NO_ARGV, partialGrant: true }
      else if (defect == "range") { ...NO_ARGV, outOfRange: true }
      else if (defect == "snapshot") { ...NO_ARGV, badSnapshot: true }
      else NO_ARGV
    any {
      admitArgv(a, chosen),
      reserveCall(r, ticket),
      issueCall(r),
      joinCall(ticket),
      settleCall(r, ticket, result, cancelled, late),
      readbackReceipt,
    }
  }

  val safe = and {
    st.issues <= 1,
    st.joins <= st.issues,
    st.status == "completed" implies st.issues == 1 and st.joins == 1,
    st.phase == "terminal" iff st.status != "none",
    st.mode != "none" implies st.admission == "Admit",
    st.verdict == "Issue" implies req.callerLive and req.callerMatch and req.targetMatch
      and req.sameAuthority and req.distinct_ids and req.routeOk and req.elapsed < req.timeout
      and not(req.cancelled),
    (op == "settle" and st.verdict == "Settled" and lateCancel) implies st.status == "cancelled",
  }

  run standalone_run = init
    .then(admitArgv(NO_ARGV, "standalone"))
    .expect(st.mode == "standalone")

  run catalog_run = init
    .then(admitArgv(NO_ARGV, "catalog"))
    .expect(st.mode == "catalog")

  run success_run = init
    .then(admitArgv(NO_ARGV, "call"))
    .then(reserveCall(GOOD, 7))
    .then(issueCall(GOOD))
    .then(joinCall(7))
    .then(settleCall(GOOD, 7, "completed", false, false))
    .expect(st.status == "completed" and st.issues == 1)
    .then(readbackReceipt)
    .expect(st.status == "completed")

  run unsupported_run = init
    .then(admitArgv({ ...NO_ARGV, unsupported: true }, "call"))
    .expect(st.admission == "Unsupported" and st.mode == "none")

  run grant_run = init
    .then(reserveCall(GOOD, 7))
    .then(issueCall({ ...GOOD, routeOk: false }))
    .expect(st.verdict == "Route" and st.issues == 0)

  run caller_run = init
    .then(reserveCall(GOOD, 7))
    .then(issueCall({ ...GOOD, callerLive: false }))
    .expect(st.verdict == "Caller_Dead" and st.issues == 0)

  run stale_run = init
    .then(reserveCall(GOOD, 7))
    .then(issueCall({ ...GOOD, targetMatch: false }))
    .expect(st.verdict == "Target_Stale" and st.issues == 0)

  run authority_run = init
    .then(reserveCall(GOOD, 7))
    .then(issueCall({ ...GOOD, sameAuthority: false }))
    .expect(st.verdict == "Authority")

  run self_run = init
    .then(reserveCall(GOOD, 7))
    .then(issueCall({ ...GOOD, distinct_ids: false }))
    .expect(st.verdict == "Self_Call")

  run reuse_run = init
    .then(reserveCall(GOOD, 7))
    .then(issueCall(GOOD))
    .then(issueCall(GOOD))
    .expect(st.verdict == "Spent" and st.issues == 1)
    .then(reserveCall(GOOD, 8))
    .expect(st.verdict == "Refused")

  run cancel_run = init
    .then(reserveCall(GOOD, 7))
    .then(issueCall(GOOD))
    .then(joinCall(7))
    .then(settleCall(GOOD, 7, "completed", true, false))
    .expect(st.status == "cancelled")

  run expiry_run = init
    .then(reserveCall(GOOD, 7))
    .then(issueCall({ ...GOOD, elapsed: 5 }))
    .expect(st.verdict == "Expired" and st.issues == 0)
    .then(settleCall(GOOD, 7, "failed", false, true))
    .expect(st.status == "timed_out" and st.joins == 0)
}
