// One local GraphQL document call, from docs/migration/noko-graphql-document.md:
// grant, selection, admission, dispatch, failure, finish and retry. The
// expected values are written here from the design and do not call production.
// odin/graphdoc/replay applies every recorded step to the production package
// and compares every observable.
module graphdoc {
  var op: str
  var arg: str
  var grant: str
  var doc: str
  var wanted: str
  var admitted: bool
  var attempts: int
  var reads: int
  var outcome: str
  var stage: str

  action commit(o: str, a: str, g: str, d: str, w: str, ad: bool, at: int, rd: int, oc: str, st: str): bool = all {
    op' = o,
    arg' = a,
    grant' = g,
    doc' = d,
    wanted' = w,
    admitted' = ad,
    attempts' = at,
    reads' = rd,
    outcome' = oc,
    stage' = st,
  }

  action init: bool = commit("init", "", "none", "none", "", false, 0, 0, "none", "idle")

  // "mixed" names a file beside a session and store. "partial" lacks a store.
  action chooseGrant(g: str): bool = all {
    grant == "none",
    if (g == "file" or g == "runtime")
      commit("grant", g, g, doc, wanted, false, 1, 0, "none", "open")
    else
      commit("grant", g, "invalid", doc, wanted, false, 0, 0, "none", "idle"),
  }

  action chooseDocument(d: str, w: str): bool = all {
    grant != "none",
    doc == "none",
    commit("select", d, grant, d, w, admitted, attempts, reads, outcome, stage),
  }

  // anon and repeat are unnamed. named and mutation hold operation A.
  // two holds operations A and B.
  pure def selects(d: str, w: str): bool =
    if (d == "two") w == "A" or w == "B"
    else if (d == "named" or d == "mutation") w == "" or w == "A"
    else w == ""

  pure def admits(d: str, w: str): bool = selects(d, w) and d != "mutation"

  // The runtime profile has one root occurrence for the whole document,
  // including unselected operations. Selection is performed before planning.
  pure def exceedsRuntimeRoots(g: str, d: str): bool =
    g == "runtime" and (d == "two" or d == "repeat")

  pure def admittedRequest(g: str, d: str, w: str): bool =
    admits(d, w) and not(exceedsRuntimeRoots(g, d))

  pure def readsOf(g: str, d: str, w: str): int =
    if (admittedRequest(g, d, w)) 1 else 0

  pure def resultOf(g: str, d: str, w: str, reader: str): str =
    if (not(selects(d, w))) "selection"
    else if (not(admittedRequest(g, d, w))) "rejected"
    else if (g == "runtime" and reader == "fail") "failed"
    else "data"

  action submitRequest(reader: str): bool = all {
    doc != "none",
    if (grant == "invalid")
      commit("submit", reader, grant, doc, wanted, false, attempts, reads, "noGrant", stage)
    else if (outcome != "none" or stage == "done")
      commit("submit", reader, grant, doc, wanted, admitted, attempts, reads, "spent", stage)
    else
      commit("submit", reader, grant, doc, wanted, admittedRequest(grant, doc, wanted), attempts,
             reads + readsOf(grant, doc, wanted), resultOf(grant, doc, wanted, reader), stage),
  }

  action finishCall: bool = all {
    stage == "open",
    commit("finish", "", grant, doc, wanted, false, attempts, reads, outcome, "done"),
  }

  action stepGrant: bool = {
    nondet g = Set("file", "runtime", "mixed", "partial", "none").oneOf()
    chooseGrant(g)
  }
  action stepDocument: bool = {
    nondet d = Set("anon", "named", "two", "mutation", "repeat").oneOf()
    nondet w = Set("", "A", "B", "C").oneOf()
    chooseDocument(d, w)
  }
  action stepSubmit: bool = {
    nondet r = Set("ok", "fail").oneOf()
    submitRequest(r)
  }

  action step: bool = any {
    stepGrant,
    stepDocument,
    stepSubmit,
    finishCall,
  }

  val safe = all {
    reads >= 0 and reads <= 1,
    attempts >= 0 and attempts <= 1,
    reads == 1 implies ((grant == "file" or grant == "runtime") and attempts == 1),
    grant == "invalid" implies (reads == 0 and attempts == 0),
    outcome == "data" implies reads == 1,
    (outcome == "selection" or outcome == "rejected") implies reads == 0,
    admitted implies stage == "open",
  }

  run fileSuccess_run = init
    .then(chooseGrant("file")).then(chooseDocument("anon", "")).then(submitRequest("ok"))
    .expect(outcome == "data" and reads == 1 and admitted and safe)
    .then(finishCall).expect(stage == "done" and safe)

  run runtimeSuccess_run = init
    .then(chooseGrant("runtime")).then(chooseDocument("named", "A")).then(submitRequest("ok"))
    .expect(outcome == "data" and reads == 1 and admitted and safe)
    .then(finishCall).expect(stage == "done" and safe)

  run runtimeRootBudget_run = init
    .then(chooseGrant("runtime")).then(chooseDocument("two", "B")).then(submitRequest("ok"))
    .expect(outcome == "rejected" and reads == 0 and not(admitted) and safe)

  run mixedGrant_run = init
    .then(chooseGrant("mixed")).then(chooseDocument("anon", "")).then(submitRequest("ok"))
    .expect(outcome == "noGrant" and reads == 0 and safe)

  run partialGrant_run = init
    .then(chooseGrant("partial")).then(chooseDocument("anon", "")).then(submitRequest("ok"))
    .expect(outcome == "noGrant" and reads == 0 and safe)

  run missingName_run = init
    .then(chooseGrant("runtime")).then(chooseDocument("two", "")).then(submitRequest("ok"))
    .expect(outcome == "selection" and reads == 0 and not(admitted) and safe)

  run wrongName_run = init
    .then(chooseGrant("runtime")).then(chooseDocument("named", "B")).then(submitRequest("ok"))
    .expect(outcome == "selection" and reads == 0 and safe)

  run mutation_run = init
    .then(chooseGrant("file")).then(chooseDocument("mutation", "A")).then(submitRequest("ok"))
    .expect(outcome == "rejected" and reads == 0 and not(admitted) and safe)

  run repeatDenied_run = init
    .then(chooseGrant("runtime")).then(chooseDocument("repeat", "")).then(submitRequest("ok"))
    .expect(outcome == "rejected" and reads == 0 and safe)

  run repeatMerged_run = init
    .then(chooseGrant("file")).then(chooseDocument("repeat", "")).then(submitRequest("ok"))
    .expect(outcome == "data" and reads == 1 and safe)

  run failedRead_run = init
    .then(chooseGrant("runtime")).then(chooseDocument("anon", "")).then(submitRequest("fail"))
    .expect(outcome == "failed" and reads == 1 and safe)

  run retry_run = init
    .then(chooseGrant("runtime")).then(chooseDocument("anon", "")).then(submitRequest("ok"))
    .then(submitRequest("ok")).expect(outcome == "spent" and reads == 1 and safe)

  run afterFinish_run = init
    .then(chooseGrant("runtime")).then(chooseDocument("anon", "")).then(finishCall)
    .then(submitRequest("ok")).expect(outcome == "spent" and reads == 0 and safe)
}
