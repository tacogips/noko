// Independent finite model of publication and return in odin/retrieval.
// It never reads the implementation. odin/retrieval/replay drives the real
// production lifecycle procedures with each action and compares status,
// visible task identifiers and the watermark.
//
// world is what the host would report right now: authority incarnation
// (1 or 2), board version, grant epoch and grant perm. perm 0 is a revoked
// principal, 1 grants task 1, 2 is an active grant that lists nothing. Two
// build slots hold competing attempts; only the newest, uninterrupted,
// complete attempt whose generation still equals the world may publish.
// Failure never changes the watermark or the live index.
module model {
  type Gen = { inc:int, ver:int, epoch:int, perm:int }
  type Build = { used:bool, attempt:int, gen:Gen, complete:bool }
  type State = {
    world:Gen, attempt:int, intr:bool, pend:List[Build],
    pub:bool, mark:Gen, live:List[int], shown:List[int]
  }
  type Input = { op:str, slot:int, arg:int }

  pure val g0: Gen = { inc:1, ver:0, epoch:1, perm:1 }
  pure val nobuild: Build = { used:false, attempt:0, gen:g0, complete:false }
  pure val blank: State = {
    world:g0, attempt:0, intr:false, pend:List(nobuild, nobuild),
    pub:false, mark:g0, live:List(), shown:List()
  }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, slot: int, arg: int): Input = { op:op, slot:slot, arg:arg }
  pure def visible(g: Gen): List[int] = if (g.perm == 1) List(1) else List()
  pure def clear(s: State, slot: int): State = { ...s, pend:s.pend.replaceAt(slot, nobuild) }
  pure def keep(s: State, st: str): { s:State, st:str } = { s:{ ...s, shown:List() }, st:st }

  // The verdict mirrors publish_verdict: interruption, supersession, then generation.
  pure def advance(s: State, a: Input): { s:State, st:str } =
    if (a.op == "commit") keep({ ...s, world:{ ...s.world, ver:s.world.ver + 1 } }, "Ok")
    else if (a.op == "regrant") keep({ ...s, world:{ ...s.world, epoch:s.world.epoch + 1, perm:a.arg } }, "Ok")
    else if (a.op == "authority") keep({ ...s, world:{ ...s.world, inc:a.arg } }, "Ok")
    else if (a.op == "interrupt") keep({ ...s, intr:true }, "Ok")
    else if (a.op == "begin")
      (if (s.world.perm == 0) keep({ ...s, attempt:s.attempt + 1, intr:false }, "Denied")
       else keep({ ...s, attempt:s.attempt + 1, intr:false,
                   pend:s.pend.replaceAt(a.slot, { used:true, attempt:s.attempt + 1, gen:s.world, complete:false }) }, "Ok"))
    else if (a.op == "finish")
      keep({ ...s, pend:s.pend.replaceAt(a.slot, { ...s.pend[a.slot], complete:true }) }, "Ok")
    else if (a.op == "publish")
      (if (s.world.perm == 0) keep(clear(s, a.slot), "Denied")
       else if (s.intr or not(s.pend[a.slot].complete)) keep(clear(s, a.slot), "Interrupted")
       else if (s.pend[a.slot].attempt != s.attempt) keep(clear(s, a.slot), "Stale")
       else if (s.pend[a.slot].gen != s.world) keep(clear(s, a.slot), "Stale")
       else keep({ ...clear(s, a.slot), pub:true, mark:s.world, live:visible(s.world) }, "Ok"))
    else if (a.op == "search")
      (if (not(s.pub)) keep(s, "Unavailable")
       else if (s.world.perm == 0) keep(s, "Denied")
       else if (s.mark != s.world) keep(s, "Stale")
       else { s:{ ...s, shown:s.live }, st:"Ok" })
    else keep(s, "Unavailable")

  action init = all { cur' = blank, prev' = blank, inp' = mk("init", 0, 0), status' = "Ok" }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  action step = {
    nondet k = 0.to(9).oneOf()
    nondet slot = 0.to(1).oneOf()
    nondet arg = 0.to(2).oneOf()
    all {
      k == 5 implies cur.pend[slot].used,
      k == 6 implies cur.pend[slot].used,
      act(
        if (k == 0) mk("commit", 0, 0)
        else if (k == 1) mk("regrant", 0, arg)
        else if (k == 2) mk("authority", 0, 1 + arg % 2)
        else if (k == 3) mk("interrupt", 0, 0)
        else if (k == 4) mk("begin", slot, 0)
        else if (k == 5) mk("finish", slot, 0)
        else if (k == 6) mk("publish", slot, 0)
        else mk("search", 0, 0)
      )
    }
  }

  // Safety: a returned view equals the world, interrupted or superseded builds
  // never become the watermark and a revoked principal is never shown anything.
  val safe = and {
    cur.shown.length() == 0 or and { cur.pub, cur.mark == cur.world, cur.world.perm == 1 },
    status == "Ok" or cur.pub == prev.pub,
    status == "Ok" or cur.mark == prev.mark,
    status == "Ok" or cur.live == prev.live,
    (inp.op == "publish" and status == "Ok") implies and { not(prev.intr), cur.mark == prev.world },
    cur.live.length() <= 1,
    cur.pub implies cur.live == visible(cur.mark)
  }

  // Reachability goals: each is violated exactly when the named outcome can
  // happen, so the gate requires `quint run --invariant` to find a violation.
  val neverPublish = not(inp.op == "publish" and status == "Ok")
  val neverReturn = not(inp.op == "search" and status == "Ok" and cur.shown.length() > 0)
  val neverRevoked = not(status == "Denied")
  val neverInterrupted = not(inp.op == "publish" and status == "Interrupted")
  val neverStale = not(status == "Stale")

  // Named witnesses: reachable publish, return, revoke, interrupt and stale.
  action first = init.then(act(mk("begin", 0, 0))).then(act(mk("finish", 0, 0)))
  run publish_return_run = first.then(act(mk("publish", 0, 0))).expect(safe and status == "Ok" and cur.pub)
    .then(act(mk("search", 0, 0))).expect(safe and status == "Ok" and cur.shown == List(1))
  run stale_publish_run = first.then(act(mk("commit", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Stale" and not(cur.pub))
  run stale_return_run = first.then(act(mk("publish", 0, 0))).then(act(mk("commit", 0, 0)))
    .then(act(mk("search", 0, 0))).expect(safe and status == "Stale" and cur.shown == List())
  run grant_change_run = first.then(act(mk("regrant", 0, 2))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Stale" and not(cur.pub))
  run revoke_return_run = first.then(act(mk("publish", 0, 0))).then(act(mk("regrant", 0, 0)))
    .then(act(mk("search", 0, 0))).expect(safe and status == "Denied" and cur.shown == List())
  run revoke_restore_run = first.then(act(mk("publish", 0, 0))).then(act(mk("regrant", 0, 0)))
    .then(act(mk("regrant", 0, 1))).then(act(mk("search", 0, 0)))
    .expect(safe and status == "Stale" and cur.shown == List())
  run interrupt_run = first.then(act(mk("interrupt", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Interrupted" and not(cur.pub))
  run superseded_run = first.then(act(mk("begin", 1, 0))).then(act(mk("finish", 1, 0)))
    .then(act(mk("publish", 0, 0))).expect(safe and status == "Stale" and not(cur.pub))
    .then(act(mk("publish", 1, 0))).expect(safe and status == "Ok" and cur.pub)
  run authority_run = first.then(act(mk("publish", 0, 0))).then(act(mk("authority", 0, 2)))
    .then(act(mk("search", 0, 0))).expect(safe and status == "Stale")
  run empty_grant_run = init.then(act(mk("regrant", 0, 2))).then(act(mk("begin", 0, 0)))
    .then(act(mk("finish", 0, 0))).then(act(mk("publish", 0, 0))).then(act(mk("search", 0, 0)))
    .expect(safe and status == "Ok" and cur.live == List() and cur.shown == List())
  run failure_keeps_watermark_run = first.then(act(mk("publish", 0, 0))).then(act(mk("commit", 0, 0)))
    .then(act(mk("begin", 1, 0))).then(act(mk("finish", 1, 0))).then(act(mk("interrupt", 0, 0)))
    .then(act(mk("publish", 1, 0)))
    .expect(safe and status == "Interrupted" and cur.mark == prev.mark and cur.live == List(1))
}
