// Decisions under one key lock. Physical slot occupancy is an input to the
// desktop service, independent of the cohort folded from the durable rows.
module overlap {
  type Row = { id: int, revision: int, plan: int, instance: int, grant: int,
               phase: str, retired: bool, label: int }
  type Context = { rows: List[Row], count: int, held: int, row: int, nextId: int,
                   selected: int, selectedRev: int, authorized: bool, live: bool }
  type Event = { op: str, target: int, arg: int, before: Context, reason: str,
                 effect: str, first: bool, physical: str, policy: str, writer: str, fit: bool,
                 prepare: bool, reserved: bool, create: bool }
  type Frozen = { row: int, selected: int, selectedRev: int, nextId: int, sessions: List[int], count: int }
  pure val LIMIT = 9223372036854775807
  pure val empty: Row = { id: 0, revision: 0, plan: 0, instance: 0, grant: 0,
                         phase: "None", retired: false, label: 0 }
  pure val base: Context = { rows: [], count: 0, held: 0, row: 1, nextId: 1,
                            selected: 1, selectedRev: 1, authorized: true, live: true }
  pure def entry(id: int, revision: int, selection: int, phase: str): Row =
    { id: id, revision: revision, plan: selection, instance: selection + 10,
      grant: selection + 20, phase: phase, retired: false, label: 0 }
  pure def active(r: Row): bool = Set("Starting", "Running", "Cancelling").contains(r.phase)
  pure def liveRows(c: Context): List[Row] = c.rows.select(active)
  pure def refresh(c: Context): Context = {
    val live = liveRows(c)
    c.with("count", live.length()).with("held", if (live.length() == 0) 0 else live[live.length()-1].id)
  }
  pure def scan(c: Context): { seen: int, tail: int, bad: bool, starting: bool } =
    c.rows.foldl({ seen: 0, tail: 0, bad: false, starting: false }, (a, r) =>
      if (not(active(r))) a
      else { seen: a.seen + 1, tail: r.id,
             bad: a.bad or r.retired or r.id <= a.tail or (c.nextId != 0 and r.id >= c.nextId)
               or r.revision < 1 or r.revision > c.row or r.plan == 0 or r.instance == 0,
             starting: a.starting or r.phase == "Starting" })
  pure def validProjection(c: Context): bool = {
    val rs = liveRows(c)
    and {
      c.count == rs.length(), c.count >= 0, c.count <= 3,
      c.held == (if (rs.length() == 0) 0 else rs[rs.length()-1].id),
      rs.indices().forall(i => {
        val r = rs[i]
        not(r.retired) and r.id > 0 and (c.nextId == 0 or r.id < c.nextId)
          and r.revision >= 1 and r.revision <= c.row and r.plan != 0 and r.instance != 0
      }),
      rs.indices().forall(i => rs.indices().forall(j => i >= j or rs[i].id < rs[j].id)),
    }
  }
  pure def query(c: Context, op: str, mode: str, expected: int, frozenNext: int, selection: int): str = {
    val f = scan(c)
    if (not(c.authorized)) "Denied"
    else if (not(c.live)) "Not_Found"
    else if (expected != c.row) "Stale"
    else if (f.bad or c.count != f.seen or c.count < 0 or c.count > 3 or c.held != f.tail) "Invalid"
    else if (not((mode == "Concurrent_Run" and op == "Run") or (mode == "Future_Reload" and op == "Reload"))) "Invalid"
    else if (op == "Reload")
      if (f.starting) "Busy"
      else if (c.selected == selection and c.selectedRev == c.row) "None" else "Select"
    else if (c.count == 3) "Busy"
    else if (c.selected == 0 or c.selectedRev != c.row) "Unselected"
    else if (c.nextId == 0 or c.nextId >= LIMIT) "Exhausted"
    else if (c.nextId != frozenNext) "Stale"
    else "Reserve"
  }
  pure def admission(c: Context): Frozen =
    { row: c.row, selected: c.selected, selectedRev: c.selectedRev, nextId: c.nextId,
      sessions: liveRows(c).foldl([], (ids, r) => ids.append(r.id)), count: c.count }
  pure val noAdmission = admission(base).with("nextId", 0)
  pure def ev(op: str, target: int, arg: int, before: Context, decision: str, first: bool): Event = {
    val effect = Set("Select", "Reserve", "Update", "Signal", "Release").contains(decision)
    { op: op, target: target, arg: arg, before: before, reason: if (effect) "None" else decision,
      effect: if (effect) decision else "None", first: first, physical: "None",
      policy: "None", writer: "None", fit: false, prepare: false, reserved: false, create: false }
  }

  var c: Context
  var last: Event
  var frozen: int
  var frozenAdmission: Frozen
  var fullSeen: bool
  var raceSeen: bool
  var lockedWriter: bool

  action startHistory(enforceWriter: bool): bool = all {
    lockedWriter' = enforceWriter,
    c' = base, last' = ev("init", 0, 0, base, "None", false),
    frozenAdmission' = noAdmission,
    frozen' = 0, fullSeen' = false, raceSeen' = false,
  }

  action init = startHistory(false)
  action physicalInit = startHistory(true)

  action reserve(useFrozen: bool): bool = {
    val input = if (useFrozen) frozen else c.nextId
    // Preserve the historical query with its original input. The live
    // policy and pre-policy locked writer guard are separate observations.
    val decision = query(c, "Run", "Concurrent_Run", c.row, input, 0)
    val policy = query(c, "Run", "Concurrent_Run", c.row, c.nextId, 0)
    val consistent = not(useFrozen) or frozenAdmission == admission(c)
    val writer = if (consistent) policy else "Stale"
    val authorized = lockedWriter and writer == "Reserve"
    val advance = if (lockedWriter) authorized else decision == "Reserve"
    val outcome = ev("Run", input, if (useFrozen) 1 else 0, c, decision, false)
    val observed = outcome.with("policy", policy).with("writer", writer)
      .with("fit", authorized).with("prepare", authorized).with("reserved", authorized).with("create", authorized)
    all {
      not(useFrozen) or frozen != 0,
      c' = if (advance) refresh(c.with("rows", c.rows.append(entry(c.nextId, c.row, c.selected, "Starting")))
        .with("nextId", c.nextId + 1)) else c,
      last' = observed,
      lockedWriter' = lockedWriter,
      frozenAdmission' = frozenAdmission,
      frozen' = frozen,
      fullSeen' = (fullSeen or (decision == "Busy" and c.rows.length() == 3
        and c.rows[0].plan == 1 and c.rows[1].plan == 1 and c.rows[2].plan == 2
        and c.rows.select(r => r.phase != "Running").length() == 0)),
      raceSeen' = raceSeen,
    }
  }

  action freeze: bool = all {
    frozen == 0, c.nextId == 1,
    c' = c, last' = ev("freezeTwo", c.nextId, 0, c, "None", false),
    lockedWriter' = lockedWriter,
    frozenAdmission' = admission(c),
    frozen' = c.nextId, fullSeen' = fullSeen, raceSeen' = raceSeen,
  }

  action reload(selection: int): bool = {
    val decision = query(c, "Reload", "Future_Reload", c.row, c.nextId, selection)
    all {
      c' = if (decision == "Select") c.with("selected", selection).with("selectedRev", c.row) else c,
      last' = ev("Reload", selection, 0, c, decision, false),
      lockedWriter' = lockedWriter,
      frozenAdmission' = frozenAdmission,
      frozen' = frozen, fullSeen' = fullSeen,
      raceSeen' = (raceSeen or (decision == "Busy" and last.op == "Run" and last.arg == 1
        and last.reason == "Stale" and c.rows.length() == 1 and c.rows[0].id == frozen)),
    }
  }

  action target(op: str, id: int, arg: int): bool = {
    val found = c.rows.select(r => r.id == id)
    val r = if (found.length() == 0) empty else found[0]
    val outcome = if (arg == 1) "Completed" else if (arg == 2) "Cancelled" else "Running"
    val decision =
      if (r == empty) "Not_Found"
      else if (op == "Start")
        if (r.phase == "Starting" and c.row == r.revision and c.selected == r.plan) "Update" else "Stale"
      else if (op == "Cancel")
        if (not(active(r))) "Settled" else if (arg == 0) "Unavailable"
        else if (r.phase == "Cancelling") "Signal" else "Update"
      else if (arg == 0) "Invalid"
      else if (active(r)) "Update" else if (r.phase == outcome) "None" else "Settled"
    val replacement = r.with("phase", if (op == "Start") "Running" else if (op == "Cancel") "Cancelling" else outcome)
      .with("label", if (op == "Cancel") arg else r.label)
    all {
      c' = if (decision == "Update") refresh(c.with("rows",
        c.rows.foldl([], (rs, rowItem) => rs.append(if (rowItem.id == id) replacement else rowItem)))) else c,
      last' = ev(op, id, arg, c, decision, op == "Cancel" and decision == "Update"),
      lockedWriter' = lockedWriter,
      frozenAdmission' = frozenAdmission,
      frozen' = frozen, fullSeen' = fullSeen, raceSeen' = raceSeen,
    }
  }

  // One-shot projection probes, using the same decision function as the
  // persistent history. Each fault changes the observation independently.
  pure val pair = [entry(1, 1, 1, "Running"), entry(2, 1, 1, "Running")]
  pure val two = refresh(base.with("rows", pair).with("nextId", 3))
  pure def malformed(k: int): Context =
    if (k == 1) two.with("rows", pair.replaceAt(0, pair[0].with("retired", true)))
    else if (k == 2) two.with("rows", pair.replaceAt(0, pair[1]))
    else if (k == 3) two.with("rows", [pair[1], pair[0]]).with("held", 1)
    else if (k == 4) two.with("rows", pair.replaceAt(0, pair[0].with("id", 0)))
    else if (k == 5) two.with("nextId", 2)
    else if (k == 6) two.with("count", -1)
    else if (k == 7) two.with("count", 4).with("nextId", 5)
      .with("rows", pair.append(entry(3, 1, 1, "Running")).append(entry(4, 1, 1, "Running"))).with("held", 4)
    else if (k == 8) two.with("held", 1)
    else if (k == 9) two.with("rows", pair.replaceAt(0, pair[0].with("revision", 0)))
    else if (k == 10) two.with("rows", pair.replaceAt(0, pair[0].with("revision", 2)))
    else if (k == 11) two.with("rows", pair.replaceAt(0, pair[0].with("plan", 0)))
    else if (k == 12) two.with("rows", pair.replaceAt(0, pair[0].with("instance", 0)))
    else if (k == 13) base.with("held", 1)
    else two.with("held", 0)

  action probe(k: int, precedence: int): bool = {
    val input = if (k <= 14) malformed(k)
      else if (k == 15 or k == 16) two
      else if (k == 17) base.with("selected", 0)
      else if (k == 18) base.with("selectedRev", 0)
      else if (k == 19) base.with("nextId", 0)
      else if (k == 20) base.with("nextId", LIMIT)
      else if (k == 21) base.with("nextId", LIMIT + 1)
      else base.with("nextId", LIMIT - 1)
    val ctx = input.with("authorized", precedence != 1).with("live", precedence == 0 or precedence == 3)
    val want = if (precedence == 0) 1 else 0
    val mode = if (k == 15) "None" else if (k == 16) "Future_Reload" else "Concurrent_Run"
    all {
      c == base, frozen == 0,
      c' = c, frozen' = frozen, fullSeen' = fullSeen, raceSeen' = raceSeen,
      lockedWriter' = lockedWriter, frozenAdmission' = frozenAdmission,
      last' = ev("probe", k, precedence, ctx, query(ctx, "Run", mode, want, ctx.nextId, 0), false),
    }
  }

  action slotProbe(occupied: int): bool = all {
    c == base, frozen == 0,
    c' = c, frozen' = frozen, fullSeen' = fullSeen, raceSeen' = raceSeen,
    lockedWriter' = lockedWriter, frozenAdmission' = frozenAdmission,
    last' = ev("slotProbe", occupied, 0, c, query(c, "Run", "Concurrent_Run", 1, 1, 0), false)
      .with("physical", if (occupied == 3) "Busy" else "Pending"),
  }

  action step = any {
    all { c.nextId <= 3 or c.count == 3, reserve(false) },
    reserve(true), freeze, reload(1), reload(2), slotProbe(2), slotProbe(3),
    {
      nondet id = 1.to(4).oneOf()
      any { target("Start", id, 0), target("Cancel", id, 0), target("Cancel", id, 1),
            target("Settle", id, 0), target("Settle", id, 1), target("Settle", id, 2) }
    },
    {
      nondet k = 1.to(22).oneOf()
      probe(k, 0)
    },
    {
      nondet precedence = 1.to(3).oneOf()
      probe(1, precedence)
    },
  }

  val safe = and {
    validProjection(c), c.nextId >= 1 and c.nextId <= 4,
    c.rows.indices().forall(i => c.rows[i].id == i + 1),
    c.rows.indices().forall(i => c.rows[i].instance == c.rows[i].plan + 10 and c.rows[i].grant == c.rows[i].plan + 20),
    frozenAdmission.nextId == frozen,
    last.op == "Run" implies {
      val advanced = if (lockedWriter) last.reserved else last.effect == "Reserve"
      and {
        last.policy == query(last.before, "Run", "Concurrent_Run", last.before.row, last.before.nextId, 0),
        last.writer == (if (last.arg == 1 and frozenAdmission != admission(last.before)) "Stale" else last.policy),
        last.fit == (lockedWriter and last.writer == "Reserve"), last.prepare == last.fit,
        last.reserved == last.fit, last.create == last.fit,
        if (advanced) c.nextId == last.before.nextId + 1 else c == last.before,
      }
    },
    last.reason != "None" implies last.effect == "None",
    last.op == "probe" implies c == base,
    last.op == "probe" and last.arg == 0 and last.target <= 14 implies
      (not(validProjection(last.before)) and last.reason == "Invalid"),
    (last.op == "Cancel" or last.op == "Settle" or last.op == "Start") implies and {
      c.rows.length() == last.before.rows.length(),
      c.rows.indices().forall(i => {
        val before = last.before.rows[i]
        val after = c.rows[i]
        if (before.id != last.target or last.effect != "Update") before == after
        else before.id == after.id and before.revision == after.revision and before.plan == after.plan
          and before.instance == after.instance and before.grant == after.grant and active(before)
      }),
    },
  }

  // Reconstruct both Run successors from the recorded preimage and request.
  // Neither the reported verdicts nor the callback bits authorize this append.
  val runSuccessor = last.op == "Run" implies {
    val before = last.before
    val historical = query(before, "Run", "Concurrent_Run", before.row, last.target, 0)
    val policy = query(before, "Run", "Concurrent_Run", before.row, before.nextId, 0)
    val guardMatches = last.arg == 0 or frozenAdmission == admission(before)
    val writer = if (guardMatches) policy else "Stale"
    val historicalReserve = historical == "Reserve"
    val writerReserve = writer == "Reserve"
    val physicalSuccess = lockedWriter and writerReserve
    val rows = before.rows.append(entry(before.nextId, before.row, before.selected, "Starting"))
    val appended = before.with("rows", rows).with("nextId", before.nextId + 1)
      .with("count", rows.select(active).length()).with("held", before.nextId)
    val expected = if (lockedWriter) (if (writerReserve) appended else before)
      else if (historicalReserve) appended else before
    and {
      if (last.arg == 0) last.target == before.nextId
      else last.arg == 1 and frozen != 0 and last.target == frozen,
      last.reason == (if (historicalReserve) "None" else historical),
      last.effect == (if (historicalReserve) "Reserve" else "None"),
      not(last.first), last.physical == "None",
      last.policy == policy, last.writer == writer,
      last.fit == physicalSuccess, last.prepare == physicalSuccess,
      last.reserved == physicalSuccess, last.create == physicalSuccess,
      c == expected,
      writerReserve implies historicalReserve,
      historicalReserve and writer == "Stale" implies and {
        last.arg == 1, before.nextId == frozen, before.selected != frozenAdmission.selected,
      },
    }
  }

  val frozenCapture = and {
    if (frozen == 0) frozenAdmission == noAdmission
    else and {
      frozen == 1, frozenAdmission.nextId == 1,
      frozenAdmission.row == 1, frozenAdmission.selectedRev == 1,
      Set(1, 2).contains(frozenAdmission.selected),
      frozenAdmission.count == 0, frozenAdmission.sessions == [],
    },
    last.op == "freezeTwo" implies and {
      c == last.before, frozen == last.target, frozenAdmission == admission(last.before),
    },
  }

  val equalReload = last.op == "Reload" implies {
    val before = last.before
    val eligible = before.authorized and before.live and validProjection(before)
      and not(before.rows.indices().exists(i => before.rows[i].phase == "Starting"))
    (eligible and last.target == before.selected and before.selectedRev == before.row) implies
      (c == before and last == ev("Reload", before.selected, 0, before, "None", false))
  }

  val noFull = not(fullSeen)
  val noRace = not(raceSeen)
  action twoRunning = init.then(reserve(false)).then(target("Start", 1, 0))
    .then(reserve(false)).then(target("Start", 2, 0))
  run full_run = twoRunning.then(reload(2)).then(reserve(false)).then(target("Start", 3, 0)).then(reserve(false))
    .expect(safe and not(noFull)).then(reload(1)).expect(last.effect == "Select")
    .then(reload(1)).expect(safe and last.reason == "None" and last.effect == "None")
  run race_run = init.then(freeze).then(reserve(true)).then(reserve(true))
    .expect(last.reason == "Stale").then(reload(2)).expect(safe and not(noRace))
  run frozen_full_writer_run = physicalInit.then(freeze).then(reserve(false)).then(reserve(false)).then(reserve(false))
    .then(reserve(true)).expect(safe and last.reason == "Busy" and last.policy == "Busy"
      and last.writer == "Stale" and c == last.before)
  run frozen_selection_writer_run = physicalInit.then(freeze).then(reload(2)).then(reserve(true))
    .expect(safe and last.effect == "Reserve" and last.policy == "Reserve" and last.writer == "Stale"
      and c == last.before and c.nextId == frozen and c.count == 0)
  action recorded101 = freeze.then(reload(1))
    .then(reserve(true)).then(reserve(true)).then(reserve(true)).then(target("Settle", 1, 0))
    .then(reload(2)).then(target("Cancel", 1, 1)).then(reload(1))
    .then(reserve(true)).then(reserve(true)).then(reserve(true)).then(reserve(false)).then(reserve(false))
    .then(reserve(true))
  run abstract_101_policy_run = init.then(recorded101)
    .expect(safe and last.reason == "Busy" and last.effect == "None" and c == last.before)
  run frozen_101_writer_run = physicalInit.then(recorded101)
    .expect(safe and last.reason == "Busy" and last.policy == "Busy"
      and last.writer == "Stale" and c == last.before and c.count == 3)
  run cancel_run = twoRunning.then(target("Cancel", 4, 1)).expect(last.reason == "Not_Found")
    .then(target("Cancel", 1, 0)).expect(last.reason == "Unavailable")
    .then(target("Cancel", 1, 1)).expect(last.effect == "Update" and last.first)
    .then(target("Cancel", 1, 1)).expect(last.effect == "Signal" and not(last.first))
    .then(target("Settle", 1, 1)).expect(last.effect == "Update")
    .then(target("Cancel", 1, 1)).expect(last.reason == "Settled")
    .then(target("Settle", 1, 1)).expect(last.reason == "None" and last.effect == "None")
    .then(target("Settle", 1, 2)).expect(safe and last.reason == "Settled")
  run precedence_run = init.then(probe(1, 1)).expect(last.reason == "Denied")
    .then(probe(1, 2)).expect(last.reason == "Not_Found")
    .then(probe(1, 3)).expect(last.reason == "Stale").then(probe(1, 0)).expect(safe and last.reason == "Invalid")
  run invalid_projection_run = init.then(probe(1, 0)).then(probe(2, 0)).then(probe(3, 0)).then(probe(4, 0))
    .then(probe(5, 0)).then(probe(6, 0)).then(probe(7, 0)).then(probe(8, 0))
    .then(probe(9, 0)).then(probe(10, 0)).then(probe(11, 0)).then(probe(12, 0))
    .then(probe(13, 0)).then(probe(14, 0)).expect(safe)
    .then(probe(15, 0)).expect(last.reason == "Invalid").then(probe(16, 0)).expect(safe and last.reason == "Invalid")
  run physical_slots_run = init.then(slotProbe(3)).expect(last.effect == "Reserve" and last.physical == "Busy")
    .then(slotProbe(2)).expect(safe and last.effect == "Reserve" and last.physical == "Pending")
  run next_boundary_run = init.then(probe(17, 0)).expect(last.reason == "Unselected")
    .then(probe(18, 0)).expect(last.reason == "Unselected")
    .then(probe(19, 0)).expect(last.reason == "Exhausted")
    .then(probe(20, 0)).expect(last.reason == "Exhausted")
    .then(probe(21, 0)).expect(last.reason == "Exhausted")
    .then(probe(22, 0)).expect(safe and last.effect == "Reserve")

  pure val emptyB = base.with("selected", 2)
  pure def firstStarting(selection: int): Context =
    base.with("selected", selection).with("rows", [entry(1, 1, selection, "Starting")])
      .with("nextId", 2).with("count", 1).with("held", 1)

  def hasCapture(selection: int): bool =
    frozen == 1 and frozenAdmission == admission(base.with("selected", selection))
  def observedEqualReload(selection: int): bool =
    equalReload and last.op == "Reload" and last.target == selection
      and last.reason == "None" and last.effect == "None"
  val equalReloadOfB = observedEqualReload(2) and c == emptyB and hasCapture(1)
  val frozenARefusedOnB = safe and runSuccessor and hasCapture(1) and last.before == emptyB
    and last.op == "Run" and last.target == 1 and last.arg == 1
    and last.reason == "None" and last.effect == "Reserve"
    and last.policy == "Reserve" and last.writer == "Stale"
    and not(last.fit) and not(last.prepare) and not(last.reserved) and not(last.create)
  val physicalReserve = safe and runSuccessor and lockedWriter and last.op == "Run" and last.writer == "Reserve"

  action recorded109Prefix = probe(1, 3).then(slotProbe(2)).then(freeze)
    .expect(frozenCapture and hasCapture(1))
    .then(target("Settle", 3, 2)).then(target("Cancel", 4, 0)).then(target("Cancel", 4, 0))
    .then(reload(2)).then(reload(2)).expect(equalReloadOfB)
    .then(target("Cancel", 4, 0)).then(target("Cancel", 2, 0))
    .then(reload(2)).expect(equalReloadOfB).then(reserve(true))

  run physical_109_prefix_run = physicalInit.then(recorded109Prefix)
    .expect(frozenARefusedOnB and lockedWriter and c == emptyB)
  run equal_a_run = physicalInit.then(freeze).then(reload(1))
    .expect(observedEqualReload(1) and c == base and hasCapture(1))
    .then(reserve(true)).expect(physicalReserve and last.arg == 1 and hasCapture(1) and c == firstStarting(1))
  run repeated_b_run = physicalInit.then(freeze).then(reload(2)).then(reload(2)).expect(equalReloadOfB)
    .then(reserve(true)).expect(frozenARefusedOnB and lockedWriter and c == emptyB)
  run captured_b_run = physicalInit.then(reload(2)).then(freeze).expect(frozenCapture and hasCapture(2))
    .then(reserve(true)).expect(physicalReserve and last.arg == 1 and hasCapture(2) and c == firstStarting(2))
  run fresh_b_after_refusal_run = physicalInit.then(freeze).then(reload(2)).then(reserve(true))
    .expect(frozenARefusedOnB and lockedWriter and c == emptyB)
    .then(reserve(false)).expect(physicalReserve and last.arg == 0
      and last.before == emptyB and hasCapture(1) and c == firstStarting(2))

  // Export explicitly as historical .baseline diagnostics outside _run$ discovery.
  run historical_109_min = init.then(freeze).then(reload(2)).then(reserve(true))
    .expect(frozenARefusedOnB and not(lockedWriter) and c == firstStarting(2))
  run historical_109_prefix = init.then(recorded109Prefix)
    .expect(frozenARefusedOnB and not(lockedWriter) and c == firstStarting(2))
}
