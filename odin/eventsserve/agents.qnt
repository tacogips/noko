// Quint model of events that start agent workflows
// (docs/migration/noko-events-agents.md). Two events, one rule, one server that
// may crash. File locks, process control and runhost are native obligations and
// stay out of the model. odin/eventsserve/agents_replay runs every state
// through the public production procedures.
//
// initSpawnFirst is the control: it spawns before it records and must violate
// `safe`.
module agents {
  type Inp = { op: str, event: str, granted: bool, mock: bool, level: str, limit: str, journals: bool }
  type St = {
    phase: str, event: str, granted: bool, mock: bool, level: str, limit: str,
    verdict: str, found: str, recordFirst: bool
  }
  type Entry = { event: str, kind: str }
  type Fact = { event: str, granted: bool, mock: bool, level: str, limit: str }

  var inp: Inp
  var st: St
  var log: List[Entry]
  var spawned: List[Fact] // one item per spawn, so a second spawn is visible
  var journaled: List[str]

  pure val EVENTS = Set("e1", "e2")
  pure val LEVELS = Set("none", "read-only", "workspace-write", "danger-full-access")
  pure val LIMITS = Set("read-only", "workspace-write", "danger-full-access")

  pure def rank(a: str): int =
    if (a == "read-only") 2
    else if (a == "workspace-write") 3
    else if (a == "danger-full-access") 4
    else 1

  pure val noInp: Inp =
    { op: "init", event: "", granted: false, mock: false, level: "none", limit: "read-only", journals: false }
  pure val startSt: St = {
    phase: "idle", event: "", granted: false, mock: false, level: "none", limit: "read-only",
    verdict: "idle", found: "", recordFirst: true
  }

  action init = all {
    inp' = noInp, st' = startSt, log' = List(), spawned' = List(), journaled' = List()
  }

  action initSpawnFirst = all {
    inp' = noInp, st' = { ...startSt, recordFirst: false }, log' = List(), spawned' = List(), journaled' = List()
  }

  // A new server process. The log and the run folders stay.
  action configure(granted: bool, mock: bool, limit: str): bool = all {
    inp' = { ...noInp, op: "configure", granted: granted, mock: mock, limit: limit },
    st' = { ...startSt, granted: granted, mock: mock, limit: limit, recordFirst: st.recordFirst },
    log' = log, spawned' = spawned, journaled' = journaled
  }

  def lastIndexOf(event: str): int =
    log.indices().fold(-1, (best, i) => if (log[i].event == event and i > best) i else best)

  def lastKind(event: str): str =
    if (lastIndexOf(event) < 0) "" else log[lastIndexOf(event)].kind

  pure def verdictOf(level: str, granted: bool, mock: bool, limit: str): str =
    if (level == "none") "in_process"
    else if (mock) "mock"
    else if (not(granted)) "not_granted"
    else if (rank(level) > rank(limit)) "above_limit"
    else "launch"

  def settled(phase: str): bool = Set("idle", "kept", "corrected").contains(phase)

  action offer(event: str, level: str): bool = {
    val repeated = lastIndexOf(event) >= 0
    val verdict = if (repeated) "duplicate" else verdictOf(level, st.granted, st.mock, st.limit)
    all {
      // The log lock is held from here until the receipt is settled.
      settled(st.phase),
      st.verdict != "launch",
      inp' = { ...noInp, op: "offer", event: event, level: level },
      st' = {
        ...st, phase: "idle", event: event, level: level, verdict: verdict,
        found: if (repeated) lastKind(event) else ""
      },
      log' =
        if (verdict == "duplicate" or verdict == "launch") log
        else if (verdict == "in_process") log.append({ event: event, kind: "dispatched" })
        else log.append({ event: event, kind: "failed" }),
      spawned' = spawned, journaled' = journaled
    }
  }

  action record = all {
    st.verdict == "launch",
    if (st.recordFirst) st.phase == "idle" else st.phase == "started",
    inp' = { ...noInp, op: "record", event: st.event },
    st' = { ...st, phase: if (st.recordFirst) "recorded" else "kept", verdict: if (st.recordFirst) "launch" else "idle" },
    log' = log.append({ event: st.event, kind: "dispatched" }),
    spawned' = spawned, journaled' = journaled
  }

  // A stop arrives after the run number was taken and before the first line.
  // Nothing is written, so the event is offered again.
  action stopBeforeRecord = all {
    st.verdict == "launch",
    st.phase == "idle",
    st.recordFirst,
    inp' = { ...noInp, op: "stop", event: st.event },
    st' = { ...st, verdict: "stopped" },
    log' = log, spawned' = spawned, journaled' = journaled
  }

  action spawn = all {
    st.verdict == "launch",
    if (st.recordFirst) st.phase == "recorded" else st.phase == "idle",
    inp' = { ...noInp, op: "spawn", event: st.event },
    st' = { ...st, phase: "started" },
    log' = log,
    spawned' = spawned.append(
      { event: st.event, granted: st.granted, mock: st.mock, level: st.level, limit: st.limit }),
    journaled' = journaled
  }

  action spawnFailed = all {
    st.phase == "recorded",
    inp' = { ...noInp, op: "spawnFailed", event: st.event },
    st' = { ...st, phase: "corrected", verdict: "idle" },
    log' = log.append({ event: st.event, kind: "failed" }),
    spawned' = spawned, journaled' = journaled
  }

  // The child recorded its run.
  action confirm = all {
    st.phase == "started",
    st.recordFirst,
    inp' = { ...noInp, op: "confirm", event: st.event },
    st' = { ...st, phase: "kept", verdict: "idle" },
    log' = log, spawned' = spawned,
    journaled' = journaled.append(st.event)
  }

  // The child is reaped and its run folder is private without a journal.
  action absent = all {
    st.phase == "started",
    st.recordFirst,
    inp' = { ...noInp, op: "absent", event: st.event },
    st' = { ...st, phase: "corrected", verdict: "idle" },
    log' = log.append({ event: st.event, kind: "failed" }),
    spawned' = spawned, journaled' = journaled
  }

  // Nothing is known, so the receipt stays.
  action uncertain(journals: bool): bool = all {
    st.phase == "started",
    st.recordFirst,
    inp' = { ...noInp, op: "uncertain", event: st.event, journals: journals },
    st' = { ...st, phase: "kept", verdict: "idle" },
    log' = log, spawned' = spawned,
    journaled' = if (journals) journaled.append(st.event) else journaled
  }

  // The server dies. A child that runs may still record.
  action crash(journals: bool): bool = all {
    inp' = { ...noInp, op: "crash", journals: journals },
    st' = { ...st, phase: "idle", event: "", level: "none", verdict: "idle", found: "" },
    log' = log, spawned' = spawned,
    journaled' = if (journals and st.phase == "started") journaled.append(st.event) else journaled
  }

  action step = {
    nondet granted = Set(true, false).oneOf()
    nondet mock = Set(true, false).oneOf()
    nondet limit = LIMITS.oneOf()
    nondet event = EVENTS.oneOf()
    nondet level = LEVELS.oneOf()
    nondet journals = Set(true, false).oneOf()
    any {
      configure(granted, mock, limit),
      configure(true, false, "danger-full-access"),
      offer(event, level),
      record,
      stopBeforeRecord,
      spawn,
      spawnFailed,
      confirm,
      absent,
      uncertain(journals),
      crash(journals)
    }
  }

  val onceOnly =
    spawned.indices().forall(i => spawned.indices().forall(j => i != j implies spawned[i].event != spawned[j].event))
  val spawnedIsRecorded =
    spawned.indices().forall(i => log.indices().exists(j => log[j].event == spawned[i].event))
  val spawnNeedsGrant =
    spawned.indices().forall(i => {
      val f = spawned[i]
      f.granted and not(f.mock) and rank(f.level) >= 2 and rank(f.level) <= rank(f.limit)
    })
  // A "failed" that follows "dispatched" says that no agent ran.
  val correctionIsTrue =
    log.indices().forall(i => log.indices().forall(j =>
      (i < j and log[i].event == log[j].event and log[i].kind == "dispatched" and log[j].kind == "failed")
        implies journaled.indices().forall(k => journaled[k] != log[j].event)))

  val safe = and { onceOnly, spawnedIsRecorded, spawnNeedsGrant, correctionIsTrue }

  run launch_run =
    init.then(configure(true, false, "danger-full-access")).then(offer("e1", "danger-full-access"))
      .then(record).then(spawn).then(confirm)
      .expect(and { st.phase == "kept", spawned.length() == 1, lastKind("e1") == "dispatched" })

  run ungranted_run =
    init.then(configure(false, false, "danger-full-access")).then(offer("e1", "read-only"))
      .expect(and { st.verdict == "not_granted", spawned.length() == 0, lastKind("e1") == "failed" })

  run ceiling_run =
    init.then(configure(true, false, "read-only")).then(offer("e1", "workspace-write"))
      .expect(and { st.verdict == "above_limit", spawned.length() == 0 })

  run mock_run =
    init.then(configure(false, true, "read-only")).then(offer("e1", "read-only"))
      .expect(and { st.verdict == "mock", spawned.length() == 0 })

  run spawn_failed_run =
    init.then(configure(true, false, "read-only")).then(offer("e1", "read-only")).then(record).then(spawnFailed)
      .then(offer("e1", "read-only"))
      .expect(and { st.verdict == "duplicate", st.found == "failed", spawned.length() == 0 })

  run absent_run =
    init.then(configure(true, false, "read-only")).then(offer("e1", "read-only")).then(record).then(spawn)
      .then(absent).then(offer("e1", "read-only"))
      .expect(and { st.verdict == "duplicate", st.found == "failed", spawned.length() == 1 })

  run crash_before_spawn_run =
    init.then(configure(true, false, "read-only")).then(offer("e1", "read-only")).then(record).then(crash(false))
      .then(configure(true, false, "read-only")).then(offer("e1", "read-only"))
      .expect(and { st.verdict == "duplicate", st.found == "dispatched", spawned.length() == 0 })

  run crash_after_spawn_run =
    init.then(configure(true, false, "read-only")).then(offer("e1", "read-only")).then(record).then(spawn)
      .then(crash(true)).then(configure(true, false, "read-only")).then(offer("e1", "read-only"))
      .expect(and { st.verdict == "duplicate", spawned.length() == 1, journaled.length() == 1 })

  run stop_before_record_run =
    init.then(configure(true, false, "read-only")).then(offer("e1", "read-only")).then(stopBeforeRecord)
      .expect(and { st.verdict == "stopped", log.length() == 0, spawned.length() == 0 })
      .then(offer("e1", "read-only")).then(record).then(spawn).then(confirm)
      .expect(and { st.phase == "kept", spawned.length() == 1, log.length() == 1 })

  run redelivery_run =
    init.then(configure(true, false, "read-only")).then(offer("e1", "read-only")).then(record).then(spawn)
      .then(confirm).then(offer("e1", "read-only")).then(offer("e2", "none"))
      .expect(and { st.verdict == "in_process", spawned.length() == 1, log.length() == 2 })
}
