// Parked rejection and one-use retry reservation of one sole agent ticket (RC3).
// Mode 1 is the prompt_retry opt-in, mode 0 is monitored without it.
// Slot: 0 unissued, 1 reserved, 2 dispatched, 3 rejected, 4 success, 5 failure,
// 6 unlaunched, 7 uncertain. Prompt: 0 none, 1 parked, 2 retried.
// Terminal uses the production cause tags: 0 live, 1 succeeded, 2 failed,
// 4 timeout, 5 cancelled, 7 ambiguous, 9 internal.
// The initial state follows the settled literal seed: head 4, attempt 1 spent.
module prompt_park {
  type State = {
    mode:int, rev:int, high:int, slot:int, attempt:int, prompt:int,
    parent:int, successor:int, terminal:int, launches:int, eligible:int
  }
  type Input = { op:str, attempt:int, rev:int, cancel:bool, late:bool, mode:int }
  type Outcome = { s:State, status:str }
  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def base(mode:int): State = {
    mode:mode, rev:4, high:1, slot:0, attempt:0, prompt:0, parent:0, successor:0,
    terminal:0, launches:0, eligible:0
  }
  pure def commit(s:State): Outcome = {
    s: { ...s, rev:s.rev+1, eligible:(if (s.terminal == 0 and s.slot == 1) 1 else 0) },
    status:"Prepared"
  }
  pure def refuse(s:State, why:str): Outcome = { s:s, status:why }
  pure def freeze(s:State, cause:int): Outcome = {
    val closed = if (s.slot == 1) 6 else if (s.slot == 2) 7 else if (s.slot == 3) 5 else s.slot
    commit({ ...s, terminal:cause, slot:closed })
  }

  pure def advance(s:State, a:Input): Outcome = {
    val opted = s.mode == 1
    val worker = Set("dispatch","reject","retry","succeed","fail","replace").contains(a.op)
    val want = if (a.op == "dispatch") 1 else if (a.op == "retry") 3 else 2
    val edge = a.op == "reject" or a.op == "retry"
    val named = s.slot == want and a.attempt == s.attempt
    val once = if (a.op == "reject") s.prompt == 0
               else if (a.op == "retry") (s.prompt == 1 and a.attempt == s.parent)
               else true
    val blocked = s.prompt == 1 or (s.prompt == 2 and s.slot == 1 and s.attempt == s.successor)
    if (a.rev != s.rev) refuse(s, "Rejected_Revision")
    else if (s.terminal != 0) refuse(s, "Frozen")
    else if ((edge and not(opted)) or (a.op == "replace" and opted)) refuse(s, "Invalid")
    else if (worker and not(named and once)) refuse(s, "Stale")
    else if (a.op == "cancel" or a.cancel) freeze(s, 5)
    else if (a.late) freeze(s, 4)
    else if (a.op == "recover" and s.slot == 2) freeze(s, 7)
    else if (a.op == "poll") refuse(s, "Idle")
    else if (a.op == "recover" and (s.slot == 0 or blocked)) refuse(s, "Idle")
    else if (a.op == "reserve")
      (if (s.slot == 0) commit({ ...s, slot:1, high:s.high+1, attempt:s.high+1 })
       else refuse(s, "Idle"))
    else if (a.op == "recover" or a.op == "replace")
      commit({ ...s, slot:1, high:s.high+1, attempt:s.high+1 })
    else if (a.op == "dispatch") commit({ ...s, slot:2, launches:s.launches+1 })
    else if (a.op == "reject") commit({ ...s, slot:3, prompt:1, parent:s.attempt })
    else if (a.op == "retry")
      commit({ ...s, slot:1, prompt:2, high:s.high+1, attempt:s.high+1, successor:s.high+1 })
    else if (a.op == "succeed") commit({ ...s, slot:4, terminal:1 })
    else if (a.op == "fail") commit({ ...s, slot:5, terminal:2 })
    else freeze(s, 9)
  }

  action boot(mode:int): bool = all {
    cur'=base(mode), prev'=base(mode), status'="Created",
    inp'={op:"init", attempt:0, rev:0, cancel:false, late:false, mode:mode}
  }
  action init = { nondet pick = 0.to(4).oneOf() boot(if (pick == 0) 0 else 1) }
  def req(op:str): Input = { op:op, attempt:cur.attempt, rev:cur.rev, cancel:false, late:false, mode:cur.mode }
  action act(a:Input): bool = {
    val d = advance(cur, a)
    all { cur'=d.s, prev'=cur, inp'=a, status'=d.status }
  }
  action go(op:str): bool = act(req(op))
  action step = {
    nondet k = 0.to(17).oneOf()
    val planned = if (cur.slot == 0) "reserve"
      else if (cur.slot == 1) "dispatch"
      else if (cur.slot == 2) (if (k % 3 == 0) "succeed" else if (k % 3 == 1) "fail" else "reject")
      else if (cur.slot == 3) "retry"
      else "poll"
    val a = if (k < 8) req(planned)
      else if (k == 8) req("recover")
      else if (k == 9) req("replace")
      else if (k == 10) { ...req(planned), attempt:cur.attempt+1 }
      else if (k == 11) req("reject")
      else if (k == 12) req("retry")
      else if (k == 13) req("cancel")
      else if (k == 14) { ...req(planned), rev:cur.rev-1 }
      else if (k == 15) req("abort")
      else if (k == 16) { ...req(planned), late:true }
      else { ...req(planned), cancel:true }
    act(a)
  }

  val safe = and {
    cur.attempt <= cur.high,
    cur.eligible == 1 implies (cur.slot == 1 and cur.terminal == 0),
    cur.mode == 0 implies cur.prompt == 0,
    cur.mode == 1 implies cur.launches <= 2,
    cur.prompt == 0 implies (cur.parent == 0 and cur.successor == 0 and cur.slot != 3),
    cur.prompt == 1 implies (cur.eligible == 0 and cur.successor == 0 and cur.parent == cur.attempt),
    cur.prompt == 2 implies (cur.parent < cur.successor and cur.successor == cur.high and cur.slot != 3),
    cur.terminal != 0 implies (cur.eligible == 0 and cur.slot != 1 and cur.slot != 2 and cur.slot != 3),
    prev.terminal == 0 or cur == prev,
    status == "Created" or status == "Prepared" or cur == prev
  }

  action parked = boot(1).then(go("reserve")).then(go("dispatch")).then(go("reject"))

  run repair_run = parked.expect(safe and cur.prompt == 1 and cur.slot == 3 and cur.eligible == 0)
    .then(go("retry")).expect(safe and cur.prompt == 2 and cur.parent == 2 and cur.successor == 3 and cur.eligible == 1)
    .then(go("retry")).expect(status == "Stale" and cur == prev)
    .then(go("dispatch")).then(go("reject")).expect(status == "Stale" and cur == prev)
    .then(go("succeed")).expect(safe and cur.terminal == 1 and cur.slot == 4 and cur.launches == 2)
    .then(go("retry")).expect(status == "Frozen")
  run second_refusal_run = parked.then(go("retry")).then(go("dispatch")).then(go("fail"))
    .expect(safe and cur.terminal == 2 and cur.slot == 5 and cur.launches == 2)
  run parked_fence_run = parked.then(go("dispatch")).expect(status == "Stale")
    .then(go("succeed")).expect(status == "Stale")
    .then(go("reject")).expect(status == "Stale")
    .then(go("replace")).expect(status == "Invalid")
    .then(go("reserve")).expect(status == "Idle")
    .then(go("recover")).expect(safe and status == "Idle" and cur == prev)
    .then(go("poll")).expect(status == "Idle")
  run wrong_key_run = parked.then(act({ ...req("retry"), attempt:cur.attempt+1 }))
    .expect(safe and status == "Stale" and cur.prompt == 1)
    .then(act({ ...req("retry"), rev:cur.rev-1 })).expect(status == "Rejected_Revision")
  run parked_cancel_run = parked.then(go("cancel"))
    .expect(safe and cur.terminal == 5 and cur.slot == 5 and cur.high == 2)
    .then(go("retry")).expect(status == "Frozen")
  run retry_cancel_run = parked.then(act({ ...req("retry"), cancel:true }))
    .expect(safe and cur.terminal == 5 and cur.slot == 5 and cur.prompt == 1)
  run retry_late_run = parked.then(act({ ...req("retry"), late:true }))
    .expect(safe and cur.terminal == 4 and cur.slot == 5 and cur.prompt == 1)
  run abort_run = parked.then(go("abort")).expect(safe and cur.terminal == 9 and cur.slot == 5)
  run spent_takeover_run = parked.then(go("retry")).then(go("recover"))
    .expect(safe and status == "Idle" and cur == prev and cur.attempt == 3)
    .then(go("cancel")).expect(safe and cur.terminal == 5 and cur.slot == 6)
  run unknown_successor_run = parked.then(go("retry")).then(go("dispatch")).then(go("recover"))
    .expect(safe and cur.terminal == 7 and cur.slot == 7)
  run early_takeover_run = boot(1).then(go("reserve")).then(go("recover"))
    .expect(safe and status == "Prepared" and cur.attempt == 3 and cur.prompt == 0)
  run reserved_reject_run = boot(1).then(go("reserve")).then(go("reject"))
    .expect(safe and status == "Stale" and cur.slot == 1)
    .then(go("retry")).expect(status == "Stale")
  run legacy_run = boot(0).then(go("reserve")).then(go("dispatch"))
    .then(go("reject")).expect(safe and status == "Invalid" and cur.slot == 2)
    .then(go("retry")).expect(status == "Invalid")
    .then(go("replace")).expect(safe and status == "Prepared" and cur.attempt == 3)
}
