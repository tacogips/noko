// Independent model of one local registry publication. It never reads the
// implementation. odin/pkgpublish/replay drives decide_commit with each input
// and compares the decision, the write count and the occupied destination.
// `source` is the generation of the package source and `captured` the one read.
module model {
  type State = {
    source: int, captured: int, staged: bool, flushed: bool,
    dirty: bool, occupied: bool, writes: int
  }
  type Input = {
    op: str, createPr: bool, prBase: bool, dryRun: bool, confirmed: bool,
    validBranch: bool, sourceValid: bool, idMatch: bool, validRegistry: bool, hasPath: bool
  }
  type Result = {
    outcome: str, priorWrites: int, priorOccupied: bool,
    wasStale: bool, wasDirty: bool, wasReady: bool
  }

  pure val blank: State = {
    source: 1, captured: 0, staged: false, flushed: false,
    dirty: false, occupied: false, writes: 0
  }

  var cur: State
  var inp: Input
  var res: Result

  pure def good(op: str): Input = {
    op: op, createPr: false, prBase: false, dryRun: false, confirmed: true,
    validBranch: true, sourceValid: true, idMatch: true, validRegistry: true, hasPath: true
  }

  pure def decision(s: State, a: Input): str =
    if (a.prBase and not(a.createPr)) "Pr_Base_Without_Create_Pr"
    else if (a.createPr and not(a.dryRun)) "Live_Pr_Deferred"
    else if (not(a.dryRun) and not(a.confirmed)) "Unconfirmed"
    else if (not(a.validBranch)) "Invalid_Branch"
    else if (not(a.sourceValid)) "Invalid_Source"
    else if (not(a.idMatch)) "Package_Id_Mismatch"
    else if (not(a.validRegistry)) "Invalid_Registry"
    else if (not(a.hasPath)) "No_Local_Path"
    else if (a.dryRun) "Dry_Run"
    else if (s.dirty) "Dirty_Checkout"
    else if (s.occupied) "Destination_Exists"
    else if (s.captured != s.source) "Stale_Source"
    else if (not(s.staged)) "Not_Staged"
    else if (not(s.flushed)) "Not_Flushed"
    else "Commit"

  pure def silent(s: State): { s: State, r: Result } = {
    s: s,
    r: { outcome: "None", priorWrites: s.writes, priorOccupied: s.occupied,
         wasStale: false, wasDirty: false, wasReady: false }
  }

  pure def advance(s: State, a: Input): { s: State, r: Result } =
    if (a.op == "capture") silent({ ...s, captured: s.source, staged: false, flushed: false })
    else if (a.op == "stage") silent({ ...s, staged: true })
    else if (a.op == "flush") silent({ ...s, flushed: true })
    else if (a.op == "mutate_source") silent({ ...s, source: s.source + 1 })
    else if (a.op == "dirty_repo") silent({ ...s, dirty: true })
    else if (a.op == "clean_repo") silent({ ...s, dirty: false })
    else if (a.op == "occupy_dest") silent({ ...s, occupied: true })
    else {
      val d = decision(s, a)
      val done = d == "Commit"
      { s: { ...s,
             captured: 0, staged: false, flushed: false,
             occupied: s.occupied or done,
             writes: if (done) s.writes + 1 else s.writes },
        r: { outcome: d, priorWrites: s.writes, priorOccupied: s.occupied,
             wasStale: s.captured != s.source, wasDirty: s.dirty, wasReady: s.staged and s.flushed } }
    }

  action act(a: Input): bool = {
    val following = advance(cur, a)
    all {
      cur' = following.s,
      inp' = a,
      res' = following.r,
    }
  }

  action init = all {
    cur' = blank,
    inp' = good("init_state"),
    res' = { outcome: "None", priorWrites: 0, priorOccupied: false,
             wasStale: false, wasDirty: false, wasReady: false },
  }

  action step = {
    nondet op = oneOf(Set("capture", "stage", "flush", "mutate_source", "dirty_repo", "clean_repo", "occupy_dest", "publish"))
    nondet createPr = oneOf(Set(true, false))
    nondet prBase = oneOf(Set(true, false))
    nondet dryRun = oneOf(Set(true, false))
    nondet confirmed = oneOf(Set(true, false))
    nondet validBranch = oneOf(Set(true, false))
    nondet sourceValid = oneOf(Set(true, false))
    nondet idMatch = oneOf(Set(true, false))
    nondet validRegistry = oneOf(Set(true, false))
    nondet hasPath = oneOf(Set(true, false))
    act({ op: op, createPr: createPr, prBase: prBase, dryRun: dryRun, confirmed: confirmed,
          validBranch: validBranch, sourceValid: sourceValid, idMatch: idMatch,
          validRegistry: validRegistry, hasPath: hasPath })
  }

  val inv = and {
    res.outcome != "Commit" implies and {
      cur.writes == res.priorWrites,
      cur.occupied == res.priorOccupied,
    },
    res.outcome == "Commit" implies and {
      not(inp.dryRun),
      not(res.wasDirty),
      not(res.wasStale),
      res.wasReady,
      not(res.priorOccupied),
      cur.writes == res.priorWrites + 1,
    },
  }

  run successTest = init
    .then(act(good("capture"))).then(act(good("stage"))).then(act(good("flush")))
    .then(act(good("publish")))
    .expect(res.outcome == "Commit" and cur.writes == 1 and cur.occupied)
  run dryRunTest = init
    .then(act(good("capture"))).then(act({ ...good("publish"), dryRun: true, confirmed: false }))
    .expect(res.outcome == "Dry_Run" and cur.writes == 0)
  run dryRunPrTest = init
    .then(act(good("capture"))).then(act({ ...good("publish"), dryRun: true, createPr: true, prBase: true }))
    .expect(res.outcome == "Dry_Run" and cur.writes == 0)
  run deferredPrTest = init
    .then(act(good("capture"))).then(act({ ...good("publish"), createPr: true }))
    .expect(res.outcome == "Live_Pr_Deferred" and cur.writes == 0)
  run prBaseOnlyTest = init
    .then(act({ ...good("publish"), prBase: true }))
    .expect(res.outcome == "Pr_Base_Without_Create_Pr" and cur.writes == 0)
  run dirtyCheckoutTest = init
    .then(act(good("capture"))).then(act(good("stage"))).then(act(good("flush")))
    .then(act(good("dirty_repo"))).then(act(good("publish")))
    .expect(res.outcome == "Dirty_Checkout" and cur.writes == 0)
    .then(act(good("clean_repo"))).then(act(good("capture"))).then(act(good("stage"))).then(act(good("flush")))
    .then(act(good("publish")))
    .expect(res.outcome == "Commit" and cur.writes == 1)
  run staleSourceTest = init
    .then(act(good("capture"))).then(act(good("stage"))).then(act(good("flush")))
    .then(act(good("mutate_source"))).then(act(good("publish")))
    .expect(res.outcome == "Stale_Source" and cur.writes == 0)
  run missingConfirmTest = init
    .then(act(good("capture"))).then(act({ ...good("publish"), confirmed: false }))
    .expect(res.outcome == "Unconfirmed" and cur.writes == 0)
  run packageIdMismatchTest = init
    .then(act(good("capture"))).then(act({ ...good("publish"), idMatch: false }))
    .expect(res.outcome == "Package_Id_Mismatch" and cur.writes == 0)
  run destinationExistsTest = init
    .then(act(good("occupy_dest"))).then(act(good("capture"))).then(act(good("stage"))).then(act(good("flush")))
    .then(act(good("publish")))
    .expect(res.outcome == "Destination_Exists" and cur.writes == 0)
  run interruptedStageTest = init
    .then(act(good("capture"))).then(act(good("publish")))
    .expect(res.outcome == "Not_Staged" and cur.writes == 0)
    .then(act(good("capture"))).then(act(good("stage"))).then(act(good("publish")))
    .expect(res.outcome == "Not_Flushed" and cur.writes == 0)
}
