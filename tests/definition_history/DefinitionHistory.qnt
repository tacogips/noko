// Audit history of two independent workflows with edits, cursor movement,
// cleanup, ordinary publication, deletion, reopen, denial, damage and page
// limits. The history answer here is written independently of production.
module definitionHistory {
  type Flow = { branch: List[int], index: int, revision: int }
  type Entry = { key: str, id: int, version: int, op: str }
  type Row = { id: int, version: int, op: str, retained: bool }
  type Observation = {
    name: str, wf: str, kind: str, limit: int, allowed: bool,
    removed: List[int], status: str, rows: List[Row]
  }

  var flows: str -> Flow
  var entries: List[Entry]
  var commits: int
  var damaged: bool
  var observed: Observation

  pure def observation(name: str, wf: str, kind: str, limit: int, allowed: bool,
      removed: List[int], status: str, rows: List[Row]): Observation =
    { name: name, wf: wf, kind: kind, limit: limit, allowed: allowed,
      removed: removed, status: status, rows: rows }

  pure def quiet(name: str, wf: str): Observation =
    observation(name, wf, "", 0, true, List(), "Applied", List())

  // entries is newest first.
  pure def pageOf(source: List[Entry], wf: str, branch: List[int], limit: int): List[Row] =
    source.foldl(List(), (page, e) =>
      if (e.key == wf and page.length() < limit)
        page.append({ id: e.id, version: e.version, op: e.op,
          retained: branch.indices().exists(i => branch[i] == e.version) })
      else page)

  action init = all {
    flows' = Map("a" -> { branch: List(1), index: 0, revision: 1 },
      "b" -> { branch: List(1), index: 0, revision: 1 }),
    entries' = List(),
    commits' = 0,
    damaged' = false,
    observed' = quiet("init", "a"),
  }

  action applyMove(wf: str, kind: str): bool =
    val f = flows.get(wf)
    val fresh = f.revision + 1
    val index = if (kind == "Undo") f.index - 1 else f.index + 1
    val branch = if (kind == "Update") f.branch.slice(0, f.index + 1).append(fresh) else f.branch
    val op = if (kind == "Update") "edit" else if (kind == "Undo") "undo" else "redo"
    all {
      f.branch.length() > 0,
      kind != "Undo" or f.index > 0,
      kind != "Redo" or f.index + 1 < f.branch.length(),
      flows' = flows.set(wf, { branch: branch, index: index, revision: fresh }),
      entries' = List({ key: wf, id: commits + 1, version: branch[index], op: op }).concat(entries),
      commits' = commits + 1,
      damaged' = damaged,
      observed' = observation("move", wf, kind, 0, true, List(), "Applied", List()),
    }

  // Cleanup removes every entry except the base and the cursor.
  action cleanupBranch(wf: str): bool =
    val f = flows.get(wf)
    val removed = f.branch.indices().filter(i => i != 0 and i != f.index).size()
    val gone = f.branch.indices().filter(i => i != 0 and i != f.index)
    val removedList = range(0, f.branch.length()).foldl(List(), (out, i) =>
      if (gone.contains(i)) out.append(f.branch[i]) else out)
    val kept = range(0, f.branch.length()).foldl(List(), (out, i) =>
      if (gone.contains(i)) out else out.append(f.branch[i]))
    val cursor = if (f.index == 0) 0 else 1
    val fresh = f.revision + 1
    all {
      f.branch.length() > 0,
      removed > 0,
      flows' = flows.set(wf, { branch: kept, index: cursor, revision: fresh }),
      entries' = List({ key: wf, id: commits + 1, version: f.branch[f.index], op: "retention" }).concat(entries),
      commits' = commits + 1,
      damaged' = damaged,
      observed' = observation("cleanup", wf, "", 0, true, removedList, "Applied", List()),
    }

  action ordinaryReset(wf: str): bool =
    val fresh = flows.get(wf).revision + 1
    all {
      flows' = flows.set(wf, { branch: List(fresh), index: 0, revision: fresh }),
      entries' = entries, commits' = commits + 1, damaged' = damaged,
      observed' = quiet("reset", wf),
    }

  action removeWorkflow(wf: str): bool =
    val fresh = flows.get(wf).revision + 1
    all {
      flows' = flows.set(wf, { branch: List(), index: 0, revision: fresh }),
      entries' = entries, commits' = commits + 1, damaged' = damaged,
      observed' = quiet("remove", wf),
    }

  // The first publication of an untouched workflow records its seed.
  action seedWorkflow(wf: str): bool =
    val f = flows.get(wf)
    all {
      f.revision == 1,
      f.branch.length() == 1,
      not(entries.indices().exists(i => entries[i].key == wf)),
      flows' = flows,
      entries' = List({ key: wf, id: commits + 1, version: 1, op: "seed" }).concat(entries),
      commits' = commits + 1,
      damaged' = damaged,
      observed' = observation("publish", wf, "seed", 0, true, List(), "Applied", List()),
    }

  // A patch, restore or force publication starts a new branch with its event.
  action publishBranch(wf: str, kind: str): bool =
    val f = flows.get(wf)
    val fresh = f.revision + 1
    val op = if (kind == "patch") "edit" else kind
    all {
      f.branch.length() > 0,
      flows' = flows.set(wf, { branch: List(fresh), index: 0, revision: fresh }),
      entries' = List({ key: wf, id: commits + 1, version: fresh, op: op }).concat(entries),
      commits' = commits + 1,
      damaged' = damaged,
      observed' = observation("publish", wf, kind, 0, true, List(), "Applied", List()),
    }

  action reopenStore: bool = all {
    flows' = flows, entries' = entries, commits' = commits, damaged' = damaged,
    observed' = quiet("reopen", "a"),
  }

  action damageStore: bool = all {
    flows' = flows, entries' = entries, commits' = commits, damaged' = true,
    observed' = quiet("damage", "a"),
  }

  action askHistory(wf: str, limit: int, allowed: bool): bool =
    val status =
      if (not(allowed)) "Denied"
      else if (limit < 0 or limit > 1000) "InvalidLimit"
      else if (damaged) "Damaged"
      else "Selected"
    val rows = if (status == "Selected") pageOf(entries, wf, flows.get(wf).branch, limit) else List()
    all {
      flows' = flows, entries' = entries, commits' = commits, damaged' = damaged,
      observed' = observation("ask", wf, "", limit, allowed, List(), status, rows),
    }

  action step =
    nondet wf = Set("a", "b").oneOf()
    nondet kind = Set("Update", "Undo", "Redo").oneOf()
    nondet limit = Set(-1, 0, 1, 2, 1000, 1001).oneOf()
    nondet allowed = Set(true, true, false).oneOf()
    nondet branching = Set("patch", "restore", "force").oneOf()
    any {
      seedWorkflow(wf),
      publishBranch(wf, branching),
      applyMove(wf, kind),
      cleanupBranch(wf),
      ordinaryReset(wf),
      removeWorkflow(wf),
      reopenStore,
      damageStore,
      askHistory(wf, limit, allowed),
    }

  val safe = and {
    entries.indices().forall(i => i == 0 or entries[i].id < entries[i - 1].id),
    observed.status != "Selected" or observed.rows.length() <= observed.limit,
    observed.name != "ask" or observed.status == "Selected" or observed.rows.length() == 0,
  }

  run retained_redo_run =
    init
      .then(applyMove("a", "Update"))
      .then(applyMove("a", "Undo"))
      .then(askHistory("a", 1000, true))
      .expect(observed.rows.length() == 2 and observed.rows[1].retained)

  run two_keys_run =
    init
      .then(applyMove("a", "Update"))
      .then(applyMove("b", "Update"))
      .then(applyMove("a", "Update"))
      .then(applyMove("b", "Undo"))
      .then(applyMove("a", "Undo"))
      .then(applyMove("a", "Redo"))
      .then(askHistory("a", 1000, true))
      .then(askHistory("b", 1, true))
      .expect(observed.rows.length() == 1 and observed.rows[0].op == "undo")

  run cleanup_run =
    init
      .then(applyMove("a", "Update"))
      .then(applyMove("a", "Update"))
      .then(cleanupBranch("a"))
      .then(askHistory("a", 1000, true))
      .expect(observed.rows.length() == 3 and not(observed.rows[2].retained))

  run reset_and_remove_run =
    init
      .then(applyMove("a", "Update"))
      .then(ordinaryReset("a"))
      .then(askHistory("a", 1000, true))
      .then(applyMove("a", "Update"))
      .then(removeWorkflow("a"))
      .then(askHistory("a", 1000, true))
      .expect(observed.rows.length() == 2 and not(observed.rows[0].retained))

  run publications_run =
    init
      .then(seedWorkflow("a"))
      .then(applyMove("a", "Update"))
      .then(publishBranch("a", "restore"))
      .then(applyMove("a", "Update"))
      .then(applyMove("a", "Undo"))
      .then(publishBranch("a", "patch"))
      .then(publishBranch("a", "force"))
      .then(askHistory("a", 1000, true))
      .expect(observed.rows.length() == 7 and observed.rows[0].retained and not(observed.rows[1].retained)
        and observed.rows[6].op == "seed")

  run refusal_run =
    init
      .then(applyMove("a", "Update"))
      .then(reopenStore)
      .then(askHistory("a", -1, true))
      .then(askHistory("a", 0, true))
      .then(askHistory("a", 1001, true))
      .then(askHistory("a", 1, false))
      .then(damageStore)
      .then(askHistory("a", 1, true))
      .expect(observed.status == "Damaged")
}
