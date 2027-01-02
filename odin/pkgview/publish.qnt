// Independent model of one package write. It never reads the implementation.
// tests/package_archive/replay drives decide_publish with each action input and
// compares the outcome, reason, write count and accepted value.
//
// `source` is the generation of the input evidence and `dest` the generation of
// the destination, 0 when absent. `value` is the accepted source generation.
module publish {
  type State = {
    source: int, captured: int, dest: int, expected: int,
    staged: bool, cancelled: bool, value: int, writes: int
  }
  type Input = { op: str, kind: str, check: bool, overwrite: bool, flushed: bool, identical: bool }
  type Result = { outcome: str, reason: str, prior: int }

  pure val blank: State = {
    source: 1, captured: 0, dest: 0, expected: 0,
    staged: false, cancelled: false, value: 0, writes: 0
  }

  var cur: State
  var inp: Input
  var res: Result

  pure def mk(op: str, kind: str, check: bool, overwrite: bool, flushed: bool, identical: bool): Input =
    { op: op, kind: kind, check: check, overwrite: overwrite, flushed: flushed, identical: identical }
  pure def plain(op: str): Input = mk(op, "add", false, false, true, false)

  pure def isIndex(kind: str): bool = kind == "indexDefault" or kind == "indexFile"

  pure def decide(s: State, a: Input): { outcome: str, reason: str } =
    if (s.cancelled) { outcome: "Refused", reason: "Cancelled" }
    else if (s.captured == 0) { outcome: "Refused", reason: "Invalid" }
    else if (s.captured != s.source) { outcome: "Refused", reason: "Stale_Inputs" }
    else if (s.expected != s.dest) { outcome: "Refused", reason: "Stale_Destination" }
    else if (a.check)
      (if (isIndex(a.kind) and not(a.identical)) { outcome: "Refused", reason: "Stale_Index" }
       else { outcome: "Checked", reason: "None" })
    else if (a.kind == "indexDefault" and a.identical) { outcome: "Unchanged", reason: "None" }
    else if (a.kind == "pack" and s.dest != 0 and not(a.overwrite)) { outcome: "Refused", reason: "Exists" }
    else if (not(s.staged)) { outcome: "Refused", reason: "Not_Staged" }
    else if (not(a.flushed)) { outcome: "Refused", reason: "Not_Flushed" }
    else { outcome: "Committed", reason: "None" }

  pure def silent(s: State): { s: State, r: Result } =
    { s: s, r: { outcome: "None", reason: "None", prior: s.value } }

  pure def advance(s: State, a: Input): { s: State, r: Result } =
    if (a.op == "capture")
      silent({ ...s, captured: s.source, expected: s.dest, staged: false, cancelled: false })
    else if (a.op == "stage") silent({ ...s, staged: true })
    else if (a.op == "mutate") silent({ ...s, source: s.source + 1 })
    else if (a.op == "race") silent({ ...s, dest: s.dest + 1 })
    else if (a.op == "cancel") silent({ ...s, cancelled: true })
    else {
      val d = decide(s, a)
      val done = d.outcome == "Committed"
      { s: { ...s,
             captured: 0, staged: false, cancelled: false,
             dest: if (done) s.dest + 1 else s.dest,
             value: if (done) s.captured else s.value,
             writes: if (done) s.writes + 1 else s.writes },
        r: { outcome: d.outcome, reason: d.reason, prior: s.value } }
    }

  action act(a: Input): bool = {
    val n = advance(cur, a)
    all {
      cur' = n.s,
      inp' = a,
      res' = n.r,
    }
  }

  action init = all {
    cur' = blank,
    inp' = plain("init_state"),
    res' = { outcome: "None", reason: "None", prior: 0 },
  }

  action step = {
    nondet op = oneOf(Set("capture", "stage", "mutate", "race", "cancel", "commit"))
    nondet kind = oneOf(Set("pack", "add", "indexDefault", "indexFile"))
    nondet check = oneOf(Set(true, false))
    nondet overwrite = oneOf(Set(true, false))
    nondet flushed = oneOf(Set(true, false))
    nondet identical = oneOf(Set(true, false))
    act(mk(op, kind, check, overwrite, flushed, identical))
  }

  val inv = and {
    res.outcome != "Committed" implies cur.value == res.prior,
    res.outcome == "Committed" implies not(inp.check),
    res.outcome == "Committed" implies cur.value == cur.source,
    cur.value <= cur.source,
  }

  pure def commit(kind: str, check: bool, overwrite: bool, flushed: bool, identical: bool): Input =
    mk("commit", kind, check, overwrite, flushed, identical)

  run successTest = init
    .then(act(plain("capture"))).then(act(plain("stage")))
    .then(act(commit("add", false, false, true, false)))
    .expect(res.outcome == "Committed" and cur.value == 1 and cur.writes == 1)
  run staleTest = init
    .then(act(plain("capture"))).then(act(plain("stage"))).then(act(plain("mutate")))
    .then(act(commit("pack", false, true, true, false)))
    .expect(res.reason == "Stale_Inputs" and cur.value == 0 and cur.writes == 0)
    .then(act(plain("capture"))).then(act(plain("stage")))
    .then(act(commit("pack", false, true, true, false)))
    .expect(res.outcome == "Committed" and cur.value == 2)
  run destinationTest = init
    .then(act(plain("capture"))).then(act(plain("stage"))).then(act(plain("race")))
    .then(act(commit("add", false, false, true, false)))
    .expect(res.reason == "Stale_Destination" and cur.writes == 0)
  run cancelTest = init
    .then(act(plain("capture"))).then(act(plain("stage"))).then(act(plain("cancel")))
    .then(act(commit("add", false, false, true, false)))
    .expect(res.reason == "Cancelled" and cur.writes == 0)
    .then(act(commit("add", false, false, true, false)))
    .expect(res.reason == "Invalid")
  run checkTest = init
    .then(act(plain("capture"))).then(act(commit("add", true, false, true, false)))
    .expect(res.outcome == "Checked" and cur.writes == 0)
    .then(act(plain("capture"))).then(act(commit("indexFile", true, false, true, false)))
    .expect(res.reason == "Stale_Index")
    .then(act(plain("capture"))).then(act(commit("indexDefault", true, false, true, true)))
    .expect(res.outcome == "Checked")
  run unchangedTest = init
    .then(act(plain("capture"))).then(act(commit("indexDefault", false, false, true, true)))
    .expect(res.outcome == "Unchanged" and cur.writes == 0)
  run existsTest = init
    .then(act(plain("race"))).then(act(plain("capture"))).then(act(plain("stage")))
    .then(act(commit("pack", false, false, true, false)))
    .expect(res.reason == "Exists" and cur.writes == 0)
    .then(act(plain("capture"))).then(act(plain("stage")))
    .then(act(commit("pack", false, true, true, false)))
    .expect(res.outcome == "Committed")
  run interruptedTest = init
    .then(act(plain("capture"))).then(act(commit("add", false, false, true, false)))
    .expect(res.reason == "Not_Staged")
    .then(act(plain("capture"))).then(act(plain("stage")))
    .then(act(commit("add", false, false, false, false)))
    .expect(res.reason == "Not_Flushed" and cur.value == 0 and cur.writes == 0)
}
