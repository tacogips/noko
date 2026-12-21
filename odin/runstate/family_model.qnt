// Independent model of the bounded run family: one parent with one explicit
// child call (docs/migration/noko-child-reservation.md). It is written from the
// contract and never from family.odin. The parent runs three jobs, the second is
// the call. The child runs two jobs. The full example charges six units.
//
// Links: 0 absent, 1 reserved, 2 started, 3 settled, 4 consumed.
// Causes follow runstate: 0 none, 1 succeeded, 2 failed, 3 step limit, 4 timeout,
// 5 cancelled. Sinks: 0 none, 1 the child's output. Deadline is 40 ms.
// A member's active job is 0 none, 1 reserved, 2 dispatched, and is 0 once its
// run is terminal. Revisions stamp the link phases and 0 means not yet.
//
// Order of decisions follows the contract. Identity, revision, frozen prefix,
// one root clock and cancellation for both members, the shared debit guard and
// last the transition itself.
module family {
  type State = {
    id:int, limit:int, rev:int, clock:int, charged:int, term:int, cterm:int,
    link:int, lcause:int, lsink:int, psink:int, pused:int, pact:int,
    cused:int, cact:int, rres:int, rstart:int, rsettle:int
  }
  type Input = { op:str, limit:int, id:int, dg:int, rev:int, key:str, now:int, cancel:bool }
  pure val blank = {id:0,limit:0,rev:0,clock:0,charged:0,term:0,cterm:0,link:0,lcause:0,
    lsink:0,psink:0,pused:0,pact:0,cused:0,cact:0,rres:0,rstart:0,rsettle:0}
  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def changed(s) = {s:s, status:"Prepared"}
  pure def refuse(s, msg) = {s:s, status:msg}

  // A committed stop. Both members freeze while the child is still running.
  pure def stopWith(s:State, cause:int, now:int): State = {
    val c = if (now > s.clock) now else s.clock
    { ...s, rev:s.rev+1, clock:c, term:cause, pact:0, cact:0,
      cterm:if (s.link == 2) cause else s.cterm }
  }

  pure def advance(s:State, a:Input): {s:State,status:str} = {
    val k = a.op
    val staleKey = a.key == "stale"
    val debit = k == "p_reserve" or k == "c_reserve" or k == "start"
    val parentOp = k == "p_reserve" or k == "p_dispatch" or k == "p_complete" or k == "p_fail"
    val callOpen = s.link == 0 and s.pused == 2 and s.pact == 1
    val spent = s.charged >= s.limit
    val c = if (a.now > s.clock) a.now else s.clock
    val n = { ...s, rev:s.rev+1, clock:c }
    if (a.id != s.id or a.dg != 0) refuse(s,"Rejected_Identity")
    else if (a.rev != s.rev) refuse(s,"Rejected_Revision")
    else if (s.term != 0) refuse(s,"Frozen")
    else if (a.cancel or k == "cancel") changed(stopWith(s,5,a.now))
    else if (a.now < s.clock or a.now >= 40) changed(stopWith(s,4,a.now))
    else if (k == "poll") refuse(s,"Idle")
    else if (debit and spent and ((k == "p_reserve" and s.link != 0 and s.link != 4) or
                                  (k == "c_reserve" and s.link != 2) or
                                  (k == "start" and (s.link != 1 or staleKey)))) refuse(s,"Stale")
    else if (debit and spent) changed(stopWith(s,3,a.now))
    else if (parentOp and (s.link == 1 or s.link == 2 or s.link == 3 or callOpen)) refuse(s,"Stale")
    else if (parentOp and staleKey) refuse(s,"Stale")
    else if (k == "p_reserve")
      changed({ ...n, charged:s.charged+1, pused:s.pused+1, pact:1 })
    else if (k == "p_dispatch") changed({ ...n, pact:2 })
    else if (k == "p_complete")
      changed(if (s.pused == 3) { ...n, pact:0, term:1, psink:1 } else { ...n, pact:0 })
    else if (k == "p_fail") changed({ ...n, pact:0, term:2 })
    else if (k == "call")
      (if (s.link != 0 or s.pact != 1 or s.pused != 2 or staleKey) refuse(s,"Stale")
       else changed({ ...n, link:1, pact:2, rres:n.rev }))
    else if (k == "start")
      (if (s.link != 1 or staleKey) refuse(s,"Stale")
       else changed({ ...n, charged:s.charged+1, link:2, rstart:n.rev }))
    else if (k == "c_reserve")
      (if (s.link != 2) refuse(s,"Stale")
       else changed({ ...n, charged:s.charged+1, cused:s.cused+1, cact:1 }))
    else if (k == "c_dispatch")
      (if (s.link != 2 or staleKey) refuse(s,"Stale") else changed({ ...n, cact:2 }))
    else if (k == "c_complete")
      (if (s.link != 2 or staleKey) refuse(s,"Stale")
       else if (s.cused == 2)
         changed({ ...n, cact:0, cterm:1, link:3, lcause:1, lsink:1, rsettle:n.rev })
       else changed({ ...n, cact:0 }))
    else if (k == "c_fail")
      (if (s.link != 2 or staleKey) refuse(s,"Stale")
       else changed({ ...n, cact:0, cterm:2, link:3, lcause:2, rsettle:n.rev }))
    else if (k == "publish")
      (if (s.link != 3 or staleKey) refuse(s,"Stale")
       else if (s.lcause == 2) changed({ ...n, link:4, pact:0, term:2 })
       else changed({ ...n, link:4, pact:0 }))
    else refuse(s,"Stale")
  }

  // The next legal operation from a state, used to steer random traces.
  pure def natural(s:State): str =
    if (s.link == 0) (
      if (s.pused == 0) "p_reserve"
      else if (s.pused == 1 and s.pact == 0) "p_reserve"
      else if (s.pused == 1 and s.pact == 1) "p_dispatch"
      else if (s.pused == 1) "p_complete"
      else "call")
    else if (s.link == 1) "start"
    else if (s.link == 2) (if (s.cact == 0) "c_reserve" else if (s.cact == 1) "c_dispatch" else "c_complete")
    else if (s.link == 3) "publish"
    else (if (s.pact == 0) "p_reserve" else if (s.pact == 1) "p_dispatch" else "p_complete")

  // Operations that are certainly out of order in each link phase.
  pure def duplicate(s:State): str =
    if (s.link == 1) "call" else if (s.link == 2 or s.link == 4) "publish" else "start"
  pure def late(s:State): str =
    if (s.link == 0 or s.link == 3) "c_reserve" else if (s.link == 2) "call" else "c_dispatch"
  pure def failing(op:str): str =
    if (op == "p_complete") "p_fail" else if (op == "c_complete") "c_fail" else op

  action start(id, limit) = {
    val initial = { ...blank, id:id, limit:limit, rev:1 }
    all { cur'=initial, prev'=blank, status'="Created",
          inp'={op:"init",limit:limit,id:id,dg:0,rev:0,key:"live",now:0,cancel:false} }
  }
  action init = {
    nondet id = 1.to(2).oneOf()
    nondet r = 1.to(10).oneOf()
    start(id, if (r <= 5) 6 else r - 4)
  }

  def req(op, key) = {op:op,limit:cur.limit,id:cur.id,dg:0,rev:cur.rev,key:key,now:cur.clock+1,cancel:false}
  action act(a) = {
    val d = advance(cur,a)
    all { cur'=d.s, prev'=cur, inp'=a, status'=d.status }
  }
  action go(op) = act(req(op,"live"))
  action goKey(op, key) = act(req(op,key))

  action step = {
    nondet k = 0.to(39).oneOf()
    val nat = natural(cur)
    val keyed = Set("p_dispatch","p_complete","call","start","c_dispatch","c_complete","publish").contains(nat)
    val callOpen = cur.link == 0 and cur.pused == 2 and cur.pact == 1
    val live = req(nat,"live")
    val a = if (k < 20) live
      else if (k < 22) req(nat, if (keyed) "stale" else "live")
      else if (k == 22) { ...live, id:3-cur.id }
      else if (k == 23) { ...live, dg:1 }
      else if (k == 24) { ...live, rev:cur.rev-1 }
      else if (k == 25) { ...live, cancel:true }
      else if (k == 26) { ...live, now:if (cur.clock > 0) cur.clock-1 else 0 }
      else if (k == 27) { ...live, now:40 }
      else if (k == 28) req("cancel","live")
      else if (k == 29) req("poll","live")
      else if (k < 32) req(duplicate(cur),"live")
      else if (k < 34) req(if (callOpen) "p_dispatch" else late(cur),"live")
      else if (k == 34) req(failing(nat),"live")
      else live
    act(a)
  }

  val safe = and {
    cur.charged <= cur.limit,
    cur.pused <= 3, cur.cused <= 2,
    cur.rres <= cur.rev, cur.rstart <= cur.rev, cur.rsettle <= cur.rev,
    cur.rstart == 0 or (cur.rres != 0 and cur.rres < cur.rstart),
    cur.rsettle == 0 or cur.rstart < cur.rsettle,
    (cur.link >= 1) == (cur.rres != 0),
    (cur.link >= 2) == (cur.rstart != 0),
    (cur.link >= 3) == (cur.rsettle != 0),
    prev.link <= cur.link,
    prev.rres == 0 or cur.rres == prev.rres,
    prev.rstart == 0 or cur.rstart == prev.rstart,
    prev.rsettle == 0 or cur.rsettle == prev.rsettle,
    cur.charged - prev.charged <= 1,
    prev.term == 0 or cur == prev,
    status == "Created" or status == "Prepared" or cur == prev,
    status != "Prepared" or cur.rev == prev.rev + 1,
    (cur.term == 1) == (cur.psink == 1),
    cur.term != 1 or (cur.link == 4 and cur.charged == 6),
    cur.term == 0 or (cur.pact == 0 and cur.cact == 0),
    cur.cterm == 0 or cur.link >= 2
  }

  // Cuts. The family is walked through reserved, started and settled.
  action b6 = start(1,6)
  action b5 = start(1,5)
  action b3 = start(1,3)
  action b2 = start(1,2)
  action p0 = go("p_reserve").then(go("p_dispatch")).then(go("p_complete"))
  action toCall = p0.then(go("p_reserve"))
  action toStart = toCall.then(go("call"))
  action toChild = toStart.then(go("start"))
  action cjob = go("c_reserve").then(go("c_dispatch")).then(go("c_complete"))
  action settled = toChild.then(cjob).then(cjob)
  action delivered = settled.then(go("publish"))
  action last = go("p_reserve").then(go("p_dispatch")).then(go("p_complete"))

  run success_run = b6.then(delivered).then(last)
    .expect(safe and cur.term == 1 and cur.charged == 6 and cur.psink == 1 and cur.link == 4)
    .then(go("p_reserve")).expect(safe and status == "Frozen" and cur == prev)
  run cut_run = b6.then(p0).then(go("p_reserve")).then(go("call"))
    .expect(safe and cur.link == 1 and cur.rres == cur.rev and cur.rstart == 0 and cur.pact == 2)
    .then(go("start")).expect(safe and cur.link == 2 and cur.rstart == cur.rev and cur.charged == 3)
    .then(cjob).then(cjob).expect(safe and cur.link == 3 and cur.lsink == 1 and cur.lcause == 1 and cur.cterm == 1)
    .then(go("publish")).expect(safe and cur.link == 4 and cur.term == 0 and cur.pact == 0)
  run absent_run = b6.then(p0).then(go("p_reserve")).then(go("start"))
    .expect(safe and status == "Stale" and cur == prev and cur.link == 0)
    .then(go("publish")).expect(status == "Stale" and cur == prev)
    .then(go("c_reserve")).expect(safe and status == "Stale" and cur == prev)
  run order_run = b6.then(toChild).then(go("publish"))
    .expect(safe and status == "Stale" and cur.link == 2 and cur == prev)
    .then(go("call")).expect(status == "Stale" and cur == prev)
  run same_run = b6.then(toStart).then(go("call"))
    .expect(safe and status == "Stale" and cur.link == 1 and cur == prev)
    .then(go("p_dispatch")).expect(status == "Stale" and cur == prev)
    .then(go("p_reserve")).expect(status == "Stale" and cur == prev)
  run conflict_run = b6.then(toCall).then(goKey("call","stale"))
    .expect(safe and status == "Stale" and cur.link == 0 and cur == prev)
    .then(go("call")).expect(safe and status == "Prepared" and cur.link == 1)
    .then(goKey("start","stale")).expect(status == "Stale" and cur.link == 1 and cur == prev)
    .then(go("start")).expect(safe and status == "Prepared" and cur.link == 2)
    .then(go("c_reserve")).then(goKey("c_dispatch","stale"))
    .expect(status == "Stale" and cur.cact == 1 and cur == prev)
  run claimant_run = b6.then(p0)
    .then(act({ ...req("p_reserve","live"), rev:cur.rev-1 }))
    .expect(safe and status == "Rejected_Revision" and cur == prev)
    .then(act({ ...req("p_reserve","live"), id:2 }))
    .expect(safe and status == "Rejected_Identity" and cur == prev)
    .then(act({ ...req("p_reserve","live"), dg:1 }))
    .expect(safe and status == "Rejected_Identity" and cur == prev)
    .then(go("p_reserve")).expect(safe and status == "Prepared")
  run duplicate_run = b6.then(delivered)
    .then(go("publish")).expect(safe and status == "Stale" and cur.link == 4 and cur == prev)
    .then(go("start")).expect(status == "Stale" and cur == prev)
    .then(go("c_reserve")).expect(status == "Stale" and cur == prev)
  run exhausted_run = b5.then(delivered).then(go("p_reserve"))
    .expect(safe and status == "Prepared" and cur.term == 3 and cur.charged == 5 and cur.link == 4)
    .then(go("p_reserve")).expect(status == "Frozen" and cur == prev)
  run exhausted_start_run = b2.then(toCall).then(go("call")).then(go("start"))
    .expect(safe and status == "Prepared" and cur.term == 3 and cur.charged == 2 and cur.link == 1)
    .then(go("publish")).expect(status == "Frozen" and cur == prev)
  run exhausted_child_run = b3.then(toChild).then(go("c_reserve"))
    .expect(safe and cur.term == 3 and cur.cterm == 3 and cur.charged == 3 and cur.cused == 0)
  run stop_run = b6.then(settled).then(go("cancel"))
    .expect(safe and cur.term == 5 and cur.link == 3 and cur.cterm == 1)
    .then(go("publish")).expect(safe and status == "Frozen" and cur.link == 3 and cur == prev)
    .then(go("p_reserve")).expect(status == "Frozen" and cur == prev)
  run late_run = b6.then(toChild).then(go("c_reserve")).then(go("c_dispatch")).then(go("cancel"))
    .expect(safe and cur.term == 5 and cur.cterm == 5 and cur.cact == 0 and cur.link == 2)
    .then(go("c_complete")).expect(safe and status == "Frozen" and cur == prev)
    .then(go("c_reserve")).expect(status == "Frozen" and cur == prev)
  run timeout_run = b6.then(p0).then(act({ ...req("p_reserve","live"), now:40 }))
    .expect(safe and cur.term == 4 and cur.pused == 1 and cur.charged == 1 and cur.clock == 40)
  run clock_run = b6.then(p0).then(go("p_reserve")).then(act({ ...req("call","live"), now:1 }))
    .expect(safe and cur.term == 4 and cur.link == 0 and cur.clock == prev.clock)
  run deadline_child_run = b6.then(toChild).then(go("c_reserve")).then(act({ ...req("c_dispatch","live"), now:40 }))
    .expect(safe and cur.term == 4 and cur.cterm == 4 and cur.link == 2)
  run cancel_flag_run = b6.then(toChild).then(act({ ...req("c_reserve","live"), cancel:true }))
    .expect(safe and cur.term == 5 and cur.cterm == 5 and cur.cused == 0)
  run failure_run = b6.then(toChild).then(cjob).then(go("c_reserve")).then(go("c_dispatch")).then(go("c_fail"))
    .expect(safe and cur.link == 3 and cur.lcause == 2 and cur.lsink == 0 and cur.cterm == 2)
    .then(go("publish")).expect(safe and cur.term == 2 and cur.link == 4 and cur.psink == 0)
    .then(go("p_reserve")).expect(status == "Frozen" and cur == prev)
  run parent_failure_run = b6.then(go("p_reserve")).then(go("p_dispatch")).then(go("p_fail"))
    .expect(safe and cur.term == 2 and cur.link == 0 and cur.pact == 0)
  run open_call_run = b6.then(toCall).then(go("p_dispatch"))
    .expect(safe and status == "Stale" and cur.pact == 1 and cur == prev)
    .then(go("p_reserve")).expect(status == "Stale" and cur == prev)
    .then(go("c_reserve")).expect(status == "Stale" and cur == prev)
  run poll_run = b6.then(go("poll")).expect(safe and status == "Idle" and cur == prev)
    .then(go("p_reserve")).expect(safe and status == "Prepared")
}
