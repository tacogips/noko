// One public console query at a time. The expected outcome is stated here
// independently of production. odin/publicconsole/replay decodes `inp` and
// compares every field of `s`.
module publicconsole {
  type State = {
    outcome: str,
    entries: int,
    shown: int,
    revision: int,
  }

  type Input = {
    composite: bool,
    console: bool,
    store: bool,
    authenticated: bool,
    readScope: bool,
    live: bool,
    query: str,
    sources: int,
    storeOk: bool,
    rows: int,
    maxRevision: int,
    pinnedRow: int,
    liveRow: int,
    pinnedPlan: int,
    livePlan: int,
    receiptPlan: int,
  }

  var s: State
  var inp: Input

  pure val revisionLimit = 2147483647

  pure val fresh: State = { outcome: "none", entries: 0, shown: 0, revision: 0 }
  pure val healthy: Input = {
    composite: true, console: true, store: true, authenticated: true, readScope: true, live: true,
    query: "instances", sources: 1, storeOk: true, rows: 3, maxRevision: 1,
    pinnedRow: 1, liveRow: 1, pinnedPlan: 1, livePlan: 1, receiptPlan: 1,
  }

  pure def admitted(i: Input): bool =
    i.composite and i.console and i.store and i.authenticated and i.readScope and i.live

  pure def runsCurrent(i: Input): bool =
    i.pinnedRow == i.liveRow and i.pinnedPlan == i.livePlan and i.receiptPlan == i.pinnedPlan

  pure def available(i: Input): bool =
    i.storeOk and i.maxRevision <= revisionLimit and
      (i.query != "overview" or (i.sources > 0 and runsCurrent(i)))

  pure def reply(state: State, i: Input): State =
    if (not(admitted(i))) { outcome: "unauthenticated", entries: state.entries, shown: 0, revision: 0 }
    else if (not(available(i))) { outcome: "unavailable", entries: state.entries + 1, shown: 0, revision: 0 }
    else { outcome: "ok", entries: state.entries + 1, shown: i.rows, revision: i.maxRevision }

  action init: bool = all {
    s' = fresh,
    inp' = healthy,
  }

  action submit(i: Input): bool = all {
    s' = reply(s, i),
    inp' = i,
  }

  action step: bool =
    nondet composite = Set(true, false).oneOf()
    nondet console = Set(true, false).oneOf()
    nondet store = Set(true, false).oneOf()
    nondet authenticated = Set(true, false).oneOf()
    nondet readScope = Set(true, false).oneOf()
    nondet live = Set(true, false).oneOf()
    nondet query = Set("instances", "instance", "overview").oneOf()
    nondet sources = Set(0, 1, 2).oneOf()
    nondet storeOk = Set(true, false).oneOf()
    nondet rows = Set(0, 3, 40).oneOf()
    nondet maxRevision = Set(0, 1, revisionLimit, revisionLimit + 1).oneOf()
    nondet liveRow = Set(1, 2).oneOf()
    nondet livePlan = Set(1, 2).oneOf()
    nondet receiptPlan = Set(1, 2).oneOf()
    submit({
      composite: composite, console: console, store: store, authenticated: authenticated,
      readScope: readScope, live: live, query: query, sources: sources, storeOk: storeOk, rows: rows,
      maxRevision: maxRevision, pinnedRow: 1, liveRow: liveRow, pinnedPlan: 1, livePlan: livePlan,
      receiptPlan: receiptPlan,
    })

  val safe: bool = all {
    s.outcome == "ok" implies and {
      admitted(inp), available(inp), s.shown == inp.rows, s.revision <= revisionLimit,
    },
    s.outcome != "ok" implies and { s.shown == 0, s.revision == 0 },
  }

  run inventory_run = init
    .then(submit(healthy.with("rows", 40).with("maxRevision", 7)))
    .expect(s.outcome == "ok" and s.shown == 40 and s.revision == 7)

  run refusal_run = init
    .then(submit(healthy.with("authenticated", false)))
    .then(submit(healthy.with("readScope", false)))
    .then(submit(healthy.with("live", false)))
    .then(submit(healthy.with("console", false)))
    .then(submit(healthy.with("composite", false)))
    .then(submit(healthy.with("store", false)))
    .expect(s.entries == 0 and s.outcome == "unauthenticated")

  run storeFailure_run = init
    .then(submit(healthy.with("storeOk", false)))
    .expect(s.outcome == "unavailable")
    .then(submit(healthy))
    .expect(s.outcome == "ok" and s.entries == 2)

  run noSources_run = init
    .then(submit(healthy.with("query", "overview").with("sources", 0)))
    .expect(s.outcome == "unavailable")
    .then(submit(healthy.with("sources", 0)))
    .expect(s.outcome == "ok")

  run drift_run = init
    .then(submit(healthy.with("query", "overview").with("liveRow", 2)))
    .then(submit(healthy.with("query", "overview").with("livePlan", 2)))
    .then(submit(healthy.with("query", "overview").with("receiptPlan", 2)))
    .expect(s.outcome == "unavailable")
    .then(submit(healthy.with("query", "overview")))
    .expect(s.outcome == "ok")

  run overflow_run = init
    .then(submit(healthy.with("maxRevision", revisionLimit + 1)))
    .expect(s.outcome == "unavailable")
    .then(submit(healthy.with("maxRevision", revisionLimit)))
    .expect(s.outcome == "ok" and s.revision == revisionLimit)
}
