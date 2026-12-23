// Independent finite model of one `noko node list|search` request. It never
// reads the implementation. odin/nodecatalog/replay drives the public
// production decisions with each input and compares the state after each step.
//
// ID codes in byte order: 0 agent, 1 fail, 2 literal, 3 pass, 4 tools/mail,
// 5 zeta. Query codes: 0 empty, 1 ass, 2 a, 3 mail, 4 ail, 5 Pass.
// Source bits: 1 builtin, 2 user, 4 project, 8 store, 16 registry.
// verb: 0 list, 1 search. scope: 0 auto, 1 user, 2 project. side: 0 user, 1 project.
module model {
  type Row = { id:int, mask:int, exec:bool }
  type State = {
    phase:str, err:str, verb:int, scope:int, query:int,
    rows:List[Row], seen:List[int], sides:List[bool]
  }
  type Input = { op:str, a:int, b:int, c:int }

  pure val idle: State = {
    phase:"Idle", err:"None", verb:0, scope:0, query:0,
    rows:List(), seen:List(), sides:List(false, false)
  }

  var cur: State
  var inp: Input

  pure def mk(op: str, a: int, b: int, c: int): Input = { op:op, a:a, b:b, c:c }

  pure def matchSet(q: int): Set[int] =
    if (q == 0 or q == 2) Set(0, 1, 2, 3, 4, 5)
    else if (q == 1) Set(3)
    else if (q == 3) Set(4)
    else if (q == 4) Set(1, 4)
    else Set()

  pure def selects(sc: int, side: int): bool = sc == 0 or sc == side + 1
  pure def hasBit(mask: int, bit: int): bool = (mask / bit) % 2 == 1
  pure def mkRow(id: int, mask: int): Row = { id:id, mask:mask, exec:hasBit(mask, 1) }

  pure def inserted(rows: List[Row], id: int, bit: int): List[Row] =
    if (rows.indices().exists(i => rows[i].id == id))
      rows.foldl(List(), (acc, r) => acc.append(
        if (r.id == id and not(hasBit(r.mask, bit))) mkRow(id, r.mask + bit) else r))
    else
      rows.select(r => r.id < id).append(mkRow(id, bit)).concat(rows.select(r => r.id > id))

  pure def mergeRow(s: State, id: int, bit: int): State =
    if (s.phase != "Collecting" or not(matchSet(s.query).contains(id))) s
    else { ...s, rows:inserted(s.rows, id, bit) }

  pure def refused(s: State, code: str): State =
    if (s.phase != "Collecting") s
    else { ...s, phase:"Failed", err:code, rows:List(), seen:List() }

  pure def started(a: Input): State =
    val refresh = a.c % 2 == 1
    { ...idle, verb:a.a, scope:a.b, query:a.c / 2,
      sides:List(selects(a.b, 0), selects(a.b, 1)),
      phase:if (refresh) "Failed" else "Collecting",
      err:if (refresh) "Refresh_Unsupported" else "None" }

  pure def recorded(s: State, bits: int, id: int): State =
    if (s.verb != 0) s
    else if (not(hasBit(bits, 1)) or hasBit(bits, 2)) refused(s, "Invalid_Record")
    else if (not(hasBit(bits, 4))) s
    else if (not(hasBit(bits, 8))) refused(s, "Invalid_Record")
    else mergeRow(s, id, 8)

  // The first package with a name and directory wins before the query guard.
  pure def packaged(s: State, name: int, directory: int, id: int): State =
    val key = name * 10 + directory
    val marked = { ...s, seen:s.seen.append(key) }
    if (s.phase != "Collecting" or s.seen.indices().exists(i => s.seen[i] == key)) s
    else if (s.query == 0 or (s.query == 3 and name == 0)) mergeRow(marked, id, 16)
    else marked

  pure def advance(s: State, a: Input): State =
    if (a.op == "start") (if (s.phase == "Idle") started(a) else s)
    else if (a.op == "builtin") mergeRow(s, List(2, 3, 1, 0)[a.a], 1)
    else if (a.op == "declare") (if (selects(s.scope, a.a)) mergeRow(s, a.b, if (a.a == 0) 2 else 4) else s)
    else if (a.op == "store")
      (if (selects(s.scope, a.a) and s.verb == 0 and a.b == 1) refused(s, "Store_Unsupported") else s)
    else if (a.op == "record") recorded(s, a.a, a.b)
    else if (a.op == "pkg") packaged(s, a.a, a.b, a.c)
    else if (a.op == "broken") refused(s, if (a.a == 0) "Invalid_Workflow" else "Unsafe_Path")
    else if (a.op == "finish") (if (s.phase == "Collecting") { ...s, phase:"Complete" } else s)
    else if (a.op == "reset") idle
    else s

  action init = all { cur' = idle, inp' = mk("init", 0, 0, 0) }
  action act(a: Input): bool = all { cur' = advance(cur, a), inp' = a }

  action step = {
    nondet k = 0.to(9).oneOf()
    nondet two = 0.to(1).oneOf()
    nondet other = 0.to(1).oneOf()
    nondet sc = 0.to(2).oneOf()
    nondet id = 0.to(5).oneOf()
    nondet qc = 0.to(11).oneOf()
    nondet bits = 0.to(15).oneOf()
    act(
      if (k == 0) mk("start", two, sc, qc)
      else if (k == 1) mk("builtin", id % 4, 0, 0)
      else if (k == 2) mk("declare", two, id, 0)
      else if (k == 3) mk("store", two, other, 0)
      else if (k == 4) mk("record", bits, id, 0)
      else if (k == 5) mk("pkg", two, other, id)
      else if (k == 6) mk("broken", two, 0, 0)
      else if (k == 7) mk("finish", 0, 0, 0)
      else if (k == 8) mk("reset", 0, 0, 0)
      else mk("declare", other, id, 0)
    )
  }

  val safe = and {
    cur.rows.indices().forall(i => i == 0 or cur.rows[i - 1].id < cur.rows[i].id),
    cur.rows.indices().forall(i => matchSet(cur.query).contains(cur.rows[i].id)),
    cur.rows.indices().forall(i => cur.rows[i].exec == hasBit(cur.rows[i].mask, 1)),
    (cur.phase == "Failed" or cur.phase == "Idle") implies cur.rows == List(),
    (cur.phase == "Failed") == (cur.err != "None"),
    cur.seen.indices().forall(i => cur.seen.indices().forall(j => i == j or cur.seen[i] != cur.seen[j]))
  }

  pure def ids(s: State): List[int] = s.rows.foldl(List(), (acc, r) => acc.append(r.id))

  action listAll = init.then(act(mk("start", 0, 0, 0)))

  run ordered_merge_run = listAll
    .then(act(mk("declare", 1, 5, 0))).then(act(mk("declare", 0, 4, 0)))
    .then(act(mk("builtin", 1, 0, 0))).then(act(mk("builtin", 3, 0, 0)))
    .then(act(mk("declare", 0, 0, 0))).then(act(mk("declare", 1, 0, 0)))
    .then(act(mk("finish", 0, 0, 0)))
    .expect(safe and cur.phase == "Complete" and ids(cur) == List(0, 3, 4, 5) and cur.rows[0].mask == 7)
  run metadata_run = listAll.then(act(mk("declare", 0, 4, 0)))
    .expect(safe and not(cur.rows[0].exec))
  run user_scope_run = init.then(act(mk("start", 0, 1, 0)))
    .then(act(mk("declare", 1, 5, 0))).then(act(mk("store", 1, 1, 0))).then(act(mk("declare", 0, 4, 0)))
    .expect(safe and ids(cur) == List(4) and cur.phase == "Collecting")
  run project_scope_run = init.then(act(mk("start", 0, 2, 0)))
    .then(act(mk("declare", 0, 5, 0))).then(act(mk("declare", 1, 4, 0)))
    .expect(safe and ids(cur) == List(4))
  run query_run = init.then(act(mk("start", 1, 0, 2)))
    .then(act(mk("builtin", 0, 0, 0))).then(act(mk("builtin", 1, 0, 0))).then(act(mk("builtin", 2, 0, 0)))
    .expect(safe and ids(cur) == List(3))
  run case_miss_run = init.then(act(mk("start", 1, 0, 10))).then(act(mk("builtin", 1, 0, 0)))
    .then(act(mk("finish", 0, 0, 0)))
    .expect(safe and cur.phase == "Complete" and cur.rows == List())
  run package_guard_run = init.then(act(mk("start", 1, 0, 6)))
    .then(act(mk("pkg", 0, 0, 4))).then(act(mk("pkg", 1, 0, 4))).then(act(mk("pkg", 0, 1, 3)))
    .then(act(mk("pkg", 0, 0, 5)))
    .expect(safe and ids(cur) == List(4) and cur.seen == List(0, 10, 1))
  run package_substring_run = init.then(act(mk("start", 1, 0, 8))).then(act(mk("pkg", 0, 0, 1)))
    .expect(safe and cur.rows == List())
  run package_all_run = listAll.then(act(mk("pkg", 1, 0, 5))).then(act(mk("pkg", 1, 0, 4)))
    .expect(safe and ids(cur) == List(5))
  run store_refusal_run = listAll.then(act(mk("builtin", 1, 0, 0))).then(act(mk("store", 0, 0, 0)))
    .then(act(mk("store", 1, 1, 0))).then(act(mk("declare", 0, 4, 0))).then(act(mk("finish", 0, 0, 0)))
    .expect(safe and cur.phase == "Failed" and cur.err == "Store_Unsupported")
  run search_ignores_store_run = init.then(act(mk("start", 1, 0, 0)))
    .then(act(mk("store", 0, 1, 0))).then(act(mk("record", 0, 4, 0))).then(act(mk("builtin", 1, 0, 0)))
    .expect(safe and ids(cur) == List(3))
  run record_enabled_run = listAll.then(act(mk("record", 13, 4, 0)))
    .then(act(mk("record", 1, 5, 0)))
    .expect(safe and ids(cur) == List(4) and cur.rows[0].mask == 8)
  run record_undecoded_run = listAll.then(act(mk("record", 0, 4, 0)))
    .expect(safe and cur.err == "Invalid_Record")
  run record_stale_run = listAll.then(act(mk("record", 3, 4, 0)))
    .expect(safe and cur.err == "Invalid_Record")
  run record_unadmitted_run = listAll.then(act(mk("record", 5, 4, 0)))
    .expect(safe and cur.err == "Invalid_Record")
  run refresh_run = init.then(act(mk("start", 0, 0, 1))).then(act(mk("builtin", 1, 0, 0)))
    .expect(safe and cur.err == "Refresh_Unsupported" and cur.rows == List())
  run recovery_run = listAll.then(act(mk("builtin", 1, 0, 0))).then(act(mk("pkg", 0, 0, 4)))
    .then(act(mk("broken", 0, 0, 0))).then(act(mk("reset", 0, 0, 0)))
    .then(act(mk("start", 0, 0, 0))).then(act(mk("builtin", 1, 0, 0))).then(act(mk("finish", 0, 0, 0)))
    .expect(safe and cur.phase == "Complete" and ids(cur) == List(3) and cur.seen == List())
  run unsafe_path_run = listAll.then(act(mk("builtin", 0, 0, 0))).then(act(mk("broken", 1, 0, 0)))
    .expect(safe and cur.err == "Unsafe_Path")
}
