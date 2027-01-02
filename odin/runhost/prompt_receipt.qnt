// The paired prompt history of one sole agent ticket as the typed host shows it.
// kind 0 is a provider refusal, kind 1 a local overflow. tight seals L=2 and
// C=3, otherwise L=4 and C=6. The seed and the agent reservation use two steps.
// Slot: 1 reserved, 2 dispatched, 3 rejected, 4 closed. Phase: 0 none,
// 1 parked, 2 retried. Terminal: 0 live, 1 succeeded, 2 failed, 5 cancelled.
// engine counts distinct committed engine images. sent marks a successor
// dispatch. fenced is a reopened handle without a committed repair. moved marks
// a changed selected journal digest. stored, sealed and keyed are production
// checks that must always hold. The named engine image has the viewed byte size
// and digest, the journal seal holds the viewed digest and both attempts carry
// the full reserved key. forge rewrites one receipt link and rehashes the frame
// and seal around it.
module prompt_receipt {
  type State = {
    kind:int, tight:int, rev:int, slot:int, phase:int, attempt:int, parent:int,
    successor:int, terminal:int, launches:int, charged:int, limit:int, engine:int,
    started:int, fenced:int, sent:int, blocked:int, moved:int, stored:int,
    sealed:int, keyed:int
  }
  type Input = { op:str, attempt:int, kind:int, tight:int }
  type Outcome = { s:State, status:str }
  var cur: State
  var inp: Input
  var status: str

  pure def base(kind:int, tight:int): State = {
    kind:kind, tight:tight, rev:5, slot:1, phase:0, attempt:2, parent:0, successor:0,
    terminal:0, launches:0, charged:0, limit:(if (tight == 1) 2 else 4), engine:1,
    started:0, fenced:0, sent:0, blocked:0, moved:0, stored:1, sealed:1, keyed:1
  }
  pure def seal(s:State): State = {
    ...s, blocked:(if (s.fenced == 1 and s.phase == 2 and s.sent == 0) 1 else 0)
  }
  pure def refuse(s:State, why:str): Outcome = { s:s, status:why }
  // Runstate and the pairing already accepted. A reopened handle stores nothing
  // but a safety record or the one repair.
  pure def commit(s:State, after:State): Outcome =
    if (s.fenced == 1) refuse(s, "Blocked")
    else { s: seal({ ...after, rev:s.rev+1 }), status:"Prepared" }

  pure def repair(s:State, op:str): Outcome =
    if (op == "retry_grant") refuse(s, "Authority")
    else if (s.phase == 0) refuse(s, "Unsupported")
    else if (s.phase == 2)
      refuse(s, if (op == "retry") "Duplicate" else if (op == "retry_other_id") "Consumed" else "Conflict")
    else if (op == "retry_stale") refuse(s, "Stale")
    else if (s.terminal != 0) refuse(s, "Frozen")
    else if (op == "retry_no_consent") refuse(s, "No_Consent")
    else if (op == "retry_larger") refuse(s, "Not_Smaller")
    else if (op == "retry_renewal")
      refuse(s, if (s.tight == 1) "Step_Limit" else "Unused_Renewal")
    else if (op == "retry_over")
      refuse(s, if (s.tight == 1) "Bad_Renewal" else "Unused_Renewal")
    else if (op != "retry") refuse(s, "Unmodelled")
    else {
      s: seal({ ...s, rev:s.rev+1, phase:2, slot:1, attempt:3, successor:3, charged:1,
        limit:(if (s.tight == 1) 3 else 4), started:0, fenced:0 }),
      status:"Prepared"
    }

  pure def advance(s:State, a:Input): Outcome = {
    val named = a.attempt == s.attempt
    if (a.op == "reopen") { s: seal({ ...s, fenced:1 }), status:"Opened" }
    else if (a.op == "damage" or a.op == "forge")
      { s: seal({ ...s, fenced:1 }), status:"Refused" }
    else if (a.op.in(Set("retry","retry_other_id","retry_other_text","retry_stale",
      "retry_no_consent","retry_larger","retry_renewal","retry_over","retry_grant"))) repair(s, a.op)
    else if (s.terminal != 0) refuse(s, "Frozen")
    else if (a.op == "cancel")
      { s: seal({ ...s, rev:s.rev+1, slot:4, terminal:5 }), status:"Prepared" }
    else if (a.op == "dispatch") (
      if (not(named and s.slot == 1)) refuse(s, "Stale")
      else commit(s, { ...s, slot:2, engine:s.engine+1, sent:(if (s.phase == 2) 1 else s.sent) })
    )
    else if (not(named and s.slot == 2)) refuse(s, "Stale")
    else if (a.op == "progress") (
      if (s.kind == 1 and s.phase == 0) refuse(s, "Engine")
      else commit(s, { ...s, engine:s.engine+1, started:1,
        launches:(if (s.started == 0) s.launches+1 else s.launches) })
    )
    else if (a.op == "reject" or a.op == "partial") (
      if (s.phase != 0) refuse(s, "Stale")
      else if (s.kind == 1) commit(s, { ...s, slot:3, phase:1, parent:s.attempt })
      else if (a.op == "partial" or s.started == 0) refuse(s, "Facts")
      else commit(s, { ...s, slot:3, phase:1, parent:s.attempt, engine:s.engine+1 })
    )
    // Without a start a success is impossible and a failure carries the engine.
    else if (s.started == 0) (
      if (a.op == "fail") commit(s, { ...s, slot:4, terminal:2 })
      else refuse(s, "Facts")
    )
    else commit(s, { ...s, slot:4, engine:s.engine+1, terminal:(if (a.op == "succeed") 1 else 2) })
  }

  action boot(kind:int, tight:int): bool = all {
    cur'=base(kind, tight), status'="Created",
    inp'={op:"init", attempt:0, kind:kind, tight:tight}
  }
  action init = { nondet k = 0.to(1).oneOf() nondet t = 0.to(1).oneOf() boot(k, t) }
  def req(op:str): Input = { op:op, attempt:cur.attempt, kind:cur.kind, tight:cur.tight }
  action act(a:Input): bool = {
    val d = advance(cur, a)
    all {
      cur'={ ...d.s, moved:(if (d.s.rev != cur.rev) 1 else 0) },
      inp'=a, status'=d.status
    }
  }
  action go(op:str): bool = act(req(op))
  action step = {
    nondet k = 0.to(20).oneOf()
    val planned = if (cur.phase == 1) "retry"
      else if (cur.slot == 1) "dispatch"
      else if (cur.slot == 2) (
        if (cur.started == 0 and (cur.kind == 0 or cur.phase == 2)) "progress"
        else if (cur.phase == 0) "reject"
        else if (k % 2 == 0) "succeed" else "fail")
      else "retry"
    val other = if (cur.phase == 2) "retry_other_id" else "retry_no_consent"
    val text = if (cur.phase == 2) "retry_other_text" else "retry_larger"
    val a = if (k < 8) req(planned)
      else if (k == 8) req("reopen")
      else if (k == 9) req("damage")
      else if (k == 10) { ...req(planned), attempt:cur.attempt+1 }
      else if (k == 11) req("cancel")
      else if (k == 12) req(other)
      else if (k == 13) req(text)
      else if (k == 14) req("retry_stale")
      else if (k == 15) req("retry_renewal")
      else if (k == 16) req("retry_over")
      else if (k == 17) req("retry_grant")
      else if (k == 18) req("partial")
      else if (k == 19) req("forge")
      else req("progress")
    act(a)
  }

  val safe = and {
    cur.charged <= 1,
    cur.launches <= 2,
    cur.limit <= (if (cur.tight == 1) 3 else 6),
    cur.phase == 0 implies (cur.parent == 0 and cur.successor == 0 and cur.charged == 0),
    cur.phase == 1 implies (cur.parent == 2 and cur.successor == 0 and cur.charged == 0),
    cur.phase == 2 implies (cur.parent == 2 and cur.successor == 3 and cur.charged == 1),
    cur.blocked == 1 implies cur.sent == 0,
    cur.terminal != 0 implies cur.slot == 4
  }

  // Shared prefixes. then is a run operator, which an action may not use.
  run parkedRefusal = boot(0, 0).then(go("dispatch")).then(go("progress")).then(go("reject"))
  run parkedOverflow = boot(1, 0).then(go("dispatch")).then(go("reject"))

  run refusal_run = parkedRefusal.expect(safe and cur.phase == 1 and cur.launches == 1)
    .then(go("retry")).expect(safe and cur.phase == 2 and cur.charged == 1)
    .then(go("dispatch")).then(go("progress")).then(go("succeed"))
    .expect(safe and cur.terminal == 1 and cur.launches == 2)
    .then(go("reopen")).expect(safe and status == "Opened" and cur.terminal == 1)
  run overflow_run = parkedOverflow.expect(safe and cur.phase == 1 and cur.launches == 0)
    .then(go("reopen")).then(go("retry")).expect(safe and cur.phase == 2 and cur.blocked == 0)
    .then(go("dispatch")).then(go("progress")).then(go("fail"))
    .expect(safe and cur.terminal == 2 and cur.launches == 1)
  run repeat_run = parkedRefusal.then(go("retry"))
    .then(go("retry")).expect(status == "Duplicate")
    .then(go("retry_other_id")).expect(status == "Consumed")
    .then(go("retry_other_text")).expect(status == "Conflict")
    .then(go("retry_stale")).expect(status == "Conflict")
    .then(go("reopen")).then(go("retry")).expect(safe and status == "Duplicate" and cur.charged == 1)
  run denied_run = parkedRefusal
    .then(go("retry_no_consent")).expect(status == "No_Consent")
    .then(go("retry_larger")).expect(status == "Not_Smaller")
    .then(go("retry_renewal")).expect(status == "Unused_Renewal")
    .then(go("retry_over")).expect(status == "Unused_Renewal")
    .then(go("retry_grant")).expect(status == "Authority")
    .then(go("retry_stale")).expect(safe and status == "Stale" and cur.charged == 0)
  run tight_run = boot(0, 1).then(go("dispatch")).then(go("progress")).then(go("reject"))
    .then(go("retry_renewal")).expect(status == "Step_Limit")
    .then(go("retry_over")).expect(status == "Bad_Renewal")
    .then(go("retry")).expect(safe and cur.limit == 3 and cur.charged == 1)
  run blocked_run = parkedRefusal.then(go("retry")).then(go("reopen")).expect(cur.blocked == 1)
    .then(go("dispatch")).expect(safe and status == "Blocked" and cur.blocked == 1)
    .then(go("cancel")).expect(safe and cur.terminal == 5)
    .then(go("dispatch")).expect(status == "Frozen")
  run partial_run = boot(0, 0).then(go("dispatch")).then(go("partial")).expect(status == "Facts")
    .then(go("progress")).then(go("partial")).expect(status == "Facts")
    .then(go("damage")).expect(status == "Refused")
    .then(go("reject")).expect(safe and status == "Blocked" and cur.phase == 0)
  run overflow_fence_run = boot(1, 0).then(go("dispatch")).then(go("progress"))
    .expect(status == "Engine")
    .then(go("succeed")).expect(status == "Facts")
    .then(go("reject")).then(go("dispatch")).expect(safe and status == "Stale")
  // Minimized kill of a reader that skips the receipt link. Its trace is kept in
  // tests/prompt_receipt/regressions.
  run link_run = boot(0, 0).then(go("dispatch")).then(go("forge"))
    .expect(safe and status == "Refused" and cur.sealed == 1)
  run parked_cancel_run = parkedOverflow.then(go("cancel"))
    .then(go("retry")).expect(safe and status == "Frozen" and cur.charged == 0)
}
