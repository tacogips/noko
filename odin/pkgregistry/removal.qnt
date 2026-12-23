// Independent model of `registry remove`. It never reads the implementation.
// tests/pkg_registry/replay drives plan_removal with each action input and
// compares the outcome and the committed rows.
//
// A row is encoded as id * 10 + url so that order and both fields are visible.
module removal {
  type Input = { op: str, id: int, url: int, hasUrl: bool, check: bool }
  type Result = { outcome: str, prior: List[int] }

  pure val start: List[int] = [11, 22, 33]

  var rows: List[int]
  var inp: Input
  var res: Result

  pure def mk(op: str, id: int, url: int, hasUrl: bool, check: bool): Input =
    { op: op, id: id, url: url, hasUrl: hasUrl, check: check }

  pure def selected(row: int, a: Input): bool =
    row / 10 == a.id and (not(a.hasUrl) or row % 10 == a.url)

  pure def decide(current: List[int], a: Input): str =
    if (not(current.indices().exists(i => selected(current[i], a)))) "Missing"
    else if (a.check) "Checked"
    else "Commit"

  action remove(a: Input): bool = {
    val outcome = decide(rows, a)
    all {
      rows' = if (outcome == "Commit") rows.select(r => not(selected(r, a))) else rows,
      inp' = a,
      res' = { outcome: outcome, prior: rows },
    }
  }

  action init = all {
    rows' = start,
    inp' = mk("init_state", 0, 0, false, false),
    res' = { outcome: "None", prior: start },
  }

  action step = {
    nondet id = oneOf(1.to(4))
    nondet url = oneOf(1.to(4))
    nondet hasUrl = oneOf(Set(true, false))
    nondet check = oneOf(Set(true, false))
    remove(mk("remove", id, url, hasUrl, check))
  }

  val inv = and {
    res.outcome != "Commit" implies rows == res.prior,
    res.outcome == "Commit" implies not(inp.check),
    res.outcome == "Commit" implies rows == res.prior.select(r => not(selected(r, inp))),
  }

  run middleTest = init
    .then(remove(mk("remove", 2, 0, false, false)))
    .expect(res.outcome == "Commit" and rows == [11, 33])
  run checkTest = init
    .then(remove(mk("remove", 1, 1, true, true)))
    .expect(res.outcome == "Checked" and rows == start)
  run missingTest = init
    .then(remove(mk("remove", 1, 2, true, false)))
    .expect(res.outcome == "Missing" and rows == start)
    .then(remove(mk("remove", 4, 0, false, false)))
    .expect(res.outcome == "Missing" and rows == start)
  run lastTest = init
    .then(remove(mk("remove", 1, 0, false, false)))
    .then(remove(mk("remove", 2, 2, true, false)))
    .then(remove(mk("remove", 3, 0, false, false)))
    .expect(res.outcome == "Commit" and rows == [])
    .then(remove(mk("remove", 3, 0, false, false)))
    .expect(res.outcome == "Missing")
}
