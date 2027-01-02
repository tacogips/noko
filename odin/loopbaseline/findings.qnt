// Publication of committed blocking findings, over the rules of
// odin/loopbaseline/findings.odin. Every step records its inputs in inp. The
// replay feeds only those inputs to the public Odin decision. This model does
// not certify the journal, the filesystem or the decoder.
module loop_findings {
  type Gate = { step: int, exec: int, dec: str }
  type Visit = { step: int, exec: int, sevs: List[int] }
  type Input = { op: str, gates: List[Gate], sets: List[Visit], gate: str, severity: int, confirmed: bool }
  type Ident = { visit: int, row: int }

  pure val noIn: Input = { op: "init", gates: [], sets: [], gate: "any", severity: 0, confirmed: false }

  var inp: Input
  var reason: str
  var rows: List[Ident]

  pure def validSeverity(s: int): bool = s >= 1 and s <= 4

  pure def checkVisit(g: Gate, sets: List[Visit], at: int): str =
    if (at >= sets.length()) "Missing_Set"
    else if (sets[at].step != g.step or sets[at].exec != g.exec) "Misbound_Set"
    else if (sets[at].sevs.length() == 0) "Invalid_Set"
    else if (sets[at].sevs.foldl(false, (bad, s) => bad or not(validSeverity(s)))) "Invalid_Set"
    else "None"

  pure def walk(gates: List[Gate], sets: List[Visit]): { why: str, used: int } =
    gates.foldl({ why: "None", used: 0 }, (acc, g) =>
      if (acc.why != "None" or g.dec != "rejected") acc
      else {
        val why = checkVisit(g, sets, acc.used)
        { why: why, used: if (why == "None") acc.used + 1 else acc.used }
      })

  pure def admission(gates: List[Gate], sets: List[Visit]): str = {
    val w = walk(gates, sets)
    if (w.why != "None") w.why
    else if (w.used != sets.length()) "Extra_Set"
    else "None"
  }

  pure def selected(sets: List[Visit], gate: str, severity: int): List[Ident] =
    if (gate == "accept") []
    else range(0, sets.length()).foldl([], (outer, i) =>
      range(0, sets[i].sevs.length()).foldl(outer, (acc, j) =>
        if (severity == 0 or sets[i].sevs[j] == severity) acc.append({ visit: i, row: j }) else acc))

  action init = all {
    inp' = noIn,
    reason' = "None",
    rows' = [],
  }

  action request(gates: List[Gate], sets: List[Visit], gate: str, severity: int, confirmed: bool): bool = {
    val why = admission(gates, sets)
    val final = if (why != "None") why else if (not(confirmed)) "Not_Confirmed" else "None"
    all {
      inp' = { op: "select", gates: gates, sets: sets, gate: gate, severity: severity, confirmed: confirmed },
      reason' = final,
      rows' = if (final == "None") selected(sets, gate, severity) else [],
    }
  }

  pure val repeated: List[Gate] = [
    { step: 2, exec: 2, dec: "rejected" }, { step: 2, exec: 5, dec: "passed" },
    { step: 2, exec: 8, dec: "rejected" }, { step: 4, exec: 9, dec: "accepted" },
  ]
  pure val passedOnly: List[Gate] = [{ step: 2, exec: 2, dec: "passed" }]
  pure val first: Visit = { step: 2, exec: 2, sevs: [3, 1] }
  pure val second: Visit = { step: 2, exec: 8, sevs: [3] }
  pure val whole: List[Visit] = [first, second]
  pure val corruptLater: List[Visit] = [first, second.with("sevs", [0])]
  pure val wrongTicket: List[Visit] = [first, second.with("exec", 7)]
  pure val missingLater: List[Visit] = [first]
  pure val surplus: List[Visit] = [first, second, second.with("exec", 11)]
  pure val emptyLater: List[Visit] = [first, second.with("sevs", [])]

  action step = {
    nondet gates = Set(repeated, passedOnly, []).oneOf()
    nondet sets = Set(whole, corruptLater, wrongTicket, missingLater, surplus, emptyLater, []).oneOf()
    nondet gate = Set("any", "review", "accept").oneOf()
    nondet severity = Set(0, 1, 2, 3, 4).oneOf()
    nondet confirmed = Set(true, false).oneOf()
    request(gates, sets, gate, severity, confirmed)
  }

  val inv = and {
    reason != "None" implies rows == [],
    inp.gate == "accept" implies rows == [],
    (inp.op == "select" and reason == "None") implies inp.confirmed,
    (inp.op == "select" and reason == "None") implies admission(inp.gates, inp.sets) == "None",
  }

  run repeatedVisitsTest = init
    .then(request(repeated, whole, "any", 0, true))
    .expect(reason == "None" and rows == [{ visit: 0, row: 0 }, { visit: 0, row: 1 }, { visit: 1, row: 0 }])
    .then(request(repeated, whole, "review", 3, true))
    .expect(rows == [{ visit: 0, row: 0 }, { visit: 1, row: 0 }])
    .then(request(repeated, whole, "accept", 0, true))
    .expect(reason == "None" and rows == [])

  run zeroResultsTest = init
    .then(request([], [], "any", 0, true))
    .expect(reason == "None" and rows == [])
    .then(request(passedOnly, [], "review", 4, true))
    .expect(reason == "None" and rows == [])
    .then(request(repeated, whole, "any", 4, true))
    .expect(reason == "None" and rows == [])

  run excludedCorruptionTest = init
    .then(request(repeated, corruptLater, "any", 1, true))
    .expect(reason == "Invalid_Set" and rows == [])
    .then(request(repeated, corruptLater, "accept", 0, true))
    .expect(reason == "Invalid_Set")
    .then(request(repeated, emptyLater, "any", 1, true))
    .expect(reason == "Invalid_Set")

  run wrongBindingTest = init
    .then(request(repeated, wrongTicket, "any", 0, true))
    .expect(reason == "Misbound_Set" and rows == [])
    .then(request(repeated, missingLater, "any", 1, true))
    .expect(reason == "Missing_Set" and rows == [])
    .then(request(repeated, surplus, "any", 0, true))
    .expect(reason == "Extra_Set" and rows == [])

  run lateFenceTest = init
    .then(request(repeated, whole, "any", 0, false))
    .expect(reason == "Not_Confirmed" and rows == [])
    .then(request([], [], "any", 0, false))
    .expect(reason == "Not_Confirmed")
}
