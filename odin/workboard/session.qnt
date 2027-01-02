// Independent finite model of the session handover request for one bound task
// and one running session. It never reads the implementation. The replay in
// tests/sessionhandover/model drives the public owner on real private stores and
// compares every field of `cur` with facts read back from disk.
//
// ver counts board edits after setup. att is the current attempt number of the
// task counted from 1. bound is the attempt the session is bound to, or 0. pend
// is the ordinal of the live pending request, or 0. A held request is signed
// once and may be sent later, which covers racing writers and lost replies.
module session {
  type State = { ver:int, att:int, active:bool, cancelled:bool, bound:int, pend:int,
    why:int, nreq:int, nwd:int }
  type Held = { on:bool, ver:int, why:int, mark:int }
  type Input = { op:str, why:int, flag:str, cut:int }

  var cur: State
  var prev: State
  var held: Held
  var inp: Input
  var status: str

  pure val blank: State = { ver:0, att:1, active:true, cancelled:false, bound:0, pend:0, why:0, nreq:0, nwd:0 }
  pure val noHeld: Held = { on:false, ver:0, why:0, mark:0 }

  pure def mk(op: str, why: int, flag: str, cut: int): Input = { op:op, why:why, flag:flag, cut:cut }

  pure def live(s: State): bool = s.bound != 0 and s.bound == s.att and s.active and not(s.cancelled)

  // ---- refusal order of a request -----------------------------------------
  pure def dRequest(s: State, flag: str, signedVer: int): str =
    if (flag == "forged") "Bad_Signature"
    else if (s.bound == 0) "Unbound"
    else if (flag == "stranger") "Not_Authorized"
    else if (flag == "run") "Run_Mismatch"
    else if (signedVer != s.ver) "Stale_Version"
    else if (s.bound != s.att) "Stale_Attempt"
    else if (not(live(s))) "Inactive"
    else if (s.pend != 0) "Existing"
    else "Ok"

  pure def commit(s: State, why: int): State =
    { ...s, ver:s.ver + 1, pend:s.nreq + 1, nreq:s.nreq + 1, why:why }

  action stepTo(s: State, st: str, i: Input, h: Held): bool = all {
    cur' = s,
    prev' = cur,
    status' = st,
    inp' = i,
    held' = h,
  }

  action init = all {
    cur' = blank,
    prev' = blank,
    status' = "Ok",
    inp' = mk("init", 0, "none", 0),
    held' = noHeld,
  }

  action do_bind: bool =
    val st = if (not(cur.active)) "Inactive" else if (cur.cancelled) "Inactive"
      else if (cur.bound != 0) "Already_Bound" else "Ok"
    val s = if (st == "Ok") { ...cur, ver:cur.ver + 1, bound:cur.att } else cur
    stepTo(s, st, mk("bind", 0, "none", 0), held)

  // A held request with identical bytes is committed by this send as well.
  action do_request(why: int, flag: str): bool =
    val st = if (cur.bound == 0) "Unbound" else if (flag == "task") "Wrong_Task" else dRequest(cur, flag, cur.ver)
    val s = if (st == "Ok") commit(cur, why) else cur
    val same = st == "Ok" and flag == "none" and held.on and held.ver == cur.ver and held.why == why
    stepTo(s, st, mk("request", why, flag, 0), if (same) { ...held, mark:s.pend } else held)

  action do_hold(why: int): bool = all {
    cur.bound != 0,
    stepTo(cur, "Ok", mk("hold", why, "none", 0), { on:true, ver:cur.ver, why:why, mark:0 }),
  }

  action do_send: bool =
    val st = if (held.mark != 0) (if (cur.pend == held.mark) "Replayed" else "Stale_Version")
      else dRequest(cur, "none", held.ver)
    val s = if (st == "Ok") commit(cur, held.why) else cur
    all {
      held.on,
      stepTo(s, st, mk("send", 0, "none", 0), if (st == "Ok") { ...held, mark:s.pend } else held),
    }

  action do_withdraw: bool =
    val st = if (cur.bound == 0) "Unbound" else if (cur.pend == 0) "No_Pending" else "Ok"
    val s = if (st == "Ok") { ...cur, ver:cur.ver + 1, pend:0, why:0, nwd:cur.nwd + 1 } else cur
    stepTo(s, st, mk("withdraw", 0, "none", 0), held)

  // Publication cuts one to four keep the old image. Later cuts committed.
  action do_cut(why: int, cut: int): bool =
    val committed = cut > 4
    val s = if (committed) commit(cur, why) else cur
    val same = committed and held.on and held.ver == cur.ver and held.why == why
    all {
      live(cur),
      cur.pend == 0,
      stepTo(s, if (committed) "Indeterminate" else "IO", mk("cut", why, "none", cut),
        if (same) { ...held, mark:s.pend } else held),
    }

  action do_cancel: bool = all {
    not(cur.cancelled),
    stepTo({ ...cur, cancelled:true, pend:0, why:0 }, "Ok", mk("cancel", 0, "none", 0), held),
  }

  action do_supersede: bool = all {
    cur.att < 3,
    stepTo({ ...cur, ver:cur.ver + 1, att:cur.att + 1, active:true, pend:0, why:0 }, "Ok",
      mk("supersede", 0, "none", 0), held),
  }

  action do_deliver: bool = all {
    cur.active,
    stepTo({ ...cur, ver:cur.ver + 1, active:false, pend:0, why:0 }, "Ok", mk("deliver", 0, "none", 0), held),
  }

  action step =
    nondet w = Set(1, 2).oneOf()
    nondet f = Set("none", "forged", "stranger", "run", "task").oneOf()
    nondet c = Set(1, 2, 3, 4, 5, 6, 7).oneOf()
    any {
      do_bind,
      do_request(w, f),
      do_request(w, "none"),
      do_hold(w),
      do_send,
      do_withdraw,
      do_cut(w, c),
      do_cancel,
      do_supersede,
      do_deliver,
    }

  // ---- invariants ----------------------------------------------------------
  val singleOutstanding = cur.nreq - cur.nwd <= 1
  val pendingIsLive = cur.pend == 0 or live(cur)
  val createNeedsLive = cur.nreq == prev.nreq or (live(prev) and prev.pend == 0)
  val firstReceiptKept = prev.pend == 0 or cur.pend == 0 or (cur.pend == prev.pend and cur.why == prev.why)
  val stageHidden = status != "IO" or cur == prev
  val refusalsKeep = status == "Ok" or status == "Indeterminate" or cur == prev
  // These two do not use `live`, so a weakened `live` cannot hide them.
  val cancelledNeverCreates = not(prev.cancelled) or cur.nreq == prev.nreq
  val staleNeverCommits = inp.op != "send" or cur.nreq == prev.nreq or held.ver == prev.ver
  val safe = and {
    cancelledNeverCreates,
    staleNeverCommits,
    singleOutstanding,
    pendingIsLive,
    createNeedsLive,
    firstReceiptKept,
    stageHidden,
    refusalsKeep,
  }

  run round_run = init.then(do_request(1, "none")).then(do_bind).then(do_request(1, "none"))
    .then(do_request(2, "none")).then(do_bind)
  run replay_run = init.then(do_bind).then(do_hold(1)).then(do_send).then(do_send)
    .then(do_request(2, "none"))
  run race_run = init.then(do_bind).then(do_hold(1)).then(do_request(2, "none")).then(do_send)
  run refusal_run = init.then(do_bind).then(do_request(1, "forged")).then(do_request(1, "stranger"))
    .then(do_request(1, "run")).then(do_request(1, "task"))
  run withdraw_run = init.then(do_bind).then(do_withdraw).then(do_hold(1)).then(do_send)
    .then(do_withdraw).then(do_send).then(do_request(2, "none"))
  run cancel_run = init.then(do_bind).then(do_request(1, "none")).then(do_cancel)
    .then(do_request(1, "none")).then(do_withdraw).then(do_bind)
  run cancel_first_run = init.then(do_bind).then(do_hold(1)).then(do_cancel).then(do_send)
  run supersede_run = init.then(do_bind).then(do_request(1, "none")).then(do_supersede)
    .then(do_request(1, "none")).then(do_bind)
  run deliver_run = init.then(do_bind).then(do_hold(1)).then(do_send).then(do_deliver)
    .then(do_send).then(do_request(2, "none"))
  run crash_old_run = init.then(do_bind).then(do_cut(1, 4)).then(do_request(1, "none"))
  run crash_new_run = init.then(do_bind).then(do_hold(1)).then(do_cut(1, 5)).then(do_send)
}
