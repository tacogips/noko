// Quint model of the rerun decision of odin/controlsession/rerun.odin, the
// write authority of one `noko workflow serve --rerun` launch generation
// (docs/migration/noko-graphql-rerun.md).
//
// The authorized tuple is parent 7, child 8, revision 12, step "review" and a
// fixed grant. The requested and the observed tuple are each either exact ("ok")
// or deviate in exactly one named field: "parent", "child", "rev", "step" or
// "grant". The three owner facts are plain booleans. Every action records its
// name and its inputs in the post-state and sets `accepted`. A refused action
// leaves every protected variable unchanged.
//
// `safe` is written from the design text over the recorded state and does not
// call the transitions. odin/controlsession/replay_rerun applies each recorded
// step to the production cs_rerun_* procedures and compares every observable.
//
// The guard text of `admit` is exactly what rerun_check.py mutates for the
// targeted controls: each binding ignored, a second admission, and a reply on
// an uncertain settlement.
module rerun {
  var op: str
  var inGen: int
  var inRq: str
  var inOb: str
  var inSrc: bool
  var inFree: bool
  var inLive: bool
  var inOk: bool
  var accepted: bool
  var reserved: int
  var dispatches: int
  var admissions: int
  var settlements: int
  var replies: int
  var closed: bool
  var retired: bool

  action commit(o: str, g: int, rq: str, ob: str, sr: bool, fr: bool, lv: bool, ok: bool, acc: bool,
                rv: int, ds: int, ad: int, se: int, rp: int, cl: bool, rt: bool): bool = all {
    op' = o,
    inGen' = g,
    inRq' = rq,
    inOb' = ob,
    inSrc' = sr,
    inFree' = fr,
    inLive' = lv,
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
  action rej(o: str, g: int, rq: str, ob: str, sr: bool, fr: bool, lv: bool, ok: bool): bool =
    commit(o, g, rq, ob, sr, fr, lv, ok, false, reserved, dispatches, admissions, settlements, replies, closed, retired)

  action init: bool =
    commit("init", 0, "ok", "ok", false, false, false, false, true, 0, 0, 0, 0, 0, false, false)

  action reserve(g: int): bool =
    if (g == 7 and not(retired) and reserved == 0)
      commit("reserve", g, "ok", "ok", false, false, false, false, true, reserved + 1, dispatches, admissions, settlements, replies, closed, retired)
    else rej("reserve", g, "ok", "ok", false, false, false, false)

  action dispatch(g: int): bool =
    if (g == 7 and not(retired) and reserved == 1 and dispatches == 0)
      commit("dispatch", g, "ok", "ok", false, false, false, false, true, reserved, dispatches + 1, admissions, settlements, replies, closed, retired)
    else rej("dispatch", g, "ok", "ok", false, false, false, false)

  // Owner admission: live generation, three equal tuples, bound revision, all facts.
  action admit(g: int, rq: str, ob: str, sr: bool, fr: bool, lv: bool): bool =
    if (g == 7 and rq == "ok" and ob == "ok" and sr and fr and lv and not(retired) and dispatches == 1 and admissions == 0)
      commit("admit", g, rq, ob, sr, fr, lv, false, true, reserved, dispatches, admissions + 1, settlements, replies, closed, retired)
    else rej("admit", g, rq, ob, sr, fr, lv, false)

  // ok is a confirmed settlement. A refusal or an ambiguous end closes only.
  action settle(g: int, ok: bool): bool =
    if (g == 7 and dispatches == 1 and not(closed) and (not(ok) or admissions == 1))
      commit("settle", g, "ok", "ok", false, false, false, ok, true, reserved, dispatches, admissions,
             if (ok) 1 else settlements, replies, true, retired)
    else rej("settle", g, "ok", "ok", false, false, false, ok)

  action reply(g: int): bool =
    if (g == 7 and not(retired) and settlements == 1 and replies == 0)
      commit("reply", g, "ok", "ok", false, false, false, false, true, reserved, dispatches, admissions, settlements, replies + 1, closed, retired)
    else rej("reply", g, "ok", "ok", false, false, false, false)

  action retire: bool =
    if (not(retired))
      commit("retire", 0, "ok", "ok", false, false, false, false, true, reserved, dispatches, admissions, settlements, replies, closed, true)
    else rej("retire", 0, "ok", "ok", false, false, false, false)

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
    nondet rq = Set("ok", "parent", "child", "rev", "step", "grant").oneOf()
    nondet ob = Set("ok", "parent", "child", "rev", "step", "grant").oneOf()
    nondet sr = Set(true, false).oneOf()
    nondet fr = Set(true, false).oneOf()
    nondet lv = Set(true, false).oneOf()
    admit(g, rq, ob, sr, fr, lv)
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
      (inGen == 7 and inRq == "ok" and inOb == "ok" and inSrc and inFree and inLive and not(retired) and admissions == 1),
    (op == "reply" and accepted) implies (not(retired) and replies == 1 and settlements == 1),
    (op == "dispatch" and accepted) implies (dispatches == 1 and reserved == 1),
    (op == "reserve" and accepted) implies (reserved == 1 and not(retired)),
    op == "init" implies (accepted and reserved == 0 and not(retired)),
  }

  // ---------------------------------------------------------------------
  // Named traces: the deterministic witnesses
  // ---------------------------------------------------------------------

  run success_run = init
    .then(reserve(7)).then(dispatch(7)).then(admit(7, "ok", "ok", true, true, true))
    .then(settle(7, true)).then(reply(7))
    .expect(replies == 1 and settlements == 1 and admissions == 1 and safe)

  run foreign_parent_run = init
    .then(reserve(7)).then(dispatch(7))
    .then(admit(7, "parent", "ok", true, true, true)).expect(not(accepted) and admissions == 0)
    .then(admit(7, "ok", "parent", true, true, true)).expect(not(accepted) and admissions == 0 and safe)

  run wrong_entry_run = init
    .then(reserve(7)).then(dispatch(7))
    .then(admit(7, "step", "ok", true, true, true)).expect(not(accepted) and admissions == 0)
    .then(admit(7, "ok", "step", true, true, true)).expect(not(accepted) and admissions == 0 and safe)

  run stale_revision_run = init
    .then(reserve(7)).then(dispatch(7))
    .then(admit(7, "rev", "ok", true, true, true)).expect(not(accepted) and admissions == 0)
    .then(admit(7, "ok", "rev", true, true, true)).expect(not(accepted) and admissions == 0 and safe)

  run grant_mismatch_run = init
    .then(reserve(7)).then(dispatch(7))
    .then(admit(7, "ok", "grant", true, true, true)).expect(not(accepted) and admissions == 0)
    .then(admit(7, "grant", "ok", true, true, true)).expect(not(accepted) and admissions == 0)
    .then(admit(7, "child", "ok", true, true, true)).expect(not(accepted) and admissions == 0 and safe)

  run unverified_source_run = init
    .then(reserve(7)).then(dispatch(7))
    .then(admit(7, "ok", "ok", false, true, true)).expect(not(accepted) and admissions == 0)
    .then(admit(7, "ok", "ok", true, false, true)).expect(not(accepted) and admissions == 0)
    .then(admit(7, "ok", "ok", true, true, false)).expect(not(accepted) and admissions == 0 and safe)

  run duplicate_run = init
    .then(reserve(7)).then(dispatch(7)).then(admit(7, "ok", "ok", true, true, true))
    .then(admit(7, "ok", "ok", true, true, true)).expect(not(accepted) and admissions == 1)
    .then(dispatch(7)).expect(not(accepted) and dispatches == 1)
    .then(reserve(7)).expect(not(accepted) and reserved == 1 and safe)

  run retirement_run = init
    .then(reserve(7)).then(dispatch(7)).then(retire)
    .then(admit(7, "ok", "ok", true, true, true)).expect(not(accepted) and admissions == 0)
    .then(retire).expect(not(accepted) and retired and safe)

  run ambiguous_commit_run = init
    .then(reserve(7)).then(dispatch(7)).then(admit(7, "ok", "ok", true, true, true))
    .then(settle(7, false)).expect(accepted and closed and settlements == 0)
    .then(reply(7)).expect(not(accepted) and replies == 0)
    .then(settle(7, true)).expect(not(accepted) and settlements == 0)
    .then(reserve(7)).expect(not(accepted) and reserved == 1 and safe)

  run failed_reopen_run = init
    .then(reserve(7)).then(dispatch(7)).then(admit(7, "ok", "ok", true, true, true))
    .then(retire).then(settle(7, false)).expect(accepted and closed and settlements == 0)
    .then(reply(7)).expect(not(accepted) and replies == 0)
    .then(admit(7, "ok", "ok", true, true, true)).expect(not(accepted) and admissions == 1 and safe)

  run late_success_run = init
    .then(reserve(7)).then(dispatch(7)).then(admit(7, "ok", "ok", true, true, true))
    .then(retire).then(settle(7, true)).expect(accepted and settlements == 1 and safe)
    .then(reply(7)).expect(not(accepted) and replies == 0 and safe)
}
