// Quint model of odin/controlsession, the write authority of one
// `noko workflow serve --control` launch generation
// (docs/migration/noko-graphql-control.md).
//
// The bound operation is Resume with generation 7 and checked revision 12. Every
// action records its name and its inputs in the post-state and sets `accepted`.
// A refused action leaves every protected variable unchanged. A competing write
// by another process is an owner-exact input of false. A lost delivery is a
// retire after settle, which must never restore a right. Stop, expiry and
// release are all `retire`.
//
// `safe` is written from the design text over the recorded state and does not
// call the transitions. odin/controlsession/replay applies each recorded step to
// the production cs_* procedures and compares every observable.
//
// The guards below are exactly the text that check.py mutates for the targeted
// controls: the revision test of admit, the retirement test of admit, the
// dispatch bound and the reservation bound.
module controlsession {
  var op: str
  var inGen: int
  var inOp: str
  var inRev: int
  var inOk: bool
  var accepted: bool
  var reserved: int
  var dispatches: int
  var admissions: int
  var settlements: int
  var replies: int
  var closed: bool
  var retired: bool

  action commit(o: str, g: int, p: str, r: int, ok: bool, acc: bool,
                rv: int, ds: int, ad: int, se: int, rp: int, cl: bool, rt: bool): bool = all {
    op' = o,
    inGen' = g,
    inOp' = p,
    inRev' = r,
    inOk' = ok,
    accepted' = acc,
    reserved' = rv,
    dispatches' = ds,
    admissions' = ad,
    settlements' = se,
    replies' = rp,
    closed' = cl,
    retired' = rt,
  }

  // A refused action: only the record of the attempt changes.
  action rej(o: str, g: int, p: str, r: int, ok: bool): bool =
    commit(o, g, p, r, ok, false, reserved, dispatches, admissions, settlements, replies, closed, retired)

  action init: bool =
    commit("init", 0, "None", 0, false, true, 0, 0, 0, 0, 0, false, false)

  action reserve(g: int): bool =
    if (g == 7 and not(retired) and reserved == 0)
      commit("reserve", g, "None", 0, false, true, reserved + 1, dispatches, admissions, settlements, replies, closed, retired)
    else rej("reserve", g, "None", 0, false)

  action dispatch(g: int): bool =
    if (g == 7 and not(retired) and reserved == 1 and dispatches == 0)
      commit("dispatch", g, "None", 0, false, true, reserved, dispatches + 1, admissions, settlements, replies, closed, retired)
    else rej("dispatch", g, "None", 0, false)

  // Owner admission: live generation, bound scope, bound revision, exact owner.
  action admit(g: int, p: str, r: int, ok: bool): bool =
    if (g == 7 and p == "Resume" and r == 12 and ok and not(retired) and dispatches == 1 and admissions == 0)
      commit("admit", g, p, r, ok, true, reserved, dispatches, admissions + 1, settlements, replies, closed, retired)
    else rej("admit", g, p, r, ok)

  // ok is a confirmed settlement. A refusal before admission closes only.
  action settle(g: int, ok: bool): bool =
    if (g == 7 and dispatches == 1 and not(closed) and (not(ok) or admissions == 1))
      commit("settle", g, "None", 0, ok, true, reserved, dispatches, admissions,
             if (ok) 1 else settlements, replies, true, retired)
    else rej("settle", g, "None", 0, ok)

  action reply(g: int): bool =
    if (g == 7 and not(retired) and settlements == 1 and replies == 0)
      commit("reply", g, "None", 0, false, true, reserved, dispatches, admissions, settlements, replies + 1, closed, retired)
    else rej("reply", g, "None", 0, false)

  action retire: bool =
    if (not(retired))
      commit("retire", 0, "None", 0, false, true, reserved, dispatches, admissions, settlements, replies, closed, true)
    else rej("retire", 0, "None", 0, false)

  action stepReserve: bool = {
    nondet g = Set(7, 8).oneOf()
    reserve(g)
  }
  action stepDispatch: bool = {
    nondet g = Set(7, 8).oneOf()
    dispatch(g)
  }
  action stepAdmit: bool = {
    nondet g = Set(7, 8).oneOf()
    nondet p = Set("Resume", "Cancel", "Continue").oneOf()
    nondet r = Set(11, 12, 13).oneOf()
    nondet ok = Set(true, false).oneOf()
    admit(g, p, r, ok)
  }
  action stepSettle: bool = {
    nondet g = Set(7, 8).oneOf()
    nondet ok = Set(true, false).oneOf()
    settle(g, ok)
  }
  action stepReply: bool = {
    nondet g = Set(7, 8).oneOf()
    reply(g)
  }

  action step: bool = any {
    stepReserve,
    stepDispatch,
    stepAdmit,
    stepSettle,
    stepReply,
    retire,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------

  val safe = all {
    reserved >= 0 and reserved <= 1,
    dispatches <= reserved,
    admissions <= dispatches,
    settlements <= admissions,
    replies <= settlements,
    settlements == 1 implies closed,
    closed implies dispatches == 1,
    (op == "admit" and accepted) implies
      (inGen == 7 and inOp == "Resume" and inRev == 12 and inOk and not(retired) and admissions == 1),
    (op == "reply" and accepted) implies (not(retired) and replies == 1 and settlements == 1),
    (op == "dispatch" and accepted) implies (dispatches == 1 and reserved == 1),
    (op == "reserve" and accepted) implies (reserved == 1 and not(retired)),
    op == "init" implies (accepted and reserved == 0 and not(retired)),
  }

  // ---------------------------------------------------------------------
  // Named traces
  // ---------------------------------------------------------------------

  run success_run = init
    .then(reserve(7)).then(dispatch(7)).then(admit(7, "Resume", 12, true))
    .then(settle(7, true)).then(reply(7))
    .expect(replies == 1 and settlements == 1 and admissions == 1 and safe)

  run wrong_scope_run = init
    .then(reserve(7)).then(dispatch(7))
    .then(admit(7, "Cancel", 12, true)).expect(not(accepted) and admissions == 0)
    .then(admit(7, "Continue", 12, true)).expect(not(accepted) and admissions == 0)
    .then(settle(7, true)).expect(not(accepted) and settlements == 0)
    .then(settle(7, false)).expect(accepted and closed and settlements == 0 and safe)
    .then(reply(7)).expect(not(accepted) and replies == 0)

  run stale_revision_run = init
    .then(reserve(7)).then(dispatch(7))
    .then(admit(7, "Resume", 11, true)).expect(not(accepted) and admissions == 0)
    .then(admit(7, "Resume", 13, true)).expect(not(accepted) and admissions == 0 and safe)

  run competing_write_run = init
    .then(reserve(7)).then(dispatch(7))
    .then(admit(7, "Resume", 12, false)).expect(not(accepted) and admissions == 0)
    .then(settle(7, false)).expect(closed and settlements == 0 and safe)

  run wrong_generation_run = init
    .then(reserve(8)).expect(not(accepted) and reserved == 0)
    .then(reserve(7)).then(dispatch(8)).expect(not(accepted) and dispatches == 0)
    .then(dispatch(7)).then(admit(8, "Resume", 12, true)).expect(not(accepted) and admissions == 0 and safe)

  run duplicate_dispatch_run = init
    .then(reserve(7)).then(dispatch(7))
    .then(dispatch(7)).expect(not(accepted) and dispatches == 1)
    .then(reserve(7)).expect(not(accepted) and reserved == 1 and safe)

  run retired_before_admit_run = init
    .then(reserve(7)).then(dispatch(7)).then(retire)
    .then(admit(7, "Resume", 12, true)).expect(not(accepted) and admissions == 0)
    .then(retire).expect(not(accepted) and retired and safe)

  run late_success_run = init
    .then(reserve(7)).then(dispatch(7)).then(admit(7, "Resume", 12, true))
    .then(retire).then(settle(7, true)).expect(accepted and settlements == 1 and safe)
    .then(reply(7)).expect(not(accepted) and replies == 0 and safe)

  run lost_delivery_no_rearm_run = init
    .then(reserve(7)).then(dispatch(7)).then(admit(7, "Resume", 12, true))
    .then(settle(7, true)).then(reply(7)).then(retire)
    .then(reserve(7)).expect(not(accepted) and reserved == 1)
    .then(dispatch(7)).expect(not(accepted) and dispatches == 1)
    .then(reply(7)).expect(not(accepted) and replies == 1 and safe)
}
