// Quint model of odin/workcontrol, the write authority of one
// `noko work serve --write-once` launch generation
// (docs/migration/noko-graphql-work-control.md).
//
// The bound grant is Accept with generation 7, store version 5, task revision 3,
// entry 1 and a deadline of 10 time units. Time is an input of every decision.
// Expiry is exclusive at equality, so now 10 is expired. Every action records
// its name and its inputs in the post-state and sets `accepted`. A refused
// action leaves every protected variable unchanged, with one exception. A
// dispatch, apply or reply that finds a live grant expired retires it. A lost
// reply is a retire after a confirmed settle and never restores a right.
//
// `safe` is written from the design text over the recorded state and does not
// call the transitions. odin/workcontrol/replay applies each recorded step to
// the production wc_* procedures and compares every observable.
//
// The guards below are exactly the text that check.py mutates for the targeted
// controls: the signature test, the revision test, the expiry test, the
// dispatch bound and the confirmation test of settle.
module workcontrol {
  var op: str
  var inGen: int
  var inAct: str
  var inVer: int
  var inRev: int
  var inEnt: int
  var inScope: bool
  var inProof: bool
  var inNow: int
  var accepted: bool
  var attempts: int
  var dispatches: int
  var applies: int
  var confirmed: int
  var replies: int
  var closed: bool
  var retired: bool

  action commit(o: str, g: int, a: str, v: int, r: int, e: int, sc: bool, pf: bool, n: int, acc: bool,
                at: int, ds: int, ap: int, cf: int, rp: int, cl: bool, rt: bool): bool = all {
    op' = o,
    inGen' = g,
    inAct' = a,
    inVer' = v,
    inRev' = r,
    inEnt' = e,
    inScope' = sc,
    inProof' = pf,
    inNow' = n,
    accepted' = acc,
    attempts' = at,
    dispatches' = ds,
    applies' = ap,
    confirmed' = cf,
    replies' = rp,
    closed' = cl,
    retired' = rt,
  }

  // A refused action: only the record of the attempt changes.
  action rej(o: str, g: int, a: str, v: int, r: int, e: int, sc: bool, pf: bool, n: int): bool =
    commit(o, g, a, v, r, e, sc, pf, n, false, attempts, dispatches, applies, confirmed, replies, closed, retired)

  // A refusal that found the live grant expired: the grant is now retired.
  action expire(o: str, g: int, a: str, v: int, r: int, e: int, sc: bool, pf: bool, n: int): bool =
    commit(o, g, a, v, r, e, sc, pf, n, false, attempts, dispatches, applies, confirmed, replies, closed, true)

  action init: bool =
    commit("init", 0, "None", 0, 0, 0, false, false, 0, true, 0, 0, 0, 0, 0, false, false)

  action reserve(g: int): bool =
    if (g == 7 and not(retired) and attempts == 0)
      commit("reserve", g, "None", 0, 0, 0, false, false, 0, true, attempts + 1, dispatches, applies, confirmed, replies, closed, retired)
    else rej("reserve", g, "None", 0, 0, 0, false, false, 0)

  // The dispatch decision: live, reserved, unspent, unexpired, fully bound.
  action dispatch(g: int, a: str, v: int, r: int, e: int, sc: bool, pf: bool, n: int): bool =
    if (g == 7 and not(retired) and n >= 10)
      expire("dispatch", g, a, v, r, e, sc, pf, n)
    else if (g == 7 and not(retired) and attempts == 1 and dispatches == 0 and a == "Accept" and v == 5 and r == 3 and e == 1 and sc and pf)
      commit("dispatch", g, a, v, r, e, sc, pf, n, true, attempts, dispatches + 1, applies, confirmed, replies, closed, retired)
    else rej("dispatch", g, a, v, r, e, sc, pf, n)

  // The recheck of time and generation before the one apply call.
  action apply(g: int, n: int): bool =
    if (g == 7 and not(retired) and n >= 10)
      expire("apply", g, "None", 0, 0, 0, false, false, n)
    else if (g == 7 and not(retired) and dispatches == 1 and applies == 0)
      commit("apply", g, "None", 0, 0, 0, false, false, n, true, attempts, dispatches, applies + 1, confirmed, replies, closed, retired)
    else rej("apply", g, "None", 0, 0, 0, false, false, n)

  // ok is a confirmed settlement. Any other end closes only.
  action settle(g: int, ok: bool): bool =
    if (g == 7 and dispatches == 1 and not(closed) and (not(ok) or applies == 1))
      commit("settle", g, "None", 0, 0, 0, false, ok, 0, true, attempts, dispatches, applies,
             if (ok) 1 else confirmed, replies, true, retired)
    else rej("settle", g, "None", 0, 0, 0, false, ok, 0)

  action reply(g: int, n: int): bool =
    if (g == 7 and not(retired) and confirmed == 1 and replies == 0 and n >= 10)
      expire("reply", g, "None", 0, 0, 0, false, false, n)
    else if (g == 7 and not(retired) and confirmed == 1 and replies == 0)
      commit("reply", g, "None", 0, 0, 0, false, false, n, true, attempts, dispatches, applies, confirmed, replies + 1, closed, retired)
    else rej("reply", g, "None", 0, 0, 0, false, false, n)

  action retire: bool =
    if (not(retired))
      commit("retire", 0, "None", 0, 0, 0, false, false, 0, true, attempts, dispatches, applies, confirmed, replies, closed, true)
    else rej("retire", 0, "None", 0, 0, 0, false, false, 0)

  action stepReserve: bool = {
    nondet g = Set(7, 8).oneOf()
    reserve(g)
  }
  action stepDispatch: bool = {
    nondet g = Set(7, 8).oneOf()
    nondet a = Set("Accept", "Reject", "Assign").oneOf()
    nondet v = Set(4, 5, 6).oneOf()
    nondet r = Set(2, 3, 4).oneOf()
    nondet e = Set(1, 2).oneOf()
    nondet sc = Set(true, false).oneOf()
    nondet pf = Set(true, false).oneOf()
    nondet n = Set(0, 9, 10, 11).oneOf()
    dispatch(g, a, v, r, e, sc, pf, n)
  }
  action stepApply: bool = {
    nondet g = Set(7, 8).oneOf()
    nondet n = Set(0, 9, 10, 11).oneOf()
    apply(g, n)
  }
  action stepSettle: bool = {
    nondet g = Set(7, 8).oneOf()
    nondet ok = Set(true, false).oneOf()
    settle(g, ok)
  }
  action stepReply: bool = {
    nondet g = Set(7, 8).oneOf()
    nondet n = Set(0, 9, 10, 11).oneOf()
    reply(g, n)
  }

  action step: bool = any {
    stepReserve,
    stepDispatch,
    stepApply,
    stepSettle,
    stepReply,
    retire,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------

  val safe = all {
    attempts >= 0 and attempts <= 1,
    dispatches <= attempts,
    applies <= dispatches,
    confirmed <= applies,
    replies <= confirmed,
    confirmed == 1 implies closed,
    closed implies dispatches == 1,
    (op == "dispatch" and accepted) implies
      (inGen == 7 and inAct == "Accept" and inVer == 5 and inRev == 3 and inEnt == 1 and inScope and inProof and inNow < 10 and dispatches == 1),
    (op == "apply" and accepted) implies (inNow < 10 and applies == 1 and dispatches == 1),
    (op == "reply" and accepted) implies (inNow < 10 and replies == 1 and confirmed == 1 and applies == 1),
    (op == "reserve" and accepted) implies (attempts == 1 and not(retired)),
    (op == "settle" and accepted and inProof) implies (confirmed == 1 and applies == 1),
    op == "init" implies (accepted and attempts == 0 and not(retired)),
  }

  // ---------------------------------------------------------------------
  // Named traces. Each is a deterministic witness for one decision.
  // ---------------------------------------------------------------------

  run success_run = init
    .then(reserve(7)).then(dispatch(7, "Accept", 5, 3, 1, true, true, 1))
    .then(apply(7, 2)).then(settle(7, true)).then(reply(7, 3))
    .expect(replies == 1 and confirmed == 1 and applies == 1 and dispatches == 1 and safe)

  run wrong_action_run = init
    .then(reserve(7))
    .then(dispatch(7, "Reject", 5, 3, 1, true, true, 1)).expect(not(accepted) and dispatches == 0)
    .then(dispatch(7, "Assign", 5, 3, 1, true, true, 1)).expect(not(accepted) and dispatches == 0 and safe)

  run stale_version_run = init
    .then(reserve(7))
    .then(dispatch(7, "Accept", 4, 3, 1, true, true, 1)).expect(not(accepted) and dispatches == 0)
    .then(dispatch(7, "Accept", 6, 3, 1, true, true, 1)).expect(not(accepted) and dispatches == 0 and safe)

  run stale_revision_run = init
    .then(reserve(7))
    .then(dispatch(7, "Accept", 5, 2, 1, true, true, 1)).expect(not(accepted) and dispatches == 0)
    .then(dispatch(7, "Accept", 5, 4, 1, true, true, 1)).expect(not(accepted) and dispatches == 0 and safe)

  run wrong_entry_run = init
    .then(reserve(7))
    .then(dispatch(7, "Accept", 5, 3, 2, true, true, 1)).expect(not(accepted) and dispatches == 0 and safe)

  run invalid_proof_run = init
    .then(reserve(7))
    .then(dispatch(7, "Accept", 5, 3, 1, true, false, 1)).expect(not(accepted) and dispatches == 0)
    .then(dispatch(7, "Accept", 5, 3, 1, true, true, 1)).expect(accepted and dispatches == 1 and safe)

  run scope_mismatch_run = init
    .then(reserve(7))
    .then(dispatch(7, "Accept", 5, 3, 1, false, true, 1)).expect(not(accepted) and dispatches == 0 and safe)

  run expiry_boundary_run = init
    .then(reserve(7))
    .then(dispatch(7, "Accept", 5, 3, 1, true, true, 10)).expect(not(accepted) and retired and dispatches == 0)
    .then(dispatch(7, "Accept", 5, 3, 1, true, true, 9)).expect(not(accepted) and dispatches == 0 and safe)

  run last_instant_run = init
    .then(reserve(7))
    .then(dispatch(7, "Accept", 5, 3, 1, true, true, 9)).expect(accepted and dispatches == 1)
    .then(apply(7, 9)).expect(accepted and applies == 1 and safe)

  run expiry_before_apply_run = init
    .then(reserve(7)).then(dispatch(7, "Accept", 5, 3, 1, true, true, 9))
    .then(apply(7, 10)).expect(not(accepted) and retired and applies == 0)
    .then(settle(7, false)).expect(accepted and closed and confirmed == 0 and safe)

  run stale_generation_run = init
    .then(reserve(8)).expect(not(accepted) and attempts == 0)
    .then(reserve(7)).then(dispatch(8, "Accept", 5, 3, 1, true, true, 1)).expect(not(accepted) and dispatches == 0 and not(retired))
    .then(dispatch(7, "Accept", 5, 3, 1, true, true, 1)).then(apply(8, 1)).expect(not(accepted) and applies == 0 and safe)

  run repeat_dispatch_run = init
    .then(reserve(7)).then(dispatch(7, "Accept", 5, 3, 1, true, true, 1))
    .then(dispatch(7, "Accept", 5, 3, 1, true, true, 1)).expect(not(accepted) and dispatches == 1)
    .then(reserve(7)).expect(not(accepted) and attempts == 1)
    .then(apply(7, 1)).then(apply(7, 1)).expect(not(accepted) and applies == 1 and safe)

  run retired_before_dispatch_run = init
    .then(reserve(7)).then(retire)
    .then(dispatch(7, "Accept", 5, 3, 1, true, true, 1)).expect(not(accepted) and dispatches == 0)
    .then(retire).expect(not(accepted) and retired and safe)

  run owner_refusal_run = init
    .then(reserve(7)).then(dispatch(7, "Accept", 5, 3, 1, true, true, 1)).then(apply(7, 1))
    .then(settle(7, false)).expect(accepted and closed and confirmed == 0)
    .then(reply(7, 2)).expect(not(accepted) and replies == 0)
    .then(settle(7, true)).expect(not(accepted) and confirmed == 0 and safe)

  run confirm_without_apply_run = init
    .then(reserve(7)).then(dispatch(7, "Accept", 5, 3, 1, true, true, 1))
    .then(settle(7, true)).expect(not(accepted) and confirmed == 0 and not(closed))
    .then(reply(7, 2)).expect(not(accepted) and replies == 0 and safe)

  run lost_confirmation_run = init
    .then(reserve(7)).then(dispatch(7, "Accept", 5, 3, 1, true, true, 1)).then(apply(7, 1))
    .then(settle(7, true)).then(retire)
    .then(reply(7, 2)).expect(not(accepted) and replies == 0 and confirmed == 1)
    .then(reserve(7)).expect(not(accepted) and attempts == 1)
    .then(dispatch(7, "Accept", 5, 3, 1, true, true, 1)).expect(not(accepted) and dispatches == 1 and safe)

  run late_success_run = init
    .then(reserve(7)).then(dispatch(7, "Accept", 5, 3, 1, true, true, 1)).then(apply(7, 1))
    .then(settle(7, true)).expect(accepted and confirmed == 1)
    .then(reply(7, 10)).expect(not(accepted) and retired and replies == 0 and safe)
}
