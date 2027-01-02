// Partial publication-boundary model. This does not model runstate decisions,
// checksums, file-system durability, or constitute the required replay model.
// Invariant: an acknowledgement names the selected synchronized successor;
// an interrupted candidate is never selected before the rename boundary.
module publication {
  type State = {owner:int, head:int, pending:int, synced:bool, selected:bool, ack:int}
  type Input = {op:str, actor:int, expected:int}
  pure val empty = {owner:0, head:0, pending:0, synced:false, selected:false, ack:0}
  var cur: State
  var prev: State
  var inp: Input
  var outcome: str

  action init = all {
    cur' = empty, prev' = empty,
    inp' = {op:"init", actor:0, expected:0}, outcome' = "Init"
  }
  action apply(a) = {
    val own = cur.owner == a.actor and a.actor != 0
    val canStage = own and cur.pending == 0 and a.expected == cur.head and cur.head < 3
    val successor = if (a.op == "acquire" and cur.owner == 0 and a.actor != 0)
      { ...cur, owner:a.actor }
    else if (a.op == "stage" and canStage)
      { ...cur, pending:cur.head+1, synced:false, selected:false }
    else if (a.op == "sync" and own and cur.pending != 0 and not(cur.selected))
      { ...cur, synced:true }
    else if (a.op == "rename" and own and cur.pending != 0 and cur.synced and not(cur.selected))
      { ...cur, head:cur.pending, selected:true }
    else if (a.op == "ack" and own and cur.selected)
      { ...cur, ack:cur.head, pending:0, synced:false, selected:false }
    else if (a.op == "crash" and own)
      { ...cur, owner:0, pending:0, synced:false, selected:false }
    else cur
    all {prev'=cur, cur'=successor, inp'=a, outcome'=if (successor == cur) "Rejected" else "Applied"}
  }
  action go(op, actor, expected) = apply({op:op,actor:actor,expected:expected})
  action step = {
    nondet op = Set("acquire","stage","sync","rename","ack","crash").oneOf()
    nondet actor = 1.to(2).oneOf()
    nondet expected = 0.to(3).oneOf()
    go(op,actor,expected)
  }
  val safe = and {
    cur.head >= cur.ack, cur.head <= 3, cur.owner >= 0, cur.owner <= 2,
    cur.pending == 0 or cur.pending == cur.head + 1 or (cur.selected and cur.pending == cur.head),
    not(cur.selected) or (cur.synced and cur.pending == cur.head),
    cur.head == prev.head or (inp.op == "rename" and prev.synced and cur.head == prev.head + 1),
    cur.ack == prev.ack or (inp.op == "ack" and prev.selected and cur.ack == cur.head)
  }
  run before_rename_run = init.then(go("acquire",1,0)).then(go("stage",1,0))
    .then(go("sync",1,0)).then(go("crash",1,0)).expect(safe and cur.head == 0 and cur.ack == 0)
  run after_rename_run = init.then(go("acquire",1,0)).then(go("stage",1,0))
    .then(go("sync",1,0)).then(go("rename",1,0)).then(go("crash",1,0))
    .expect(safe and cur.head == 1 and cur.ack == 0)
  run stale_owner_run = init.then(go("acquire",1,0)).then(go("acquire",2,0))
    .then(go("stage",2,0)).expect(safe and outcome == "Rejected" and cur.head == 0)
  run acknowledged_run = init.then(go("acquire",1,0)).then(go("stage",1,0))
    .then(go("sync",1,0)).then(go("rename",1,0)).then(go("ack",1,0))
    .then(go("crash",1,0)).expect(safe and cur.head == 1 and cur.ack == 1)
  run stale_revision_run = init.then(go("acquire",1,0)).then(go("stage",1,0))
    .then(go("sync",1,0)).then(go("rename",1,0)).then(go("ack",1,0))
    .then(go("stage",1,0)).expect(safe and outcome == "Rejected" and cur.head == 1)
  run three_revisions_run = init.then(go("acquire",1,0))
    .then(go("stage",1,0)).then(go("sync",1,0)).then(go("rename",1,0)).then(go("ack",1,0))
    .then(go("stage",1,1)).then(go("sync",1,1)).then(go("rename",1,1)).then(go("ack",1,1))
    .then(go("stage",1,2)).then(go("sync",1,2)).then(go("rename",1,2)).then(go("ack",1,2))
    .expect(safe and cur.head == 3 and cur.ack == 3)
}
