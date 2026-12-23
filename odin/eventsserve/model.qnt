// Quint model of the `noko events emit` and `noko events serve` decisions
// (docs/migration/noko-legacy-events-emit-serve.md). One source "a" and one
// rule "r" are configured. Files, sockets and workflow execution are native
// obligations and stay out of the model. odin/eventsserve/replay runs every
// state through the public production procedures.
module model {
  type Inp = { op: str, serving: bool, readOnly: bool, limit: int, source: str, event: str, wellFormed: bool }
  type St = {
    serving: bool, readOnly: bool, limitEnabled: bool, limitLeft: int, processed: int,
    stopped: bool, cancelled: bool, userStoreWrites: int, lastOutcome: str, lastError: str
  }
  type Key = { source: str, event: str, rule: str }
  type Before = { receipts: int, writes: int, left: int }

  var inp: Inp
  var st: St
  var receipts: List[Key]
  var before: Before

  pure val noInp: Inp =
    { op: "init", serving: false, readOnly: false, limit: 0, source: "", event: "", wellFormed: true }
  pure val startSt: St = {
    serving: false, readOnly: false, limitEnabled: false, limitLeft: 0, processed: 0,
    stopped: false, cancelled: false, userStoreWrites: 0, lastOutcome: "none", lastError: "none"
  }

  action init = all {
    inp' = noInp,
    st' = startSt,
    receipts' = List(),
    before' = { receipts: 0, writes: 0, left: 0 }
  }

  // A new command. Receipts stay on disk between commands.
  action configure(serving: bool, readOnly: bool, limit: int): bool = all {
    inp' = { ...noInp, op: "configure", serving: serving, readOnly: readOnly, limit: limit },
    st' = {
      ...startSt, serving: serving, readOnly: readOnly, limitEnabled: limit > 0, limitLeft: limit
    },
    receipts' = receipts,
    before' = { receipts: receipts.length(), writes: 0, left: limit }
  }

  action offer(source: str, event: str, wellFormed: bool): bool = {
    val key: Key = { source: source, event: event, rule: "r" }
    val repeated = receipts.select(r => r == key).length() > 0
    val error =
      if (st.stopped) "stopped"
      else if (not(wellFormed)) "malformed"
      else if (source != "a") "mismatch"
      else "none"
    val outcome =
      if (error != "none") "none"
      else if (repeated) "duplicate"
      else if (st.readOnly) "skipped"
      else "dispatched"
    val appends = error == "none" and not(repeated) and (not(st.serving) or not(st.readOnly))
    val counted = error == "none"
    val left = if (counted and st.limitEnabled) st.limitLeft - 1 else st.limitLeft
    all {
      inp' = { ...noInp, op: "offer", source: source, event: event, wellFormed: wellFormed },
      st' = {
        ...st,
        limitLeft: left,
        processed: if (counted) st.processed + 1 else st.processed,
        stopped: st.stopped or (counted and st.limitEnabled and left == 0),
        userStoreWrites: if (outcome == "dispatched") st.userStoreWrites + 1 else st.userStoreWrites,
        lastOutcome: outcome,
        lastError: error
      },
      receipts' = if (appends) receipts.append(key) else receipts,
      before' = { receipts: receipts.length(), writes: st.userStoreWrites, left: st.limitLeft }
    }
  }

  action cancelServe = all {
    inp' = { ...noInp, op: "cancel" },
    st' = { ...st, stopped: true, cancelled: true },
    receipts' = receipts,
    before' = { receipts: receipts.length(), writes: st.userStoreWrites, left: st.limitLeft }
  }

  action step = {
    nondet serving = Set(true, false).oneOf()
    nondet readOnly = Set(true, false).oneOf()
    nondet limit = 0.to(3).oneOf()
    nondet source = Set("a", "b").oneOf()
    nondet event = Set("e1", "e2", "e3").oneOf()
    nondet wellFormed = Set(true, false).oneOf()
    any {
      configure(serving, readOnly, if (serving) limit else 0),
      offer(source, event, wellFormed),
      offer(source, event, true),
      cancelServe
    }
  }

  val safe = and {
    receipts.indices().forall(i => receipts.indices().forall(j => i != j implies receipts[i] != receipts[j])),
    st.limitLeft >= 0,
    st.stopped == (st.cancelled or (st.limitEnabled and st.limitLeft == 0)),
    st.readOnly implies st.userStoreWrites == 0,
    st.lastError != "none" implies and {
      receipts.length() == before.receipts,
      st.userStoreWrites == before.writes,
      st.limitLeft == before.left
    }
  }

  run emit_run =
    init.then(configure(false, false, 0)).then(offer("a", "e1", true))
      .expect(and { st.lastOutcome == "dispatched", receipts.length() == 1 })

  run duplicate_run =
    init.then(configure(false, false, 0)).then(offer("a", "e1", true))
      .then(configure(false, false, 0)).then(offer("a", "e1", true))
      .expect(and { st.lastOutcome == "duplicate", receipts.length() == 1, st.userStoreWrites == 0 })

  run mismatch_run =
    init.then(configure(false, false, 0)).then(offer("b", "e1", true))
      .expect(and { st.lastError == "mismatch", receipts.length() == 0 })

  run malformed_run =
    init.then(configure(true, false, 2)).then(offer("a", "e1", false))
      .expect(and { st.lastError == "malformed", st.limitLeft == 2 })

  run limit_run =
    init.then(configure(true, false, 3)).then(offer("a", "e1", true)).then(offer("a", "e1", true))
      .then(offer("a", "e2", true)).then(offer("a", "e3", true))
      .expect(and { st.stopped, st.lastError == "stopped", st.processed == 3, st.userStoreWrites == 2 })

  run readonly_run =
    init.then(configure(true, true, 2)).then(offer("a", "e1", true)).then(offer("a", "e1", true))
      .expect(and { st.stopped, receipts.length() == 0, st.userStoreWrites == 0 })

  run emit_readonly_run =
    init.then(configure(false, true, 0)).then(offer("a", "e1", true))
      .expect(and { st.lastOutcome == "skipped", receipts.length() == 1 })

  run cancel_run =
    init.then(configure(true, false, 0)).then(offer("a", "e1", true)).then(cancelServe)
      .then(offer("a", "e2", true))
      .expect(and { st.cancelled, st.lastError == "stopped", receipts.length() == 1 })
}
