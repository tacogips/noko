// One catalog step call from selection to receipt and reuse
// (docs/migration/noko-catalog-single-step.md).
//
// Every action records its name and inputs, then the phase, the bound identity,
// the selected ordinal, issue and join counts, the receipt status and the
// verdict. odin/callstep/replay applies each step to the public production
// decisions from the recorded inputs alone and compares every field.
//
// Identities are small integers. `safe` is written from the design text and
// does not call the transition functions. The model says nothing about
// processes or disks.
module callstep {
  type Req = {
    runRight: bool, admitted: bool, live: bool, sourceMatch: bool, routeOk: bool,
    unique: bool, selected: int, candidate: int,
    seq: int, inst: int, route: int,
    maxSteps: int, elapsed: int, timeout: int, cancelled: bool
  }
  type St = {
    phase: str, bSeq: int, bInst: int, bRoute: int, ordinal: int,
    ticket: int, issues: int, joins: int, status: str, verdict: str
  }

  var op: str
  var req: Req
  var ticketArg: int
  var executed: str
  var lateCancel: bool
  var expired: bool
  var st: St

  pure val NO_REQ: Req = {
    runRight: false, admitted: false, live: false, sourceMatch: false, routeOk: false,
    unique: false, selected: 0, candidate: 0, seq: 0, inst: 0, route: 0,
    maxSteps: 0, elapsed: 0, timeout: 0, cancelled: false
  }
  pure val GOOD: Req = {
    runRight: true, admitted: true, live: true, sourceMatch: true, routeOk: true,
    unique: true, selected: 2, candidate: 2, seq: 1, inst: 1, route: 1,
    maxSteps: 3, elapsed: 4, timeout: 5, cancelled: false
  }
  pure val EMPTY: St = {
    phase: "absent", bSeq: 0, bInst: 0, bRoute: 0, ordinal: 0,
    ticket: 0, issues: 0, joins: 0, status: "none", verdict: "none"
  }

  pure def same(s: St, r: Req): bool =
    s.bSeq == r.seq and s.bInst == r.inst and s.bRoute == r.route and s.ordinal == r.selected

  pure def judge(r: Req, reserved: bool, used: int): str =
    if (not(r.runRight)) "Denied"
    else if (not(r.admitted)) "Not_Admitted"
    else if (not(r.live) or not(r.sourceMatch)) "Stale"
    else if (not(r.routeOk)) "Route"
    else if (not(r.unique) or r.selected != r.candidate) "Entry"
    else if (not(reserved)) "Unreserved"
    else if (used >= 1) "Spent"
    else if (r.maxSteps == 0) "No_Budget"
    else if (r.cancelled) "Cancelled"
    else if (r.elapsed >= r.timeout) "Expired"
    else "Issue"

  pure def reserveOp(s: St, r: Req, ticket: int): St =
    if (s.phase != "absent" or ticket == 0) { ...s, verdict: "Refused" }
    else { ...s, phase: "reserved", bSeq: r.seq, bInst: r.inst, bRoute: r.route,
           ordinal: r.selected, ticket: ticket, verdict: "Reserved" }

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
    op' = "init", req' = NO_REQ, ticketArg' = 0, executed' = "none",
    lateCancel' = false, expired' = false, st' = EMPTY
  }

  action reserveStep(r: Req, ticket: int): bool = all {
    op' = "reserve", req' = r, ticketArg' = ticket, executed' = "none",
    lateCancel' = false, expired' = false, st' = reserveOp(st, r, ticket)
  }
  action issueCall(r: Req): bool = all {
    op' = "issue", req' = r, ticketArg' = 0, executed' = "none",
    lateCancel' = false, expired' = false, st' = issueOp(st, r)
  }
  action joinCall(ticket: int): bool = all {
    op' = "join", req' = NO_REQ, ticketArg' = ticket, executed' = "none",
    lateCancel' = false, expired' = false, st' = joinOp(st, ticket)
  }
  action settleCall(r: Req, ticket: int, result: str, cancelled: bool, late: bool): bool = all {
    op' = "settle", req' = r, ticketArg' = ticket, executed' = result,
    lateCancel' = cancelled, expired' = late, st' = settleOp(st, r, ticket, result, cancelled, late)
  }
  // Closing and reopening the store keeps every durable fact.
  action reopenStore = all {
    op' = "reopen", req' = NO_REQ, ticketArg' = 0, executed' = "none",
    lateCancel' = false, expired' = false, st' = { ...st, verdict: "Reopened" }
  }

  action step = {
    nondet fault = oneOf(Set("none", "right", "admitted", "live", "source", "route",
                             "unique", "entry", "budget", "cancel", "deadline", "seq", "inst", "kind"))
    nondet ticket = oneOf(Set(0, 7, 8))
    nondet result = oneOf(Set("completed", "failed", "cancelled", "timed_out"))
    nondet cancelled = oneOf(Set(false, true))
    nondet late = oneOf(Set(false, true))
    val r =if (fault == "right") { ...GOOD, runRight: false }
      else if (fault == "admitted") { ...GOOD, admitted: false }
      else if (fault == "live") { ...GOOD, live: false }
      else if (fault == "source") { ...GOOD, sourceMatch: false }
      else if (fault == "route") { ...GOOD, routeOk: false }
      else if (fault == "unique") { ...GOOD, unique: false }
      else if (fault == "entry") { ...GOOD, candidate: 0 }
      else if (fault == "budget") { ...GOOD, maxSteps: 0 }
      else if (fault == "cancel") { ...GOOD, cancelled: true }
      else if (fault == "deadline") { ...GOOD, elapsed: 5 }
      else if (fault == "seq") { ...GOOD, seq: 2 }
      else if (fault == "inst") { ...GOOD, inst: 2 }
      else if (fault == "kind") { ...GOOD, route: 2 }
      else GOOD
    any {
      reserveStep(r, ticket),
      issueCall(r),
      joinCall(ticket),
      settleCall(r, ticket, result, cancelled, late),
      reopenStore,
    }
  }

  val safe = and {
    st.issues <= 1,
    st.joins <= st.issues,
    st.issues == 1 implies st.phase != "absent" and st.phase != "reserved",
    st.status == "completed" implies st.issues == 1 and st.joins == 1,
    st.phase == "terminal" iff st.status != "none",
    st.verdict == "Issue" implies req.selected == req.candidate and req.elapsed < req.timeout
      and not(req.cancelled) and req.routeOk and req.inst == st.bInst and req.route == st.bRoute,
    (op == "settle" and st.verdict == "Settled" and lateCancel) implies st.status == "cancelled",
  }

  run success_run = init
    .then(reserveStep(GOOD, 7))
    .then(issueCall(GOOD))
    .then(joinCall(7))
    .then(settleCall(GOOD, 7, "completed", false, false))
    .expect(st.status == "completed" and st.issues == 1)
    .then(reopenStore)
    .then(reserveStep(GOOD, 8))
    .expect(st.verdict == "Refused")

  run refusal_run = init
    .then(issueCall(GOOD))
    .expect(st.verdict == "Unreserved")
    .then(reserveStep(GOOD, 7))
    .then(issueCall({ ...GOOD, routeOk: false }))
    .expect(st.verdict == "Route" and st.issues == 0)
    .then(issueCall({ ...GOOD, candidate: 0 }))
    .expect(st.verdict == "Entry")
    .then(issueCall({ ...GOOD, elapsed: 5 }))
    .expect(st.verdict == "Expired" and st.issues == 0)

  run stale_run = init
    .then(reserveStep(GOOD, 7))
    .then(issueCall({ ...GOOD, inst: 2 }))
    .expect(st.verdict == "Unreserved")
    .then(issueCall({ ...GOOD, sourceMatch: false }))
    .expect(st.verdict == "Stale")

  run reuse_run = init
    .then(reserveStep(GOOD, 7))
    .then(issueCall(GOOD))
    .then(issueCall(GOOD))
    .expect(st.verdict == "Spent" and st.issues == 1)
    .then(joinCall(7))
    .then(settleCall({ ...GOOD, route: 2 }, 7, "completed", false, false))
    .expect(st.verdict == "Refused")

  run cancel_run = init
    .then(reserveStep(GOOD, 7))
    .then(issueCall(GOOD))
    .then(joinCall(7))
    .then(settleCall(GOOD, 7, "completed", true, false))
    .expect(st.status == "cancelled")
    .then(settleCall(GOOD, 7, "completed", false, false))
    .expect(st.verdict == "Refused" and st.status == "cancelled")

  run expiry_run = init
    .then(reserveStep(GOOD, 7))
    .then(issueCall({ ...GOOD, cancelled: true }))
    .expect(st.verdict == "Cancelled" and st.issues == 0)
    .then(settleCall(GOOD, 7, "failed", false, true))
    .expect(st.status == "timed_out" and st.joins == 0)
}
