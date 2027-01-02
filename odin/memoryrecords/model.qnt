// Independent finite model of workflow memory records. Two workflows own
// records with links, three file states, movable heads, tiny scan budgets and
// rolled back writes. The model never reads the implementation.
// odin/memoryrecords/replay drives the public production decisions from the
// decoded inputs and compares records, references, selection and status.
//
// A query charges every visited candidate before filtering. maxRows is 3 and
// maxWeight is 10. A head move stands for a later restore or undo and never
// creates a version.
module model {
  type Item = { id:int, wf:int, tm:int, wt:int, tag:int, link:int, files:int, current:int, high:int, rev:int }
  type State = { items:List[Item], refs:List[int] }
  type Input = { op:str, wf:int, id:int, link:int, mode:int, files:int, tm:int, wt:int, tag:int, limit:int }
  type Out = { s:State, st:str, picked:List[int] }
  type Walk = { seen:int, weight:int, picked:List[int], failed:bool }

  pure val maxRows = 3
  pure val maxWeight = 10

  var db: State
  var inp: Input
  var status: str
  var picked: List[int]

  pure def mk(op: str, wf: int, id: int, link: int, mode: int, files: int, tm: int, wt: int, tag: int, limit: int): Input =
    { op:op, wf:wf, id:id, link:link, mode:mode, files:files, tm:tm, wt:wt, tag:tag, limit:limit }
  pure def save(wf: int, link: int, files: int, tm: int, wt: int, tag: int): Input =
    mk("save", wf, 0, link, 0, files, tm, wt, tag, 0)
  pure def change(wf: int, id: int, link: int, mode: int, files: int): Input =
    mk("update", wf, id, link, mode, files, 0, 0, 1, 0)
  pure def query(wf: int, tag: int, limit: int): Input =
    mk("query", wf, 0, 0, 0, 0, 0, 0, tag, limit)

  pure def keepState(s: State, why: str): Out = { s:s, st:why, picked:List() }
  pure def present(s: State, id: int): bool = id >= 1 and id <= s.items.length()
  pure def linked(s: State, wf: int, link: int): bool =
    link == 0 or (present(s, link) and s.items[link - 1].wf == wf)

  pure def doSave(s: State, a: Input): Out =
    if (not(linked(s, a.wf, a.link))) keepState(s, "Link")
    else {
      val entry = { id:s.items.length() + 1, wf:a.wf, tm:a.tm, wt:a.wt, tag:a.tag, link:a.link, files:a.files, current:1, high:1, rev:1 }
      { s:{ ...s, items:s.items.append(entry) }, st:"Ok", picked:List() }
    }

  pure def doUpdate(s: State, a: Input): Out =
    if (not(present(s, a.id))) keepState(s, "NotFound")
    else {
      val old = s.items[a.id - 1]
      if (old.wf != a.wf) keepState(s, "Owner")
      else if (not(linked(s, a.wf, a.link))) keepState(s, "Link")
      else {
        val files = if (a.mode == 0) old.files else if (a.mode == 1) a.files else 0
        val revised = { ...old, link:a.link, files:files, tag:a.tag, current:old.high + 1, high:old.high + 1, rev:old.rev + 1 }
        { s:{ ...s, items:s.items.replaceAt(a.id - 1, revised) }, st:"Ok", picked:List() }
      }
    }

  pure def doRollback(s: State, a: Input): Out = {
    val out = doUpdate(s, a)
    keepState(s, if (out.st == "Ok") "RolledBack" else out.st)
  }

  pure def doMove(s: State, a: Input): Out =
    if (not(present(s, a.id)) or a.mode < 1 or a.mode > s.items[a.id - 1].high) keepState(s, "NotFound")
    else {
      val moved = { ...s.items[a.id - 1], current:a.mode }
      { s:{ ...s, items:s.items.replaceAt(a.id - 1, moved) }, st:"Moved", picked:List() }
    }

  pure def before(a: Item, b: Item): bool = a.tm > b.tm or (a.tm == b.tm and a.id > b.id)
  pure def insert(sorted: List[Item], x: Item): List[Item] = {
    val k = sorted.select(y => before(y, x)).length()
    sorted.slice(0, k).append(x).concat(sorted.slice(k, sorted.length()))
  }
  pure def ordered(items: List[Item], wf: int): List[Item] =
    items.foldl(List(), (acc, x) => if (x.wf == wf) insert(acc, x) else acc)

  pure def visit(w: Walk, x: Item, a: Input): Walk =
    if (w.failed or w.picked.length() >= a.limit) w
    else if (w.seen >= maxRows or x.wt > maxWeight - w.weight) { ...w, failed:true }
    else {
      val hit = a.tag == 0 or x.tag == a.tag
      { seen:w.seen + 1, weight:w.weight + x.wt, picked:(if (hit) w.picked.append(x.id) else w.picked), failed:false }
    }

  pure def doQuery(s: State, a: Input): Out = {
    val w = ordered(s.items, a.wf).foldl({ seen:0, weight:0, picked:List(), failed:false }, (acc, x) => visit(acc, x, a))
    if (w.failed) keepState(s, "Limit")
    else { s:{ ...s, refs:s.refs.concat(w.picked) }, st:"Ok", picked:w.picked }
  }

  pure def advance(s: State, a: Input): Out =
    if (a.op == "save") doSave(s, a)
    else if (a.op == "update") doUpdate(s, a)
    else if (a.op == "rollback") doRollback(s, a)
    else if (a.op == "move") doMove(s, a)
    else if (a.op == "query") doQuery(s, a)
    else keepState(s, "Invalid")

  action init = all {
    db' = { items:List(), refs:List() },
    inp' = mk("init", 0, 0, 0, 0, 0, 0, 0, 0, 0),
    status' = "Init",
    picked' = List(),
  }

  action perform(a: Input): bool = {
    val r = advance(db, a)
    all {
      db' = r.s,
      inp' = a,
      status' = r.st,
      picked' = r.picked,
    }
  }

  action saveRecord = {
    nondet wf = oneOf(Set(1, 2))
    nondet link = oneOf(Set(0, 1, 2))
    nondet files = oneOf(Set(0, 1, 2))
    nondet tm = oneOf(Set(1, 2, 3))
    nondet wt = oneOf(Set(2, 4, 6))
    nondet tag = oneOf(Set(1, 2))
    all {
      db.items.length() < 5,
      perform(save(wf, link, files, tm, wt, tag)),
    }
  }
  action updateRecord = {
    nondet wf = oneOf(Set(1, 2))
    nondet id = oneOf(Set(1, 2, 3))
    nondet link = oneOf(Set(0, 1, 2))
    nondet mode = oneOf(Set(0, 1, 2))
    nondet files = oneOf(Set(1, 2))
    nondet commits = oneOf(Set(true, false))
    perform({ ...change(wf, id, link, mode, files), op:(if (commits) "update" else "rollback") })
  }
  action moveHead = {
    nondet id = oneOf(Set(1, 2))
    nondet version = oneOf(Set(1, 2, 3))
    perform(mk("move", 0, id, 0, version, 0, 0, 0, 0, 0))
  }
  action queryRecords = {
    nondet wf = oneOf(Set(1, 2))
    nondet tag = oneOf(Set(0, 1, 2))
    nondet limit = oneOf(Set(1, 2, 3))
    all {
      db.refs.length() < 40,
      perform(query(wf, tag, limit)),
    }
  }
  action step = any { saveRecord, updateRecord, moveHead, queryRecords }

  val safe = db.items.indices().forall(i => {
    val x = db.items[i]
    x.id == i + 1 and x.current >= 1 and x.current <= x.high and x.rev >= x.high and linked(db, x.wf, x.link)
  })

  run success_run = init
    .then(perform(save(1, 0, 1, 1, 2, 1)))
    .then(perform(change(1, 1, 1, 1, 2)))
    .then(perform(query(1, 0, 3)))
    .expect(status == "Ok" and db.refs == List(1))
  run owner_run = init
    .then(perform(save(1, 0, 1, 1, 2, 1)))
    .then(perform(change(2, 1, 0, 0, 1)))
    .expect(status == "Owner" and db.items[0].rev == 1)
  run link_run = init
    .then(perform(save(1, 0, 0, 1, 2, 1)))
    .then(perform(save(2, 1, 0, 1, 2, 1)))
    .expect(status == "Link" and db.items.length() == 1)
  run missing_run = init
    .then(perform(change(1, 1, 0, 0, 1)))
    .expect(status == "NotFound")
  run keep_files_run = init
    .then(perform(save(1, 0, 2, 1, 2, 1)))
    .then(perform(change(1, 1, 0, 0, 1)))
    .expect(status == "Ok" and db.items[0].files == 2)
  run clear_files_run = init
    .then(perform(save(1, 0, 2, 1, 2, 1)))
    .then(perform(change(1, 1, 0, 2, 1)))
    .expect(status == "Ok" and db.items[0].files == 0)
  run high_water_run = init
    .then(perform(save(1, 0, 0, 1, 2, 1)))
    .then(perform(change(1, 1, 0, 0, 1)))
    .then(perform(mk("move", 0, 1, 0, 1, 0, 0, 0, 0, 0)))
    .then(perform(change(1, 1, 0, 0, 1)))
    .expect(status == "Ok" and db.items[0].current == 3)
  run tie_run = init
    .then(perform(save(1, 0, 0, 2, 2, 1)))
    .then(perform(save(1, 0, 0, 2, 2, 1)))
    .then(perform(save(1, 0, 0, 1, 2, 1)))
    .then(perform(query(1, 0, 3)))
    .expect(picked == List(2, 1, 3))
  run filtered_budget_run = init
    .then(perform(save(1, 0, 0, 1, 6, 1)))
    .then(perform(save(1, 0, 0, 2, 6, 2)))
    .then(perform(query(1, 1, 3)))
    .expect(status == "Limit" and db.refs == List())
  run rows_budget_run = init
    .then(perform(save(1, 0, 0, 1, 2, 1)))
    .then(perform(save(1, 0, 0, 1, 2, 1)))
    .then(perform(save(1, 0, 0, 1, 2, 1)))
    .then(perform(save(1, 0, 0, 1, 2, 1)))
    .then(perform(query(1, 2, 3)))
    .expect(status == "Limit")
  run early_stop_run = init
    .then(perform(save(1, 0, 0, 1, 6, 1)))
    .then(perform(save(1, 0, 0, 2, 6, 1)))
    .then(perform(query(1, 0, 1)))
    .expect(status == "Ok" and picked == List(2))
  run rollback_run = init
    .then(perform(save(1, 0, 1, 1, 2, 1)))
    .then(perform({ ...change(1, 1, 0, 2, 1), op:"rollback" }))
    .expect(status == "RolledBack" and db.items[0].files == 1)
}
