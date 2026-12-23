// Version two contract model for pause on takeover, explicit loss and the one
// confirmed failure decision. Same independent four-ticket DAG as model.qnt.
// Seed -> [left,right] -> sink, width 2, budget 2..4, ms budget 40, stall 5.
// Slot states: 0 unissued, 1 reserved, 2 dispatched, 3 success, 4 failure,
// 5 proved unlaunched, 6 uncertain. Terminal causes use the production
// numbers, so 2 is Failed and 7 (Ambiguous) must never appear in version two.
//
// Init: init(id, budget) with id in 1..2 and budget in 2..4, owner 1.
// Inputs, recorded in every trace row as `inp`:
//   op     reserve dispatch progress success fail loss poll cancel recover reconcile
//   slot   ticket index 0..3, attempt the key attempt the caller holds
//   now    sampled ms, cancel the sampled cancel flag, rev the expected head
//   owner  the submitting owner 1..2, recover by the other owner is a takeover
//   evrev  evidence dispatch revision, evid 0 right, 1 forged, 2 foreign id
//   evdig  1 supplies a zero header digest
// Observables compared by production replay after every step including init:
//   phase attempt dispatched drev progress closed result lost grants pending proj
//   terminal decisive joins rev clock high used and the status string.
// grants counts accepted Dispatch decisions per ticket. A grant is the one launch
// right for that identity. Recovery, loss and reconcile never add one.
// host is submitter bookkeeping owned by the store and coordinator. Replay only
// range checks it. paused models the store gate, which blocks worker operations
// after a takeover while a dispatch is open. The step generator honors it and
// the store tests own the native obligation.
module reconcile {
  type Host = { owner:int, epoch:int, paused:int, seen:List[int] }
  type State = {
    id:int, budget:int, rev:int, clock:int, high:int, used:int, terminal:int,
    decisive:int, joins:int, phase:List[int], attempt:List[int],
    dispatched:List[int], drev:List[int], progress:List[int], closed:List[int],
    result:List[int], lost:List[int], grants:List[int], pending:List[int],
    proj:int, host:Host
  }
  type Input = {
    op:str, id:int, budget:int, rev:int, slot:int, attempt:int, now:int, cancel:bool,
    owner:int, evrev:int, evid:int, evdig:int
  }
  pure val zeros = List(0,0,0,0)
  pure val nohost = {owner:1,epoch:0,paused:0,seen:zeros}
  pure val blank = {id:0,budget:0,rev:0,clock:0,high:0,used:0,terminal:0,decisive:0,
    joins:0,phase:zeros,attempt:zeros,dispatched:zeros,drev:zeros,progress:zeros,closed:zeros,
    result:zeros,lost:zeros,grants:zeros,pending:zeros,proj:0,host:nohost}
  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def changed(s) = {s:s, status:"Prepared"}
  pure def refuse(s, msg) = {s:s, status:msg}
  pure def same(a:State, b:State): bool = ({...a,host:nohost}) == ({...b,host:nohost})
  pure def slotOf(d:int): int = if (d > 0) d-1 else 0
  pure def pendList(ph:List[int]): List[int] =
    range(0,4).foldl({n:0,out:zeros},(acc,i) =>
      if (ph[i] == 2) {n:acc.n+1,out:acc.out.replaceAt(acc.n,i+1)} else acc).out
  pure def pendCount(ph:List[int]): int = range(0,4).foldl(0,(n,i) => if (ph[i] == 2) n+1 else n)
  pure def view(s:State): State = { ...s, pending:pendList(s.phase),
    proj:if (s.terminal != 0) 2 else if (pendCount(s.phase) > 0) 1 else 0 }
  pure def finishRun(s:State, cause:int, serial:int): State = {
    val ph = s.phase.foldl(List(),(xs,x) => xs.append(if (x == 1) 5 else if (x == 2) 6 else x))
    val closed = range(0,4).foldl(List(),(xs,i) => xs.append(if (s.phase[i] == 1 or s.phase[i] == 2) s.rev else s.closed[i]))
    { ...s, phase:ph, closed:closed, progress:zeros, terminal:cause, decisive:serial }
  }
  pure def reserve(s, n) = {
    val ready = s.used == 0 or (s.used == 1 and s.phase[0] == 3) or
                s.used == 2 or (s.used == 3 and s.joins == 1)
    if (not(ready)) refuse(s,"Idle")
    else if (s.used == s.budget or (s.used == 1 and s.budget < 3)) changed(finishRun(n,3,0))
    else changed({ ...n, used:s.used+1, high:s.high+1, phase:s.phase.replaceAt(s.used,1),
                   attempt:s.attempt.replaceAt(s.used,s.high+1) })
  }
  // Version two takeover. An open dispatch keeps the run paused and writes
  // nothing. Only an all reserved wave is fenced with fresh attempts.
  pure def recover(s, n) = {
    val renew = range(0,4).foldl(n,(acc,i) =>
      if (s.phase[i] == 1) { ...acc, high:acc.high+1, attempt:acc.attempt.replaceAt(i,acc.high+1) }
      else acc)
    if (pendCount(s.phase) > 0) refuse(s,"Idle")
    else if (renew.high == s.high) refuse(s,"Idle")
    else changed(renew)
  }
  // The evidence verdict is checked before identity, head and stop races.
  pure def judge(s:State, a:Input): str = {
    val i = a.slot
    if (a.evdig == 1) "Bad_Digest"
    else if (s.terminal != 0) "Frozen"
    else if (a.id != s.id or s.phase[i] != 2 or a.attempt != s.attempt[i]) "Not_Dispatched"
    else if (a.evid != 0) "Wrong_Id"
    else if (a.evrev != s.drev[i]) "Wrong_Dispatch_Revision"
    else if (pendCount(s.phase) != 1) "Multiple_Pending"
    else "Accepted"
  }
  pure def advance(s:State, a:Input): {s:State,status:str} = {
    val i = a.slot
    val verdict = if (a.op == "reconcile") judge(s,a) else "Accepted"
    val worker = Set("dispatch","progress","success","fail","loss","reconcile").contains(a.op)
    val dead = Set("progress","success","fail","loss").contains(a.op)
    val matchPhase = if (a.op == "dispatch") 1 else 2
    val n = { ...s, rev:s.rev+1, clock:if (a.now < s.clock) s.clock else a.now }
    val overdue = range(0,4).foldl(0,(k,j) =>
      if (k == 0 and s.phase[j] == 2 and a.now >= s.progress[j]+5) j+1 else k)
    if (verdict != "Accepted") refuse(s,verdict)
    else if (a.id != s.id) refuse(s,"Rejected_Identity")
    else if (a.rev != s.rev) refuse(s,"Rejected_Revision")
    else if (s.terminal != 0) refuse(s,"Frozen")
    else if (worker and (a.attempt != s.attempt[i] or s.phase[i] != matchPhase)) refuse(s,"Stale")
    else if (dead and s.lost[i] == 1) refuse(s,"Stale")
    else if (a.op == "cancel" or a.cancel) changed(finishRun(n,5,0))
    else if (a.now < s.clock or a.now >= 40) changed(finishRun(n,4,0))
    else if (overdue > 0) changed(finishRun(n,6,overdue))
    else if (a.op == "poll") refuse(s,"Idle")
    else if (a.op == "reserve") reserve(s,n)
    else if (a.op == "recover") recover(s,n)
    else if (a.op == "dispatch")
      changed({ ...n, phase:s.phase.replaceAt(i,2), dispatched:s.dispatched.replaceAt(i,a.attempt),
                drev:s.drev.replaceAt(i,n.rev), progress:s.progress.replaceAt(i,a.now),
                grants:s.grants.replaceAt(i,s.grants[i]+1) })
    else if (a.op == "progress")
      (if (a.now == s.progress[i]) refuse(s,"Idle") else changed({ ...n, progress:s.progress.replaceAt(i,a.now) }))
    else if (a.op == "loss") changed({ ...n, lost:s.lost.replaceAt(i,1) })
    else if (a.op == "reconcile") changed(finishRun(n,2,i+1))
    else {
      val good = a.op == "success"
      val done = { ...n, phase:s.phase.replaceAt(i,if (good) 3 else 4),
        progress:s.progress.replaceAt(i,0), closed:s.closed.replaceAt(i,n.rev),
        result:s.result.replaceAt(i,if (good) i+1 else 0) }
      if (not(good)) changed(finishRun(done,2,i+1))
      else if (i == 3) changed(finishRun(done,1,4))
      else if (done.phase[1] == 3 and done.phase[2] == 3) changed({ ...done, joins:1 })
      else changed(done)
    }
  }

  action start(id, budget) = {
    val initial = { ...blank,id:id,budget:budget,rev:1 }
    all { cur'=initial, prev'=blank, status'="Created",
      inp'={op:"init",id:id,budget:budget,rev:0,slot:0,attempt:0,now:0,cancel:false,
            owner:1,evrev:0,evid:0,evdig:0} }
  }
  action init = {
    nondet id = 1.to(2).oneOf()
    nondet budget = Set(2,3,4).oneOf()
    start(id,budget)
  }
  def req(op, i) = {op:op,id:cur.id,budget:cur.budget,rev:cur.rev,
                    slot:i,attempt:cur.attempt[i],now:cur.clock,cancel:false,
                    owner:cur.host.owner,evrev:cur.drev[i],evid:0,evdig:0}
  action act(a) = {
    val d = advance(cur,a)
    val v = view(d.s)
    val moved = a.op == "recover" and a.owner != cur.host.owner
    val h = {
      owner:if (a.op == "recover") a.owner else cur.host.owner,
      epoch:if (moved) cur.host.epoch+1 else cur.host.epoch,
      paused:if (v.proj != 1) 0 else if (moved) 1 else cur.host.paused,
      seen:if (moved) cur.attempt else cur.host.seen
    }
    all { cur'={ ...v, host:h }, prev'=cur, inp'=a, status'=d.status }
  }
  action go(op, i) = act(req(op,i))
  action step = {
    nondet i = 0.to(3).oneOf()
    nondet k = 0.to(47).oneOf()
    nondet op = Set("reserve","dispatch","progress","success","fail","loss","poll","cancel","recover","reconcile").oneOf()
    val fresh = if (cur.phase[0] < 3) 0 else if (cur.used < 3) cur.used
      else if (cur.phase[1] < 3 and cur.phase[2] < 3) 1+i%2
      else if (cur.phase[1] < 3) 1 else if (cur.phase[2] < 3) 2 else 3
    val nextOp = if (cur.phase[fresh] == 0) "reserve" else if (cur.phase[fresh] == 1) "dispatch" else "success"
    val work = req(nextOp,fresh)
    val pl = pendList(cur.phase)
    val ps = slotOf(pl[0])
    val other = 3-cur.host.owner
    val raw = if (k < 14) work
      else if (k < 17) req(op,i)
      else if (k < 19) { ...req("recover",0), owner:other }
      else if (k == 19) req("recover",0)
      else if (k == 20) { ...work, attempt:cur.host.seen[fresh], owner:other }
      else if (k == 21) { ...work, id:3-cur.id }
      else if (k == 22) { ...work, rev:cur.rev-1 }
      else if (k == 23) { ...work, attempt:0 }
      else if (k == 24) { ...work, now:40 }
      else if (k == 25) { ...work, now:cur.clock+5 }
      else if (k == 26) req("cancel",0)
      else if (k == 27) req("fail",fresh)
      else if (k == 28) req("loss",fresh)
      else if (k == 29) { ...work, cancel:true }
      else if (k == 30 and cur.clock > 0) { ...work, now:cur.clock-1 }
      else if (k == 31) { ...req("progress",fresh), now:cur.clock+1 }
      else if (k < 36) req("reconcile",ps)
      else if (k == 36) { ...req("reconcile",ps), evid:1 }
      else if (k == 37) { ...req("reconcile",ps), evid:2 }
      else if (k == 38) { ...req("reconcile",ps), evrev:cur.drev[ps]+1 }
      else if (k == 39) { ...req("reconcile",ps), evdig:1 }
      else if (k == 40) { ...req("reconcile",ps), attempt:cur.attempt[ps]+1 }
      else if (k == 41) req("loss",ps)
      else if (k == 42) { ...req("reconcile",ps), cancel:true }
      else if (k == 43) { ...req("reconcile",ps), now:cur.clock+5 }
      else if (k == 44) { ...req("reconcile",ps), rev:cur.rev-1 }
      else if (k == 45) { ...req("reconcile",ps), id:3-cur.id }
      else if (k == 46) { ...req("reconcile",ps), now:40 }
      else req("poll",0)
    val gated = cur.host.paused == 1 and Set("dispatch","progress","success","fail","loss").contains(raw.op)
    act(if (gated) req("poll",0) else raw)
  }

  val safe = and {
    cur.used <= cur.budget, cur.joins <= 1, cur.high <= 2*(cur.rev-1),
    cur.terminal != 7,
    cur.pending == pendList(cur.phase),
    cur.terminal != 2 or cur.phase[slotOf(cur.decisive)] == 4 or cur.phase[slotOf(cur.decisive)] == 6,
    cur.phase.indices().forall(i => and {
      (cur.phase[i] != 0) == (i < cur.used),
      (cur.phase[i] == 3) == (cur.result[i] == i+1),
      cur.terminal == 0 or (cur.phase[i] != 1 and cur.phase[i] != 2),
      cur.grants[i] <= 1,
      (cur.grants[i] == 1) == (cur.dispatched[i] != 0),
      cur.lost[i] == 0 or cur.phase[i] == 2 or cur.phase[i] == 6,
      cur.lost[i] == 0 or cur.result[i] == 0,
      prev.grants[i] <= cur.grants[i],
      prev.lost[i] == 0 or cur.lost[i] == 1,
      prev.dispatched[i] == 0 or (cur.dispatched[i] == prev.dispatched[i] and
        cur.attempt[i] == prev.attempt[i] and cur.phase[i] != 1),
      prev.closed[i] == 0 or (cur.closed[i] == prev.closed[i] and cur.phase[i] == prev.phase[i])
    }),
    (cur.joins == 1) == (cur.phase[1] == 3 and cur.phase[2] == 3),
    (cur.terminal == 1) == (cur.phase[3] == 3),
    prev.terminal == 0 or same(cur,prev),
    status == "Created" or status == "Prepared" or same(cur,prev),
    (inp.op == "dispatch" and status == "Prepared") or cur.grants == prev.grants,
    inp.op != "reconcile" or status != "Prepared" or
      (cur.terminal != 1 and pendCount(prev.phase) == 1),
    inp.op != "recover" or cur.terminal != 0 or cur.pending == prev.pending
  }

  action seed = start(1,4).then(go("reserve",0)).then(go("dispatch",0)).then(go("success",0))
  action pair = seed.then(go("reserve",1)).then(go("reserve",2))
  action both = pair.then(go("dispatch",1)).then(go("dispatch",2))
  action one = pair.then(go("dispatch",1))

  // Takeover with two open dispatches is idle and keeps both pending.
  run takeover_pause_run = both.then(act({ ...req("recover",0), owner:2 }))
    .expect(safe and status == "Idle" and cur.phase == List(3,2,2,0) and cur.rev == 8 and
      cur.pending == List(2,3,0,0) and cur.proj == 1 and cur.grants == List(1,1,1,0) and
      cur.host.owner == 2 and cur.host.epoch == 1 and cur.host.paused == 1)
    .then(go("recover",0))
    .expect(safe and status == "Idle" and same(cur,prev) and cur.host.epoch == 1)
    .then(go("reconcile",1))
    .expect(safe and status == "Multiple_Pending" and same(cur,prev) and cur.terminal == 0)

  // Mixed reservation and dispatch. The reserved sibling keeps its attempt,
  // is closed unlaunched by the one decision and never gets a right.
  run mixed_reconcile_run = one.then(act({ ...req("recover",0), owner:2 }))
    .expect(safe and status == "Idle" and cur.phase == List(3,2,1,0) and cur.attempt == List(1,2,3,0) and
      cur.pending == List(2,0,0,0) and cur.proj == 1)
    .then(go("reconcile",1))
    .expect(safe and status == "Prepared" and cur.terminal == 2 and cur.decisive == 2 and
      cur.phase == List(3,6,5,0) and cur.closed == List(4,8,8,0) and cur.result[1] == 0 and
      cur.grants == List(1,1,0,0) and cur.pending == zeros and cur.proj == 2)
    .then(go("reconcile",1))
    .expect(safe and status == "Frozen" and same(cur,prev))
    .then(go("success",2))
    .expect(safe and status == "Frozen" and same(cur,prev))

  // Takeover of reserved only work fences the old owner with fresh attempts.
  run reserved_takeover_run = pair.then(act({ ...req("recover",0), owner:2 }))
    .expect(safe and status == "Prepared" and cur.attempt == List(1,4,5,0) and cur.high == 5 and
      cur.phase == List(3,1,1,0) and cur.proj == 0 and cur.host.seen == List(1,2,3,0))
    .then(act({ ...req("dispatch",1), attempt:cur.host.seen[1], owner:1 }))
    .expect(safe and status == "Stale" and same(cur,prev) and cur.grants == List(1,0,0,0))
    .then(go("dispatch",1))
    .expect(safe and status == "Prepared" and cur.grants == List(1,1,0,0))
    .then(act({ ...req("recover",0), owner:1 }))
    .expect(safe and status == "Idle" and cur.phase == List(3,2,1,0) and cur.attempt == List(1,4,5,0))

  // After Dispatch no repeat or recovery grants a second launch right.
  run no_relaunch_run = one.then(go("dispatch",1))
    .expect(safe and status == "Stale" and cur.grants == List(1,1,0,0))
    .then(act({ ...req("recover",0), owner:2 }))
    .expect(safe and status == "Idle" and cur.grants == List(1,1,0,0))
    .then(go("dispatch",1))
    .expect(safe and status == "Stale" and cur.grants == List(1,1,0,0) and cur.dispatched[1] == 2)

  // With several unresolved dispatches the decision is refused until one settles.
  run reconcile_multi_run = both.then(go("reconcile",1))
    .expect(safe and status == "Multiple_Pending" and same(cur,prev) and cur.terminal == 0)
    .then(go("success",2))
    .expect(safe and status == "Prepared" and cur.pending == List(2,0,0,0))
    .then(go("reconcile",1))
    .expect(safe and status == "Prepared" and cur.terminal == 2 and cur.phase == List(3,6,3,0) and
      cur.closed == List(4,10,9,0) and cur.result == List(1,0,3,0) and cur.proj == 2)

  // Malformed or wrong evidence and stale heads never mutate.
  run reconcile_evidence_run = one.then(act({ ...req("reconcile",1), evid:1 }))
    .expect(safe and status == "Wrong_Id" and same(cur,prev))
    .then(act({ ...req("reconcile",1), evid:2 }))
    .expect(safe and status == "Wrong_Id" and same(cur,prev))
    .then(act({ ...req("reconcile",1), evrev:cur.drev[1]+1 }))
    .expect(safe and status == "Wrong_Dispatch_Revision" and same(cur,prev))
    .then(act({ ...req("reconcile",1), evdig:1 }))
    .expect(safe and status == "Bad_Digest" and same(cur,prev))
    .then(act({ ...req("reconcile",1), attempt:cur.attempt[1]+1 }))
    .expect(safe and status == "Not_Dispatched" and same(cur,prev))
    .then(go("reconcile",2))
    .expect(safe and status == "Not_Dispatched" and same(cur,prev))
    .then(act({ ...req("reconcile",1), id:3-cur.id }))
    .expect(safe and status == "Not_Dispatched" and same(cur,prev))
    .then(act({ ...req("reconcile",1), rev:cur.rev-1 }))
    .expect(safe and status == "Rejected_Revision" and same(cur,prev) and cur.terminal == 0)
    .then(go("reconcile",1))
    .expect(safe and status == "Prepared" and cur.terminal == 2 and cur.decisive == 2)

  // Live loss closes nothing, grants nothing and supplies no output.
  run loss_run = both.then(go("loss",1))
    .expect(safe and status == "Prepared" and cur.lost == List(0,1,0,0) and cur.phase == List(3,2,2,0) and
      cur.grants == List(1,1,1,0) and cur.pending == List(2,3,0,0) and cur.terminal == 0 and cur.rev == 9)
    .then(go("loss",1)).expect(safe and status == "Stale" and same(cur,prev))
    .then(go("success",1)).expect(safe and status == "Stale" and same(cur,prev) and cur.result[1] == 0)
    .then(go("fail",1)).expect(safe and status == "Stale" and same(cur,prev))
    .then(go("progress",1)).expect(safe and status == "Stale" and same(cur,prev))
    .then(go("success",2)).expect(safe and status == "Prepared" and cur.phase == List(3,2,3,0))
    .then(go("reconcile",1))
    .expect(safe and status == "Prepared" and cur.terminal == 2 and cur.phase == List(3,6,3,0) and
      cur.lost[1] == 1 and cur.result == List(1,0,3,0) and cur.grants == List(1,1,1,0))

  // Stops in the sample win over the loss and the decision. Cause is kept.
  run reconcile_cancel_run = one.then(act({ ...req("reconcile",1), cancel:true }))
    .expect(safe and status == "Prepared" and cur.terminal == 5 and cur.decisive == 0 and cur.phase == List(3,6,5,0))
  run reconcile_timeout_run = one.then(act({ ...req("reconcile",1), now:40 }))
    .expect(safe and status == "Prepared" and cur.terminal == 4 and cur.phase == List(3,6,5,0))
  run reconcile_stall_run = one.then(act({ ...req("reconcile",1), now:5 }))
    .expect(safe and status == "Prepared" and cur.terminal == 6 and cur.decisive == 2 and cur.phase == List(3,6,5,0))
  run reconcile_clock_run = pair.then(act({ ...req("dispatch",1), now:3 }))
    .then(act({ ...req("reconcile",1), now:2 }))
    .expect(safe and status == "Prepared" and cur.terminal == 4 and cur.clock == 3 and cur.phase == List(3,6,5,0))
  run loss_stop_run = both.then(go("loss",2)).then(act({ ...req("recover",0), now:40, owner:2 }))
    .expect(safe and status == "Prepared" and cur.terminal == 4 and cur.phase == List(3,6,6,0) and
      cur.lost == List(0,0,1,0) and cur.grants == List(1,1,1,0))
  run loss_cancel_run = both.then(act({ ...req("loss",1), cancel:true }))
    .expect(safe and status == "Prepared" and cur.terminal == 5 and cur.lost == zeros and cur.phase == List(3,6,6,0))

  // Exact budget cap and a clean success still end as in version one.
  run budget_run = start(2,2).then(go("reserve",0)).then(go("dispatch",0)).then(go("success",0))
    .then(go("reserve",1)).expect(safe and cur.terminal == 3 and cur.used == 1)
  run success_run = both.then(go("success",2)).then(go("success",1))
    .then(go("reserve",3)).then(go("dispatch",3)).then(go("success",3))
    .expect(safe and cur.terminal == 1 and cur.result == List(1,2,3,4) and cur.pending == zeros)
}
