module History {
  // Verdicts and all list ordering are explicit. A finding of "" means
  // unavailable for a reject or needs_work row.
  type Row = { gate: str, execution: str, stepId: str, verdict: str, finding: str }
  type Count = { visits: int, rounds: int, finding: str, incomplete: bool }
  type Measure = { known: bool, value: int }
  type Config = { mode: str, priorCount: int, attemptLimit: int, budget: bool,
    visits: int, rounds: int, priorSound: bool, ledgerSound: bool, roots: str, needsH: bool }
  type Output = { rows: List[Row], visitsG: int, visitsH: int, roundsG: int, roundsH: int,
    violations: List[str], missing: List[str], clear: bool, state: str, refusal: str, stop: bool }
  type Input = { op: str, fixture: str, row: Row, kind: str, edge: str }
  type Snapshot = { phase: str, version: int, fence: int, output: Output }

  var input: Input
  var fixture: str
  var rows: List[Row]
  var phase: str
  var result: Output
  var durable: Snapshot
  var baseline: Snapshot

  pure val emptyRow: Row = {gate: "", execution: "", stepId: "", verdict: "", finding: ""}
  pure val initialInput: Input = {op: "init", fixture: "", row: emptyRow, kind: "", edge: ""}
  pure val empty: Output = {rows: [], visitsG: 0, visitsH: 0, roundsG: 0, roundsH: 0,
    violations: [], missing: [], clear: false, state: "", refusal: "", stop: false}
  pure val initial: Snapshot = {phase: "ready", version: 1, fence: 0, output: empty}

  pure def judgment(gate: str, verdict: str, finding: str): Row =
    {gate: gate, execution: "e", stepId: "review", verdict: verdict, finding: finding}
  pure val a = judgment("g", "rejected", "A")
  pure val b = judgment("g", "needs_work", "B")
  pure val h = judgment("h", "rejected", "A")
  pure val pass = judgment("g", "accepted", "")
  pure val passH = judgment("h", "accepted", "")
  pure val unknown = judgment("g", "rejected", "")

  pure val cases = Set("first", "prior_last", "solo", "solo_budget", "single", "round",
    "different", "reset", "unknown_run", "order", "reverse", "repeat", "stale", "duplicate",
    "missing_prior", "corrupt", "human", "empty_report", "human_clear")

  pure def source(name: str): List[Row] =
    if (Set("solo", "solo_budget", "repeat").contains(name)) [pass, pass]
    else if (name == "single") [pass]
    else if (name == "round") [a, h, a]
    else if (name == "different") [a, b]
    else if (name == "reset") [a, pass, a]
    else if (name == "unknown_run") [unknown, a, a]
    else if (name == "order") [a, passH, pass]
    else if (name == "reverse") [pass, passH, a]
    else if (Set("stale", "duplicate", "corrupt", "human_clear").contains(name)) [pass]
    else if (name == "human") [a]
    else []
  pure def config(name: str): Config = {
    mode: if (Set("human", "human_clear").contains(name)) "human"
      else if (Set("order", "reverse", "repeat", "stale", "duplicate", "corrupt", "empty_report").contains(name))
        "report" else "candidate",
    priorCount: if (name == "first" or name == "empty_report") 0 else 1,
    attemptLimit: if (name == "prior_last") 1 else 3,
    budget: Set("first", "prior_last", "solo_budget").contains(name),
    visits: if (Set("solo", "solo_budget", "single", "repeat").contains(name)) 1 else
      if (Set("round", "different", "reset", "unknown_run").contains(name)) 4 else 2,
    rounds: 2,
    priorSound: name != "missing_prior",
    ledgerSound: name != "corrupt" and name != "duplicate",
    needsH: name == "order" or name == "reverse",
    roots: if (name == "stale") "e_new" else if (name == "duplicate") "e_e" else "e"
  }

  pure val zero: Count = {visits: 0, rounds: 0, finding: "", incomplete: false}
  pure def tally(s: Count, j: Row): Count =
    if (j.verdict == "accepted") { ...zero, visits: s.visits + 1 }
    else if (j.finding == "") { ...zero, visits: s.visits + 1, incomplete: true }
    else { ...s, visits: s.visits + 1, finding: j.finding,
      rounds: if (j.finding == s.finding) s.rounds + 1 else 1 }
  pure def count(rows: List[Row], gate: str): Count =
    rows.foldl(zero, (s, j) => if (j.gate == gate) tally(s, j) else s)

  // Independent list specification. Indices after the latest reset or differing
  // identity form the proven run; only acceptance clears incompleteness.
  pure def specCount(rows: List[Row], gate: str): Count = {
    val q = rows.select(j => j.gate == gate)
    val end = q.length()
    val last = if (end == 0) "" else if (q.nth(end - 1).verdict == "accepted") "" else q.nth(end - 1).finding
    val reset = q.indices().fold(0, (k, n) =>
      if (q.nth(n).verdict == "accepted" and n + 1 > k) n + 1 else k)
    val broken = q.indices().fold(reset, (k, n) =>
      if (q.nth(n).finding != last and n + 1 > k) n + 1 else k)
    {visits: end, rounds: if (last == "") 0 else end - broken, finding: last,
      incomplete: q.indices().exists(n => n >= reset and q.nth(n).finding == "")}
  }
  pure def flags(c: Config, x: Count, gate: str, measured: bool): List[str] =
    (if (measured and x.visits > c.visits) [if (gate == "g") "gateVisits:g" else "gateVisits:h"] else []).concat(
     if (measured and x.visits > 0 and (not(x.incomplete) or x.finding != "") and x.rounds >= c.rounds)
       [if (gate == "g") "repeatedFindings:g" else "repeatedFindings:h"] else [])
  pure def finish(c: Config, entries: List[Row], x: Count, y: Count, accepted: bool): Output = {
    val measured = c.priorSound and c.ledgerSound and
      (entries.length() > 0 or (c.mode == "candidate" and c.priorCount == 0))
    val hard = c.mode == "candidate" and c.budget and c.priorCount >= c.attemptLimit
    val byGate = flags(c, x, "g", measured).concat(flags(c, y, "h", measured))
    val visits = byGate.select(code => Set("gateVisits:g", "gateVisits:h").contains(code))
    val rounds = byGate.select(code => Set("repeatedFindings:g", "repeatedFindings:h").contains(code))
    val violations = visits.concat(rounds).concat(if (hard) ["attemptBudget"] else [])
    val missing = (if (not(measured) or x.incomplete or y.incomplete) ["convergence"] else []).concat(
      if (not(c.ledgerSound) and c.mode == "report") ["gateEvidence"] else [])
    val clear = accepted and measured and violations.length() == 0 and missing.length() == 0
    val refusal = if (c.mode == "candidate") {
      if (violations.length() > 0) "Guard_Exhausted" else if (missing.length() > 0) "Guard_Evidence_Unavailable" else ""
    } else if (c.mode == "human" and not(clear)) "Acceptance_Not_Clear" else ""
    {rows: if (c.ledgerSound and c.mode != "candidate") entries else [],
      visitsG: x.visits, visitsH: y.visits, roundsG: x.rounds, roundsH: y.rounds,
      violations: violations, missing: missing, clear: clear, refusal: refusal, stop: false,
      state: if (c.mode == "candidate") (if (refusal == "") "running" else "")
        else if (clear) "succeeded" else "needsDecision"}
  }
  pure def assess(c: Config, entries: List[Row]): Output = {
    val sound = if (c.ledgerSound) entries else []
    val last = sound.foldl(emptyRow, (seen, j) => if (j.gate == "g") j else seen)
    val lastH = sound.foldl(emptyRow, (seen, j) => if (j.gate == "h") j else seen)
    val accepted = c.mode != "candidate" and last.verdict == "accepted" and c.roots == "e"
      and (not(c.needsH) or lastH.verdict == "accepted")
    finish(c, sound, count(sound, "g"), count(sound, "h"), accepted)
  }
  pure def spec(c: Config, entries: List[Row]): Output = {
    val sound = if (c.ledgerSound) entries else []
    val ordinals = sound.indices()
    val acceptance = c.mode != "candidate" and c.roots == "e" and
      (if (c.needsH) Set("g", "h") else Set("g")).forall(g =>
        ordinals.exists(i => sound.nth(i).gate == g and sound.nth(i).verdict == "accepted" and
          not(ordinals.exists(j => j > i and sound.nth(j).gate == g))))
    finish(c, sound, specCount(sound, "g"), specCount(sound, "h"), acceptance)
  }

  pure val maxCount = 18446744073709551615
  pure val maxMs = 9223372036854
  pure val limits = Set("attempt", "token", "wall", "proposal", "visits", "rounds", "stall")
  pure val edges = Set("disabled", "zero", "below", "equal", "over", "unknown", "maximum", "overflow")
  pure def bounded(kind: str): bool = kind == "wall" or kind == "stall"
  pure def scalar(kind: str, edge: str): Output = {
    val canApply = edge != "disabled"
    val ceiling = if (bounded(kind)) maxMs else maxCount
    val limit = if (edge == "zero") 0 else if (edge == "maximum") ceiling else
      if (edge == "overflow") ceiling + 1 else 2
    val observation: Measure = {
      known: edge != "unknown",
      value: if (edge == "over") 3 else if (edge == "equal" or edge == "unknown") 2
        else if (edge == "maximum") ceiling else if (edge == "zero") 0 else 1
    }
    val supported = limit <= ceiling and not(kind == "stall" and limit == 0)
    val trip = canApply and supported and
      (if (kind == "visits") observation.value > limit else observation.value >= limit)
    val missing = canApply and supported and not(observation.known)
    { ...empty, violations: if (trip) [kind] else [], missing: if (missing) [kind] else [],
      refusal: if (not(supported)) "Guard_Unsupported" else if (trip) "Guard_Exhausted"
        else if (missing) "Guard_Evidence_Unavailable" else "" }
  }
  pure def scalarResult(kind: str, known: bool, trip: bool): Output =
    { ...empty, missing: if (known) [] else [kind], violations: if (trip) [kind] else [],
      refusal: if (trip) "Guard_Exhausted" else if (not(known)) "Guard_Evidence_Unavailable" else "" }
  pure def shape(kind: str, edge: str): Output =
    if (kind == "monitor") {
      val interval = if (edge == "zero") 0 else if (edge == "over") 51 else 50
      { ...empty, refusal: if (interval <= 0 or interval > 50) "Guard_Unsupported" else "" }
    } else if (kind == "binding") {
      val typed = edge == "proposal"
      val exactStart = edge == "bound"
      scalarResult("proposal", typed or exactStart, typed)
    } else {
      val missing = edge == "missing_last"
      val costs = [{attemptId: 1, execution: "e", value: if (edge == "saturated") maxCount else 7, known: true},
        {attemptId: if (Set("distinct_attempts", "saturated").contains(edge)) 2 else 1,
          execution: "e", value: if (missing) 0 else 2, known: not(missing)}]
      val last = costs.indices().filter(i => not(costs.indices().exists(j =>
        j > i and costs.nth(i).attemptId == costs.nth(j).attemptId and costs.nth(i).execution == costs.nth(j).execution)))
      val total = last.fold(0, (n, i) => n + costs.nth(i).value)
      val capped = if (total > maxCount) maxCount else total
      scalarResult("token", last.forall(i => costs.nth(i).known), capped >= 7)
    }

  action init = all { input' = initialInput, fixture' = "", rows' = [], phase' = "init",
    result' = empty, durable' = initial, baseline' = initial }
  action apply(i: Input, name: str, rs: List[Row], p: str, r: Output, d: Snapshot, b0: Snapshot): bool =
    all {input' = i, fixture' = name, rows' = rs, phase' = p, result' = r, durable' = d, baseline' = b0}
  action selectFixture(name: str): bool = {
    val cfg = config(name)
    val base = if (name == "first") initial
      else if (cfg.mode == "candidate") { ...initial, phase: "scheduled", version: 4, fence: 2 }
      else if (cfg.mode == "human") { ...initial, phase: "needsDecision", version: 3, fence: 2 }
      else { ...initial, phase: "running", version: 2, fence: 1 }
    all {phase == "init", apply({ ...initialInput, op: "select", fixture: name }, name, [], "append", empty, base, base)}
  }
  action appendRow: bool = {
    val n = rows.length()
    if (phase == "append" and n < source(fixture).length()) {
      val j = source(fixture).nth(n)
      apply({ ...initialInput, op: "append", row: j }, fixture, rows.append(j), phase, result, durable, baseline)
    } else false
  }
  action assessRows: bool = all {
    phase == "append", rows == source(fixture),
    apply({ ...initialInput, op: "assess" }, fixture, rows, "assessed", assess(config(fixture), rows), durable, baseline)
  }
  action write(op: str): bool = {
    val cfg = config(fixture)
    val changed = op == "commit" and result.refusal == "" and cfg.mode != "human"
    val saved = if (changed) {phase: result.state, version: durable.version + 1,
      fence: durable.fence + 1, output: result} else durable
    all {phase == "assessed",
      apply({ ...initialInput, op: op }, fixture, rows,
        if (changed and fixture == "first") "first_running" else "terminal", result, saved, baseline)}
  }
  action emptyReport: bool = {
    val cfg = { ...config("first"), mode: "report" }
    all {phase == "first_running",
      apply({ ...initialInput, op: "report" }, fixture, [], "report_assessed",
        assess(cfg, []), durable, baseline)}
  }
  action finishFirst: bool = all {phase == "report_assessed",
    apply({ ...initialInput, op: "commit" }, fixture, [], "terminal", result,
      {phase: result.state, version: 3, fence: 2, output: result}, baseline)}
  action scalarCase(kind: str, edge: str): bool =
    all {phase == "init" or phase == "scalar", apply({ ...initialInput, op: "scalar", kind: kind, edge: edge },
      "", [], "scalar", if (limits.contains(kind)) scalar(kind, edge) else shape(kind, edge), initial, initial)}
  action reopen: bool = all {phase == "terminal" or phase == "scalar",
    apply({ ...initialInput, op: "reopen" }, fixture, rows, phase, result, durable, baseline)}

  action step = any {
    { nondet name = cases.oneOf() selectFixture(name) },
    { nondet k = limits.oneOf() nondet e = edges.oneOf() scalarCase(k, e) },
    { nondet e = Set("zero", "equal", "over").oneOf() scalarCase("monitor", e) },
    { nondet e = Set("bound", "unbound", "malformed", "proposal").oneOf() scalarCase("binding", e) },
    { nondet e = Set("last", "missing_last", "distinct_attempts", "saturated").oneOf() scalarCase("cost", e) },
    appendRow, assessRows, write("commit"), write("rollback"), emptyReport, finishFirst, reopen
  }

  val safe = and {
    durable.version >= baseline.version, durable.fence >= baseline.fence,
    durable.version - baseline.version == durable.fence - baseline.fence,
    durable.version - baseline.version <= (if (fixture == "first") 2 else 1),
    fixture != "" implies rows == source(fixture).slice(0, rows.length()),
    (phase == "assessed" or phase == "first_running" or (phase == "terminal" and fixture != "first"))
      implies result == spec(config(fixture), rows),
    (phase == "report_assessed" or (fixture == "first" and durable.version == 3))
      implies result == spec({ ...config("first"), mode: "report" }, []),
    (input.op == "rollback" or result.refusal != "") implies durable == baseline,
    durable != baseline implies (durable.phase == durable.output.state and
      (durable.phase == "running" or durable.output.rows == (if (config(fixture).ledgerSound) rows else []))),
    (phase == "terminal" and fixture == "human") implies durable == baseline,
    (phase == "assessed" and fixture == "solo") implies result == spec(config("solo_budget"), rows),
    (phase == "assessed" and fixture == "solo_budget") implies result == spec(config("solo"), rows),
    (phase == "terminal" and durable.phase == "succeeded") implies
      durable.output.clear and durable.output.violations.length() == 0 and durable.output.missing.length() == 0,
    (input.op == "scalar" and input.edge == "disabled") implies
      result.violations.length() == 0 and result.missing.length() == 0 and result.refusal == "",
    (input.op == "scalar" and input.edge == "equal" and input.kind == "visits")
      implies result.violations == [],
    (input.op == "scalar" and input.edge == "equal" and limits.contains(input.kind) and input.kind != "visits")
      implies result.violations == [input.kind],
    (input.op == "scalar" and limits.contains(input.kind) and input.edge == "overflow")
      implies result.refusal == "Guard_Unsupported",
    (input.op == "scalar" and input.edge == "unknown" and input.kind == "token")
      implies result.missing == ["token"] and result.refusal == "Guard_Exhausted",
  }

  val noFirst = not(fixture == "first" and durable.version == 3 and durable.fence == 2 and durable.phase == "needsDecision")
  val noPrior = not(fixture == "prior_last" and result.refusal == "Guard_Exhausted")
  val noSolo = not(fixture == "solo" and result.violations == ["gateVisits:g"])
  val noRound = not(fixture == "round" and result.violations == ["repeatedFindings:g"])
  val noOrder = not(fixture == "order" and durable.phase == "succeeded")
  val noRepeat = not(fixture == "repeat" and durable.output.rows == [pass, pass] and durable.output.visitsG == 2)

  run first_run = init.then(selectFixture("first")).then(assessRows).then(write("commit"))
    .expect(durable.phase == "running" and durable.version == 2 and durable.fence == 1)
    .then(emptyReport).then(finishFirst).then(reopen).expect(not(noFirst) and safe)
  run prior_run = init.then(selectFixture("prior_last")).then(assessRows).then(write("commit"))
    .expect(not(noPrior) and durable == baseline and safe)
  run solo_run = init.then(selectFixture("solo")).then(appendRow).then(appendRow).then(assessRows)
    .then(write("commit")).expect(not(noSolo) and durable == baseline and safe)
  run solo_budget_run = init.then(selectFixture("solo_budget")).then(appendRow).then(appendRow)
    .then(assessRows).expect(result.violations == ["gateVisits:g"] and safe)
  run single_run = init.then(selectFixture("single")).then(appendRow).then(assessRows)
    .then(write("commit")).expect(durable.phase == "running" and safe)
  run round_run = init.then(selectFixture("round")).then(appendRow).then(appendRow).then(appendRow)
    .then(assessRows).expect(not(noRound) and safe)
  run different_run = init.then(selectFixture("different")).then(appendRow).then(appendRow)
    .then(assessRows).expect(result.refusal == "" and safe)
  run reset_run = init.then(selectFixture("reset")).then(appendRow).then(appendRow).then(appendRow)
    .then(assessRows).expect(result.refusal == "" and safe)
  run unknown_run = init.then(selectFixture("unknown_run")).then(appendRow).then(appendRow).then(appendRow)
    .then(assessRows).expect(result.refusal == "Guard_Exhausted" and result.missing == ["convergence"] and safe)
  run order_run = init.then(selectFixture("order")).then(appendRow).then(appendRow).then(appendRow)
    .then(assessRows).then(write("commit")).expect(not(noOrder) and safe)
  run reverse_run = init.then(selectFixture("reverse")).then(appendRow).then(appendRow).then(appendRow)
    .then(assessRows).then(write("commit")).expect(durable.phase == "needsDecision" and safe)
  run repeat_run = init.then(selectFixture("repeat")).then(appendRow).then(appendRow).then(assessRows)
    .then(write("commit")).expect(not(noRepeat) and safe)
  run stale_run = init.then(selectFixture("stale")).then(appendRow).then(assessRows).then(write("commit"))
    .expect(durable.phase == "needsDecision" and safe)
  run duplicate_run = init.then(selectFixture("duplicate")).then(appendRow).then(assessRows)
    .expect(not(result.clear) and safe)
  run missing_prior_run = init.then(selectFixture("missing_prior")).then(assessRows)
    .expect(result.refusal == "Guard_Evidence_Unavailable" and safe)
  run corruption_run = init.then(selectFixture("corrupt")).then(appendRow).then(assessRows)
    .expect(not(result.clear) and result.rows == [] and safe)
  run human_run = init.then(selectFixture("human")).then(appendRow).then(assessRows).then(write("commit"))
    .expect(durable == baseline and result.refusal == "Acceptance_Not_Clear" and safe)
  run rollback_run = init.then(selectFixture("order")).then(appendRow).then(appendRow).then(appendRow)
    .then(assessRows).then(write("rollback")).then(reopen).expect(durable == baseline and safe)
  run scalar_attempt_run = init
    .then(scalarCase("attempt", "disabled")).expect(result.refusal == "" and safe)
    .then(scalarCase("attempt", "zero")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("attempt", "below")).expect(result.refusal == "" and safe)
    .then(scalarCase("attempt", "equal")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("attempt", "over")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("attempt", "unknown")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("attempt", "maximum")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("attempt", "overflow")).expect(result.refusal == "Guard_Unsupported" and safe)
  run scalar_token_run = init
    .then(scalarCase("token", "disabled")).expect(result.refusal == "" and safe)
    .then(scalarCase("token", "zero")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("token", "below")).expect(result.refusal == "" and safe)
    .then(scalarCase("token", "equal")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("token", "over")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("token", "unknown")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("token", "maximum")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("token", "overflow")).expect(result.refusal == "Guard_Unsupported" and safe)
  run scalar_wall_run = init
    .then(scalarCase("wall", "disabled")).expect(result.refusal == "" and safe)
    .then(scalarCase("wall", "zero")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("wall", "below")).expect(result.refusal == "" and safe)
    .then(scalarCase("wall", "equal")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("wall", "over")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("wall", "unknown")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("wall", "maximum")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("wall", "overflow")).expect(result.refusal == "Guard_Unsupported" and safe)
  run scalar_proposal_run = init
    .then(scalarCase("proposal", "disabled")).expect(result.refusal == "" and safe)
    .then(scalarCase("proposal", "zero")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("proposal", "below")).expect(result.refusal == "" and safe)
    .then(scalarCase("proposal", "equal")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("proposal", "over")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("proposal", "unknown")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("proposal", "maximum")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("proposal", "overflow")).expect(result.refusal == "Guard_Unsupported" and safe)
  run scalar_visits_run = init
    .then(scalarCase("visits", "disabled")).expect(result.refusal == "" and safe)
    .then(scalarCase("visits", "zero")).expect(result.refusal == "" and safe)
    .then(scalarCase("visits", "below")).expect(result.refusal == "" and safe)
    .then(scalarCase("visits", "equal")).expect(result.refusal == "" and safe)
    .then(scalarCase("visits", "over")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("visits", "unknown")).expect(result.refusal == "Guard_Evidence_Unavailable" and safe)
    .then(scalarCase("visits", "maximum")).expect(result.refusal == "" and safe)
    .then(scalarCase("visits", "overflow")).expect(result.refusal == "Guard_Unsupported" and safe)
  run scalar_rounds_run = init
    .then(scalarCase("rounds", "disabled")).expect(result.refusal == "" and safe)
    .then(scalarCase("rounds", "zero")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("rounds", "below")).expect(result.refusal == "" and safe)
    .then(scalarCase("rounds", "equal")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("rounds", "over")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("rounds", "unknown")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("rounds", "maximum")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("rounds", "overflow")).expect(result.refusal == "Guard_Unsupported" and safe)
  run scalar_stall_run = init
    .then(scalarCase("stall", "disabled")).expect(result.refusal == "" and safe)
    .then(scalarCase("stall", "zero")).expect(result.refusal == "Guard_Unsupported" and safe)
    .then(scalarCase("stall", "below")).expect(result.refusal == "" and safe)
    .then(scalarCase("stall", "equal")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("stall", "over")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("stall", "unknown")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("stall", "maximum")).expect(result.refusal == "Guard_Exhausted" and safe)
    .then(scalarCase("stall", "overflow")).expect(result.refusal == "Guard_Unsupported" and safe)
  run scalar_monitor_edges_run = init.then(scalarCase("monitor", "zero"))
    .expect(result.refusal == "Guard_Unsupported")
    .then(scalarCase("monitor", "equal")).expect(result.refusal == "")
    .then(scalarCase("monitor", "over")).expect(result.refusal == "Guard_Unsupported" and safe)
  run proposal_partition_run = init.then(scalarCase("binding", "bound")).expect(result.refusal == "")
    .then(scalarCase("binding", "proposal")).expect(result.refusal == "Guard_Exhausted")
    .then(scalarCase("binding", "malformed")).expect(result.refusal == "Guard_Evidence_Unavailable" and safe)
  run token_sources_run = init.then(scalarCase("cost", "last")).expect(result.refusal == "")
    .then(scalarCase("cost", "missing_last")).expect(result.refusal == "Guard_Evidence_Unavailable")
    .then(scalarCase("cost", "distinct_attempts")).expect(result.refusal == "Guard_Exhausted")
    .then(scalarCase("cost", "saturated")).expect(result.refusal == "Guard_Exhausted" and safe)
  run scalar_overflow_run = init.then(scalarCase("wall", "overflow")).expect(result.refusal == "Guard_Unsupported" and safe)
  run scalar_lower_bound_run = init.then(scalarCase("token", "unknown")).expect(result.refusal == "Guard_Exhausted" and safe)
  run scalar_monitor_run = init.then(scalarCase("monitor", "over")).expect(result.refusal == "Guard_Unsupported" and safe)
  run binding_run = init.then(scalarCase("binding", "unbound")).expect(result.refusal == "Guard_Evidence_Unavailable" and safe)
  run duplicate_cost_run = init.then(scalarCase("cost", "last")).expect(result.refusal == "" and safe)
}
