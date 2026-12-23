// State and refusal paths of the local loop baseline, over the rules of
// odin/loopbaseline. Every step records its inputs in inp. The replay feeds
// only those inputs to the public Odin transitions. This model does not
// certify SQLite, the filesystem or the run reader.
module loop_baseline {
  type Gate = { step: int, dec: str }
  type Evidence = { id: int, rev: int, contract: int, gates: List[Gate] }
  type Baseline = { present: bool, gen: int, ev: Evidence, note: int }
  type Input = {
    op: str, writer: int, force: bool, note: int, confirmed: bool,
    granted: List[int], live: Evidence, proposed: Evidence,
  }

  pure val noEv: Evidence = { id: 0, rev: 0, contract: 0, gates: [] }
  pure val noIn: Input = {
    op: "init", writer: 0, force: false, note: 0, confirmed: false,
    granted: [], live: noEv, proposed: noEv,
  }

  var row: Baseline
  var before: Baseline
  var seen: int -> int
  var inp: Input
  var reason: str
  var compared: int
  var regressed: bool
  var code: int

  pure def current(stored: Evidence, live: Evidence): str =
    if (stored.id != live.id or stored.rev != live.rev) "Stale_Grant"
    else if (stored.contract != live.contract) "Contract_Mismatch"
    else if (stored.gates != live.gates) "Stale_Evidence"
    else "None"

  pure def writeReason(op: str, force: bool, expected: int, r: Baseline, live: Evidence, proposed: Evidence): str =
    if (expected != r.gen) "Stale_State"
    else if (op == "set" and proposed.gates.length() == 0) "No_Gates"
    else if (op == "set" and r.present and not(force)) "Exists"
    else if (r.present) current(r.ev, live)
    else "None"

  pure def lastDec(gates: List[Gate], stepId: int): str =
    gates.foldl("", (acc, g) => if (g.step == stepId) g.dec else acc)

  pure def rank(dec: str): int = if (dec == "rejected") 3 else 0

  pure def matchedGates(base: List[Gate], cand: List[Gate]): List[Gate] =
    cand.select(g => lastDec(base, g.step) != "")

  pure def anyWorse(base: List[Gate], cand: List[Gate]): bool =
    matchedGates(base, cand).foldl(false, (acc, g) => acc or rank(g.dec) > rank(lastDec(base, g.step)))

  pure def regressReason(r: Baseline, granted: List[int], live: Evidence, cand: Evidence): str = {
    pure val stored = if (r.present) r.ev.id else 0
    pure val others = granted.select(id => id != stored)
    if (stored == 0) {
      if (granted.length() > 0) "Grant_Unused" else "No_Baseline"
    } else if (others.length() == granted.length()) "Grant_Missing"
    else if (others.length() > 1) "Ambiguous"
    else if (current(r.ev, live) != "None") current(r.ev, live)
    else if (others.length() == 0) "No_Candidate"
    else if (cand.id != others[0]) "Grant_Missing"
    else if (cand.gates.length() == 0) "No_Candidate"
    else if (r.ev.contract != cand.contract) "Contract_Mismatch"
    else if (matchedGates(r.ev.gates, cand.gates).length() == 0) "No_Match"
    else "None"
  }

  action init = all {
    row' = { present: false, gen: 0, ev: noEv, note: 0 },
    before' = { present: false, gen: 0, ev: noEv, note: 0 },
    seen' = Map(1 -> 0, 2 -> 0),
    inp' = noIn,
    reason' = "None",
    compared' = 0,
    regressed' = false,
    code' = 0,
  }

  action observe(writer: int): bool = all {
    row' = row,
    before' = row,
    seen' = seen.set(writer, row.gen),
    inp' = noIn.with("op", "read").with("writer", writer),
    reason' = "None",
    compared' = 0,
    regressed' = false,
    code' = 0,
  }

  action reopen = all {
    row' = row,
    before' = row,
    seen' = Map(1 -> 0, 2 -> 0),
    inp' = noIn.with("op", "reopen"),
    reason' = "None",
    compared' = 0,
    regressed' = false,
    code' = 0,
  }

  action write(op: str, writer: int, force: bool, note: int, live: Evidence, proposed: Evidence, confirmed: bool): bool = {
    val why = writeReason(op, force, seen.get(writer), row, live, proposed)
    val changes = why == "None" and (op == "set" or row.present)
    val final = if (changes and not(confirmed)) "Not_Confirmed" else why
    val after =
      if (changes and final == "None") {
        if (op == "set") { present: true, gen: row.gen + 1, ev: proposed, note: note }
        else { present: false, gen: row.gen + 1, ev: noEv, note: 0 }
      } else row
    all {
      row' = after,
      before' = row,
      seen' = seen,
      inp' = { op: op, writer: writer, force: force, note: note, confirmed: confirmed,
               granted: [], live: live, proposed: proposed },
      reason' = final,
      compared' = 0,
      regressed' = false,
      code' = if (final == "None") 0 else 1,
    }
  }

  action regress(granted: List[int], live: Evidence, cand: Evidence): bool = {
    val why = regressReason(row, granted, live, cand)
    val count = if (why == "None") matchedGates(row.ev.gates, cand.gates).length() else 0
    val worse = why == "None" and anyWorse(row.ev.gates, cand.gates)
    all {
      row' = row,
      before' = row,
      seen' = seen,
      inp' = noIn.with("op", "regress").with("granted", granted).with("live", live).with("proposed", cand),
      reason' = why,
      compared' = count,
      regressed' = worse,
      code' = if (why == "None") { if (worse) 3 else 0 }
              else if (why == "No_Baseline" or why == "No_Candidate") 4
              else 1,
    }
  }

  pure val passedRun: Evidence = {
    id: 1, rev: 6, contract: 1,
    gates: [{ step: 2, dec: "passed" }, { step: 4, dec: "accepted" }],
  }
  pure val mixedRun: Evidence = {
    id: 2, rev: 9, contract: 1,
    gates: [{ step: 2, dec: "rejected" }, { step: 2, dec: "passed" }, { step: 4, dec: "accepted" }],
  }
  pure val rejectedRun: Evidence = { id: 3, rev: 4, contract: 1, gates: [{ step: 2, dec: "rejected" }] }
  pure val disjointRun: Evidence = { id: 4, rev: 4, contract: 1, gates: [{ step: 9, dec: "rejected" }] }
  pure val emptyRun: Evidence = { id: 5, rev: 3, contract: 1, gates: [] }
  pure val movedPassed: Evidence = passedRun.with("rev", 7)
  pure val foreignPassed: Evidence = passedRun.with("contract", 2)
  pure val foreignRejected: Evidence = rejectedRun.with("contract", 2)

  pure val runs = Set(passedRun, mixedRun, rejectedRun, disjointRun, emptyRun)
  pure val lives = Set(passedRun, mixedRun, rejectedRun, disjointRun, movedPassed, foreignPassed)

  action step = {
    nondet writer = Set(1, 2).oneOf()
    nondet force = Set(true, false).oneOf()
    nondet confirmed = Set(true, false).oneOf()
    nondet note = Set(0, 7).oneOf()
    nondet live = lives.oneOf()
    nondet proposed = runs.oneOf()
    nondet granted = Set([], [1], [2], [1, 2], [2, 3], [1, 3], [1, 2, 3], [1, 4], [1, 5]).oneOf()
    any {
      observe(writer),
      reopen,
      write("set", writer, force, note, live, proposed, confirmed),
      write("set", writer, force, note, row.ev, proposed, true),
      write("clear", writer, false, 0, live, noEv, confirmed),
      regress(granted, row.ev, proposed),
      regress(granted, live, proposed),
    }
  }

  val inv = and {
    row.present or (row.ev == noEv and row.note == 0),
    reason != "None" implies row == before,
    row.gen >= before.gen,
    row.gen <= before.gen + 1,
    (inp.op == "set" and reason == "None") implies (not(before.present) or inp.force),
    regressed implies compared > 0,
  }

  // Passed to rejected regresses. The reverse and a tie do not.
  run orderTest = init
    .then(write("set", 1, false, 7, noEv, passedRun, true))
    .then(regress([1, 3], passedRun, rejectedRun))
    .expect(regressed and code == 3 and compared == 1)
    .then(regress([1, 2], passedRun, mixedRun))
    .expect(regressed and code == 3 and compared == 3)
    .then(observe(1))
    .then(write("set", 1, true, 0, passedRun, rejectedRun, true))
    .then(regress([3, 1], rejectedRun, passedRun))
    .expect(not(regressed) and code == 0 and compared == 1)

  // The last old occurrence counts and a later pass cannot cancel a regression.
  run lastGateTest = init
    .then(write("set", 1, false, 0, noEv, mixedRun, true))
    .then(regress([2, 3], mixedRun, rejectedRun))
    .expect(regressed and code == 3)

  run forceTest = init
    .then(write("set", 1, false, 7, noEv, passedRun, true))
    .then(observe(1))
    .then(write("set", 1, false, 0, passedRun, mixedRun, true))
    .expect(reason == "Exists" and row.note == 7)
    .then(write("set", 1, true, 0, passedRun, mixedRun, true))
    .expect(reason == "None" and row.ev == mixedRun and row.note == 0)

  run staleRevisionTest = init
    .then(write("set", 1, false, 0, noEv, passedRun, true))
    .then(observe(1))
    .then(write("set", 1, true, 0, movedPassed, mixedRun, true))
    .expect(reason == "Stale_Grant" and row.ev == passedRun)
    .then(write("clear", 1, false, 0, movedPassed, noEv, true))
    .expect(reason == "Stale_Grant" and row.present)

  run contractTest = init
    .then(write("set", 1, false, 0, noEv, passedRun, true))
    .then(observe(1))
    .then(write("clear", 1, false, 0, foreignPassed, noEv, true))
    .expect(reason == "Contract_Mismatch" and row.present)
    .then(regress([1, 3], passedRun, foreignRejected))
    .expect(reason == "Contract_Mismatch" and code == 1)

  run zeroMatchTest = init
    .then(write("set", 1, false, 0, noEv, passedRun, true))
    .then(regress([1, 4], passedRun, disjointRun))
    .expect(reason == "No_Match" and code == 1)
    .then(regress([1, 5], passedRun, emptyRun))
    .expect(reason == "No_Candidate" and code == 4)
    .then(regress([1], passedRun, noEv))
    .expect(code == 4)
    .then(regress([1, 2, 3], passedRun, mixedRun))
    .expect(reason == "Ambiguous" and code == 1)
    .then(regress([3], passedRun, rejectedRun))
    .expect(reason == "Grant_Missing")

  run absentTest = init
    .then(regress([], noEv, noEv))
    .expect(reason == "No_Baseline" and code == 4)
    .then(regress([1], noEv, passedRun))
    .expect(reason == "Grant_Unused" and code == 1)
    .then(write("clear", 1, false, 0, noEv, noEv, true))
    .expect(reason == "None" and row.gen == 0)
    .then(write("set", 1, false, 0, noEv, emptyRun, true))
    .expect(reason == "No_Gates" and not(row.present))

  run publishTest = init
    .then(write("set", 1, false, 7, noEv, passedRun, false))
    .expect(reason == "Not_Confirmed" and not(row.present) and row.gen == 0)
    .then(write("set", 1, false, 7, noEv, passedRun, true))
    .expect(row.present)

  run writersTest = init
    .then(observe(1))
    .then(observe(2))
    .then(write("set", 1, false, 0, noEv, passedRun, true))
    .then(write("set", 2, true, 0, passedRun, mixedRun, true))
    .expect(reason == "Stale_State" and row.ev == passedRun)
    .then(reopen)
    .then(observe(2))
    .then(write("clear", 2, false, 0, passedRun, noEv, true))
    .expect(not(row.present) and row.gen == 2)
    .then(write("set", 1, false, 0, noEv, passedRun, true))
    .expect(reason == "Stale_State" and not(row.present))
}
