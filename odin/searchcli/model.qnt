// Independent finite model of one `noko search` invocation over two sources
// (0 board, 1 notes). It never reads the implementation. odin/searchcli/replay
// drives the production publish_verdict, rank_of, key and ordering procedures
// with each action and compares status, the shown key codes and the rank of the
// last row. Expected values come only from the trace.
//
// A world per source holds the committed version, the grant epoch, the grant
// perm (0 revoked, 1 grants every row, 2 active but lists nothing), the path
// and image identities, a busy writer flag and a gone flag (missing or corrupt).
// One invocation: pick the scope, capture both requested sources atomically,
// build, then publish once. Publication requires every requested source to be
// complete, active and identical to its capture, and cancellation not to have won.
// Key codes: item:1 = 1, note:1 = 2, note:2 = 3. perm 1 on the board admits
// code 1, perm 1 on the notes admits codes 2 and 3.
module model {
  type Src = { ver:int, epoch:int, perm:int, path:int, img:int, busy:bool, gone:bool }
  type State = {
    w:List[Src], req:List[bool], cap:List[Src],
    captured:bool, built:bool, cancelled:bool,
    shown:List[int], top:int, published:int
  }
  type Input = { op:str, src:int, arg:int }

  pure val s0: Src = { ver:1, epoch:1, perm:1, path:1, img:1, busy:false, gone:false }
  pure val blank: State = {
    w:List(s0, s0), req:List(true, true), cap:List(s0, s0),
    captured:false, built:false, cancelled:false,
    shown:List(), top:0, published:0
  }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, src: int, arg: int): Input = { op:op, src:src, arg:arg }
  pure def reset(s: State): State = { ...s, captured:false, built:false, cancelled:false }
  pure def keep(s: State, st: str): { s:State, st:str } = { s:{ ...s, shown:List(), top:0 }, st:st }
  pure def setw(s: State, i: int, x: Src): State = { ...s, w:s.w.replaceAt(i, x) }

  pure def anyReq(s: State, f: Src => bool): bool =
    Set(0, 1).exists(i => s.req[i] and f(s.w[i]))
  pure def moved(s: State): bool =
    Set(0, 1).exists(i => s.req[i] and s.cap[i] != s.w[i])

  // The rows a captured source contributes, in binary key order.
  pure def rows(s: State): List[int] =
    List(1, 2, 3).select(k =>
      if (k == 1) s.req[0] and s.cap[0].perm == 1
      else s.req[1] and s.cap[1].perm == 1)

  // The verdict mirrors publish_verdict: cancellation, then an inactive
  // principal on a readable source, then an unreadable source, then change.
  pure def verdict(s: State): str =
    if (s.cancelled) "Interrupted"
    else if (anyReq(s, x => not(x.gone) and x.perm == 0)) "Denied"
    else if (anyReq(s, x => x.gone)) "Source"
    else if (moved(s)) "Stale"
    else "Ok"

  pure def advance(s: State, a: Input): { s:State, st:str } =
    if (a.op == "scope")
      (if (s.captured) keep(s, "Unavailable")
       else keep({ ...s, req:if (a.arg == 0) List(true, true) else if (a.arg == 1) List(true, false) else List(false, true) }, "Ok"))
    else if (a.op == "commit") keep(setw(s, a.src, { ...s.w[a.src], ver:s.w[a.src].ver + 1 }), "Ok")
    else if (a.op == "swap") keep(setw(s, a.src, { ...s.w[a.src], path:s.w[a.src].path + 1 }), "Ok")
    else if (a.op == "replace") keep(setw(s, a.src, { ...s.w[a.src], img:s.w[a.src].img + 1 }), "Ok")
    else if (a.op == "regrant") keep(setw(s, a.src, { ...s.w[a.src], epoch:s.w[a.src].epoch + 1, perm:a.arg }), "Ok")
    else if (a.op == "busy") keep(setw(s, a.src, { ...s.w[a.src], busy:a.arg == 1 }), "Ok")
    else if (a.op == "gone") keep(setw(s, a.src, { ...s.w[a.src], gone:a.arg == 1 }), "Ok")
    else if (a.op == "cancel") keep({ ...s, cancelled:true }, "Ok")
    else if (a.op == "capture")
      (if (s.captured) keep(s, "Unavailable")
       else if (anyReq(s, x => x.busy)) keep(reset(s), "Busy")
       else if (anyReq(s, x => x.gone)) keep(reset(s), "Source")
       else if (anyReq(s, x => x.perm == 0)) keep(reset(s), "Denied")
       else keep({ ...s, cap:s.w, captured:true }, "Ok"))
    else if (a.op == "build")
      (if (not(s.captured) or s.built) keep(s, "Unavailable")
       else if (s.cancelled) keep(reset(s), "Interrupted")
       else keep({ ...s, built:true }, "Ok"))
    else if (a.op == "publish")
      (if (not(s.built)) keep(s, "Unavailable")
       else if (verdict(s) == "Ok")
         { s:{ ...reset(s), shown:rows(s), top:rows(s).length(), published:s.published + 1 }, st:"Ok" }
       else keep(reset(s), verdict(s)))
    else keep(s, "Unavailable")

  action init = all { cur' = blank, prev' = blank, inp' = mk("init", 0, 0), status' = "Ok" }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  action step = {
    nondet k = 0.to(10).oneOf()
    nondet src = 0.to(1).oneOf()
    nondet arg = 0.to(2).oneOf()
    act(
      if (k == 0) mk("scope", 0, arg)
      else if (k == 1) mk("capture", 0, 0)
      else if (k == 2) mk("build", 0, 0)
      else if (k == 3) mk("publish", 0, 0)
      else if (k == 4) mk("commit", src, 0)
      else if (k == 5) mk("swap", src, 0)
      else if (k == 6) mk("replace", src, 0)
      else if (k == 7) mk("regrant", src, arg)
      else if (k == 8) mk("busy", src, arg % 2)
      else if (k == 9) mk("gone", src, arg % 2)
      else mk("cancel", 0, 0)
    )
  }

  // Safety: a successful publication is complete, current and authorized for
  // every requested source; a refusal shows nothing; ranks are exactly 1..n.
  val safe = and {
    (inp.op == "publish" and status == "Ok") implies and {
      not(prev.cancelled),
      Set(0, 1).forall(i => prev.req[i] implies and {
        not(prev.w[i].gone), prev.w[i].perm != 0, prev.cap[i] == prev.w[i]
      })
    },
    status != "Ok" implies cur.shown == List(),
    cur.top == cur.shown.length(),
    cur.shown == List() or inp.op == "publish",
    cur.shown == List() or cur.shown == rows(prev),
    cur.published >= prev.published
  }

  // Reachability goals: each is violated exactly when the outcome can happen.
  val neverPublish = not(inp.op == "publish" and status == "Ok")
  val neverBoth = not(inp.op == "publish" and status == "Ok" and cur.shown.length() == 3)
  val neverBusy = not(status == "Busy")
  val neverDenied = not(status == "Denied")
  val neverStale = not(status == "Stale")
  val neverSource = not(status == "Source")
  val neverInterrupted = not(status == "Interrupted")

  // Named witnesses.
  action ready = init.then(act(mk("capture", 0, 0))).then(act(mk("build", 0, 0)))
  run full_publish_run = ready.then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Ok" and cur.shown == List(1, 2, 3) and cur.top == 3)
  run board_only_run = init.then(act(mk("scope", 0, 1))).then(act(mk("capture", 0, 0)))
    .then(act(mk("build", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Ok" and cur.shown == List(1) and cur.top == 1)
  run notes_only_run = init.then(act(mk("scope", 0, 2))).then(act(mk("capture", 0, 0)))
    .then(act(mk("build", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Ok" and cur.shown == List(2, 3) and cur.top == 2)
  run empty_grant_run = init.then(act(mk("regrant", 0, 2))).then(act(mk("regrant", 1, 2)))
    .then(act(mk("capture", 0, 0))).then(act(mk("build", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Ok" and cur.shown == List() and cur.top == 0)
  run busy_read_run = init.then(act(mk("busy", 1, 1))).then(act(mk("capture", 0, 0)))
    .expect(safe and status == "Busy" and not(cur.captured))
  run stale_version_run = ready.then(act(mk("commit", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Stale" and cur.shown == List())
  run replaced_image_run = ready.then(act(mk("replace", 1, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Stale" and cur.shown == List())
  run swapped_path_run = ready.then(act(mk("swap", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Stale" and cur.shown == List())
  run revoke_run = ready.then(act(mk("regrant", 1, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Denied" and cur.shown == List())
  run revoke_restore_run = ready.then(act(mk("regrant", 1, 0))).then(act(mk("regrant", 1, 1)))
    .then(act(mk("publish", 0, 0))).expect(safe and status == "Stale" and cur.shown == List())
  run cancel_run = ready.then(act(mk("cancel", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Interrupted" and cur.shown == List())
  run partial_union_run = ready.then(act(mk("gone", 1, 1))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Source" and cur.shown == List())
  run other_half_changes_run = ready.then(act(mk("commit", 1, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Stale" and cur.shown == List())
  run fresh_invocation_sees_update_run = ready.then(act(mk("commit", 0, 0))).then(act(mk("publish", 0, 0)))
    .then(act(mk("capture", 0, 0))).then(act(mk("build", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Ok" and cur.shown == List(1, 2, 3))
}
