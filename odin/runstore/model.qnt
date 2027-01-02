// One literal step, one ticket, two contending clients. The companion
// publication.qnt explores the internal sync, rename and acknowledgement cuts.
module model {
  type View = { owner:int, head:int, phase:str, attempt:int, receipt:str,
    receiptRev:int, launches:int, uncertain:int, acknowledged:int, lost:bool, proposed:int,
    // A release after a selection failed on this owner. It stays until close
    // reports it; a fresh acquisition starts clean.
    dirty:bool }
  type Input = { op:str, actor:int, expected:int }
  var prev: View
  var cur: View
  var inp: Input
  var outcome: str
  pure val empty = { owner:0, head:0, phase:"Missing", attempt:0, receipt:"Absent",
    receiptRev:0, launches:0, uncertain:0, acknowledged:0, lost:false, proposed:0, dirty:false }
  action init = all {
    prev'=empty, cur'=empty, inp'={op:"init",actor:0,expected:0}, outcome'="Init"
  }
  pure def advance(v: View, op: str, actor: int): View = {
    val rev = v.head + 1
    if (op == "acquire") { ...v, owner:actor, dirty:false }
    else if (op == "close") { ...v, owner:0, dirty:false }
    else if (op == "create") { ...v, head:1, phase:"Ready", acknowledged:1, proposed:0 }
    else if (op == "reserve") { ...v, head:rev, phase:"Reserved", attempt:1, acknowledged:rev, proposed:0 }
    // The reservation is selected and acknowledged; only its cleanup failed.
    else if (op == "lateFail") { ...v, head:rev, phase:"Reserved", attempt:1, acknowledged:rev, proposed:0, dirty:true }
    else if (op == "loseAck") { ...v, head:rev, phase:"Reserved", attempt:1, owner:0, lost:true, proposed:rev }
    else if (op == "loseAckMiss") { ...v, owner:0, lost:true, proposed:rev }
    else if (op == "resolve") { ...v, owner:0, acknowledged:v.head, lost:false, proposed:0 }
    else if (op == "dispatch") { ...v, head:rev, phase:"Dispatched", launches:v.launches+1, acknowledged:rev, proposed:0 }
    else if (op == "complete") { ...v, head:rev, phase:"Failed", receipt:"Failure", receiptRev:rev, acknowledged:rev, proposed:0 }
    else if (op == "completeOk") { ...v, head:rev, phase:"Succeeded", receipt:"Success", receiptRev:rev, acknowledged:rev, proposed:0 }
    else if (op == "takeover")
        if (v.phase == "Reserved")
          { ...v, owner:actor, head:rev, attempt:v.attempt+1, acknowledged:rev }
        else if (v.phase == "Dispatched")
          { ...v, owner:actor, head:rev, phase:"Ambiguous", receipt:"Uncertain", uncertain:1, receiptRev:rev, acknowledged:rev }
        else { ...v, owner:actor }
    else v
  }
  action go(op, actor, expected) = {
    val newState = advance(cur,op,actor)
    all {
      prev'=cur, inp'={op:op,actor:actor,expected:expected}, cur'=newState,
      outcome'=if (op == "contend") "Busy" else if (op == "stale" or op == "late") "Stale"
        else if (op == "damage") "Corrupt" else if (op == "beforeSelect") "Not_Selected"
        else if (op == "resolve") (if (cur.proposed > cur.head) "Not_Selected" else "Selected")
        else if (op == "loseAck" or op == "loseAckMiss") "Lost"
        else if (op == "close" and cur.dirty) "CleanupIO"
        else "Ok"
    }
  }
  action step = {
    nondet actor = Set(1,2).oneOf()
    nondet k = 0.to(9).oneOf()
    val other = 3-cur.owner
    if (cur.owner == 0) {
      if (cur.lost) go("resolve",actor,cur.head)
      else if (cur.head == 0) go("acquire",actor,0)
      else go("takeover",actor,cur.head)
    } else if (k == 0) go("contend",other,cur.head)
    else if (cur.head == 0) go("create",cur.owner,0)
    else if (k == 1) go("damage",cur.owner,cur.head)
    else if (k == 2) go("inspect",cur.owner,cur.head)
    else if (cur.phase == "Ready") {
      if (k < 4) go("beforeSelect",cur.owner,cur.head)
      else if (k == 4) go("loseAckMiss",cur.owner,cur.head)
      else if (k < 6) go("loseAck",cur.owner,cur.head)
      else if (k == 6) go("lateFail",cur.owner,cur.head)
      else go("reserve",cur.owner,cur.head)
    } else if (cur.phase == "Reserved") {
      if (k < 6 and cur.attempt < 4) go("close",cur.owner,cur.head)
      else if (k == 6) go("stale",cur.owner,cur.head-1)
      else go("dispatch",cur.owner,cur.head)
    } else if (cur.phase == "Dispatched") {
      if (k < 5) go("close",cur.owner,cur.head)
      else if (k < 7) go("late",cur.owner,cur.head)
      else if (k == 7) go("completeOk",cur.owner,cur.head)
      else go("complete",cur.owner,cur.head)
    } else if (k == 3) go("close",cur.owner,cur.head)
    else go("inspect",cur.owner,cur.head)
  }
  val safe = and {
    cur.owner >= 0, cur.owner <= 2,
    cur.head >= prev.head, cur.head <= prev.head+1,
    cur.acknowledged <= cur.head,
    cur.owner != 0 or not(cur.dirty),
    not(prev.dirty) or inp.op == "close" or cur.dirty,
    inp.op != "lateFail" or (cur.dirty and cur.acknowledged == cur.head and cur.head == prev.head+1),
    (outcome == "CleanupIO") == (inp.op == "close" and prev.dirty),
    cur.lost == (cur.proposed > cur.acknowledged),
    cur.proposed == 0 or cur.proposed == cur.head or cur.proposed == cur.head+1,
    not(cur.lost) or (cur.owner == 0 and (cur.phase == "Reserved" or cur.phase == "Ready") and (cur.proposed == cur.head or cur.proposed == cur.head+1)),
    cur.attempt >= prev.attempt, cur.attempt <= 4,
    cur.launches <= 1, cur.launches == prev.launches or
      (inp.op == "dispatch" and prev.phase == "Reserved" and inp.expected == prev.head),
    (cur.receipt != "Absent") == (cur.phase == "Failed" or cur.phase == "Ambiguous" or cur.phase == "Succeeded"),
    (cur.uncertain == 1) == (cur.phase == "Ambiguous"),
    cur.receiptRev == 0 or cur.receiptRev == cur.head,
    prev.receipt == "Absent" or (prev.receipt == cur.receipt and cur.head == prev.head),
    not(Set("Stale","Corrupt","Busy","Not_Selected").contains(outcome)) or cur == prev or
      (inp.op == "resolve" and cur.head == prev.head and cur.phase == prev.phase and
       cur.attempt == prev.attempt and cur.receipt == prev.receipt and cur.launches == prev.launches and
       cur.uncertain == prev.uncertain and not(cur.lost) and cur.acknowledged == cur.head and cur.proposed == 0)
  }
  run finish_run = init
    .then(go("acquire",1,0))
    .expect(safe)
    .then(go("contend",2,0))
    .expect(safe)
    .then(go("create",1,0))
    .expect(safe)
    .then(go("beforeSelect",1,1))
    .expect(safe)
    .then(go("reserve",1,1))
    .expect(safe)
    .then(go("stale",1,1))
    .expect(safe)
    .then(go("dispatch",1,2))
    .expect(safe)
    .then(go("late",1,3))
    .expect(safe)
    .then(go("complete",1,3))
    .expect(safe)
    .then(go("inspect",1,4))
    .expect(safe)
    .expect(safe and cur.head == 4 and cur.phase == "Failed")
  run interrupted_run = init
    .then(go("acquire",1,0))
    .expect(safe)
    .then(go("create",1,0))
    .expect(safe)
    .then(go("loseAck",1,1))
    .expect(safe)
    .then(go("resolve",2,2))
    .expect(safe)
    .then(go("takeover",1,2))
    .expect(safe)
    .then(go("dispatch",1,3))
    .expect(safe)
    .then(go("complete",1,4))
    .expect(safe)
    .expect(safe and cur.head == 5 and cur.phase == "Failed")
  run replace_run = init
    .then(go("acquire",1,0))
    .expect(safe)
    .then(go("create",1,0))
    .expect(safe)
    .then(go("reserve",1,1))
    .expect(safe)
    .then(go("close",1,2))
    .expect(safe)
    .then(go("takeover",2,2))
    .expect(safe)
    .then(go("dispatch",2,3))
    .expect(safe)
    .then(go("close",2,4))
    .expect(safe)
    .then(go("takeover",1,4))
    .expect(safe)
    .then(go("inspect",1,5))
    .expect(safe)
    .expect(safe and cur.head == 5 and cur.phase == "Ambiguous")
  run missed_run = init
    .then(go("acquire",1,0))
    .expect(safe)
    .then(go("create",1,0))
    .expect(safe)
    .then(go("loseAckMiss",1,1))
    .expect(safe)
    .then(go("resolve",2,1))
    .expect(safe)
    .then(go("takeover",1,1))
    .expect(safe)
    .then(go("reserve",1,1))
    .expect(safe)
    .then(go("dispatch",1,2))
    .expect(safe)
    .then(go("completeOk",1,3))
    .expect(safe)
    .then(go("inspect",1,4))
    .expect(safe)
    .expect(safe and cur.head == 4 and cur.phase == "Succeeded" and cur.proposed == 0)
  run succeeded_run = init
    .then(go("acquire",1,0))
    .expect(safe)
    .then(go("create",1,0))
    .expect(safe)
    .then(go("reserve",1,1))
    .expect(safe)
    .then(go("dispatch",1,2))
    .expect(safe)
    .then(go("completeOk",1,3))
    .expect(safe)
    .then(go("inspect",1,4))
    .expect(safe)
    .expect(safe and cur.head == 4 and cur.phase == "Succeeded")
  run cleanup_run = init
    .then(go("acquire",1,0))
    .expect(safe)
    .then(go("create",1,0))
    .expect(safe)
    .then(go("lateFail",1,1))
    .expect(safe)
    .then(go("dispatch",1,2))
    .expect(safe)
    .then(go("close",1,3))
    .expect(safe and outcome == "CleanupIO")
    .then(go("takeover",2,3))
    .expect(safe and not(cur.dirty))
    .then(go("close",2,4))
    .expect(safe and outcome == "Ok")
    .expect(safe and cur.head == 4 and cur.phase == "Ambiguous")
  // A cancelled append leaves its staging file, so the failing append has one
  // more release before the directory.
  run pending_cleanup_run = init
    .then(go("acquire",1,0))
    .expect(safe)
    .then(go("create",1,0))
    .expect(safe)
    .then(go("beforeSelect",1,1))
    .expect(safe and outcome == "Not_Selected" and cur.head == 1 and cur.phase == "Ready")
    .then(go("lateFail",1,1))
    .expect(safe and cur.head == 2 and cur.phase == "Reserved" and cur.acknowledged == 2 and cur.dirty)
    .then(go("dispatch",1,2))
    .expect(safe and cur.head == 3 and cur.dirty)
    .then(go("close",1,3))
    .expect(safe and outcome == "CleanupIO")
    .then(go("takeover",2,3))
    .expect(safe and not(cur.dirty) and cur.head == 4 and cur.phase == "Ambiguous" and cur.uncertain == 1)
    .then(go("close",2,4))
    .expect(safe and outcome == "Ok")
  run terminal_run = init
    .then(go("acquire",1,0))
    .expect(safe)
    .then(go("create",1,0))
    .expect(safe)
    .then(go("reserve",1,1))
    .expect(safe)
    .then(go("dispatch",1,2))
    .expect(safe)
    .then(go("complete",1,3))
    .expect(safe)
    .then(go("close",1,4))
    .expect(safe)
    .then(go("takeover",2,4))
    .expect(safe)
    .then(go("damage",2,4))
    .expect(safe)
    .then(go("inspect",2,4))
    .expect(safe)
    .expect(safe and cur.head == 4 and cur.phase == "Failed")
}
