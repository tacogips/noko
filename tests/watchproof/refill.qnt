module refill {
  import prefix.* from "./prefix"

  type Slot = { index: int, key: Key, epoch: int, phase: str, engineId: int, lineUnits: int, session: str }
  type Input = { op: str, slot: int, key: Key, at: int, value: int, mode: str,
    cost: str, route: int, session: int, teardown: bool, engineId: int,
    lane: str, size: int, width: int, limit: int, tamper: str }
  type Closure = { key: Key, disposition: str, cause: str }
  type State = {
    lane: str, mode: str, size: int, width: int, limit: int, cap: int,
    source: str, next: int, done: Set[int], dropped: Set[int], slots: List[Slot],
    joined: bool, joinActive: Key, joinRevision: int, outputs: List[int], openedAt: int, openingRoom: int, batch: int,
    head: Head, status: str, reason: str, term: str, reopens: int,
    lastMs: int, terminalOp: str, terminalReason: str, decisive: Key,
    closed: List[Closure], uncertain: Set[Key],
    launched: int, pending: int, reported: int, unreported: int, zero: int,
    activeUnits: int, retiredUnits: int, overflow: bool, suffix: Set[Key]
  }
  var s: State
  var inp: Input

  pure val maxU64 = 18446744073709551615
  pure val runEnd = 20000
  pure def low(a: int, b: int): int = if (a < b) a else b
  pure def later(a: int, b: int): int = if (a < b) b else a
  pure def free(index: int): Slot =
    { index: index, key: noKey, epoch: 0, phase: "empty", engineId: 0, lineUnits: 0, session: "Absent" }
  pure def blank(op: str, at: int): Input =
    { op: op, slot: -1, key: noKey, at: at, value: 0, mode: "none", cost: "none",
      route: 0, session: 0, teardown: false, engineId: 0,
      lane: "none", size: 0, width: 0, limit: 0, tamper: "none" }
  pure val fresh: State =
    { lane: "none", mode: "Normal", size: 3, width: 2, limit: 4, cap: 1,
      source: "empty", next: 0, done: Set(), dropped: Set(), slots: [free(0), free(1)],
      joined: false, joinActive: noKey, joinRevision: 0, outputs: [], openedAt: 0, openingRoom: 0, batch: 0,
      head: emptyHead, status: "Idle", reason: "None", term: "None", reopens: 0,
      lastMs: 0, terminalOp: "None", terminalReason: "None", decisive: noKey,
      closed: [], uncertain: Set(),
      launched: 0, pending: 0, reported: 0, unreported: 0, zero: 0,
      activeUnits: 0, retiredUnits: 0, overflow: false, suffix: Set() }

  action init = all { s' = fresh, inp' = blank("init", 0) }
  action publishStep(x: State, input: Input): bool = all { s' = x, inp' = input }
  pure def reserve(x: State, e: Row): State =
    { ...x, head: selectCandidate(x.head, e, "candidate", true), lastMs: later(x.lastMs, e.sample),
      status: "Prepared", reason: "None" }
  pure def settleRow(kind: str, t: Slot, at: int, cost: str, units: int): Row =
    { ...row(kind, t.key, at), epoch: t.epoch, engineId: t.engineId + 1,
      route: 1, teardown: kind != "Complete",
      usageId: if (cost == "unknown") 0 else t.engineId + 2, cost: cost, units: units }
  pure def freeze(x: State, cause: str, op: str, why: str, decisive: Key, at: int): State = {
    // Keep the normalized Stop for the existing differential. The raw
    // terminal operation and definitive completion key are separate.
    val q = reserve(x, row(if (op == "Poll") "Poll" else "Stop", noKey, at))
    val workers = x.slots.foldl([], (a, t) => if (t.phase == "empty") a else {
      val c = { key: t.key, disposition: if (t.key == decisive) "Failure"
        else if (t.phase == "reserved") "Unlaunched" else "Uncertain",
        cause: if (t.key == decisive) cause else "None" }
      if (a.length() == 0) [c] else if (a[0].key.serial < c.key.serial) a.append(c) else [c, a[0]]
    })
    val withSource = if (x.source == "reserved" or x.source == "dispatched")
      [{ key: sourceKey, disposition: if (x.source == "reserved") "Unlaunched" else "Uncertain",
        cause: "None" }].concat(workers) else workers
    val closed = if (x.joined)
      withSource.append({ key: x.joinActive, disposition: "Unlaunched", cause: "None" }) else withSource
    { ...q, reason: cause, term: cause, terminalOp: op, terminalReason: why,
      decisive: decisive, closed: closed,
      uncertain: closed.foldl(Set(), (a, c) => if (c.disposition == "Uncertain") a.union(Set(c.key)) else a),
      dropped: workers.foldl(Set(), (a, c) => a.union(Set(c.key.item))) }
  }
  pure def stop(x: State, cause: str, at: int): State =
    freeze(x, cause, "Stop", "Watch_Budget", noKey, at)
  pure def shortReserve(x: State, at: int): State =
    freeze(x, "Step_Limit", "Reserve", "None", noKey, at)

  // Structural and engine checks admit the request first. Arbitration
  // chooses a row before the requested operation can change the prefix.
  action schedulerStep(proposal: State, input: Input): bool = {
    val lost = input.mode == "Clock_Lost"
    val at = if (lost) s.lastMs else input.at
    val x = if (input.op == "Cancel") freeze(s, "Cancelled", "Stop", "Cancel", noKey, at)
      else if (lost) freeze(s, "Timeout", "Stop", "Clock_Lost", noKey, at)
      else if (at < s.lastMs or at >= runEnd) freeze(s, "Timeout", "Poll", "None", noKey, at)
      else proposal
    publishStep(x, input)
  }
  pure def reject(x: State, reason: str): State = { ...x, status: "Refused", reason: reason }
  pure def live(x: State): int = if (x.term != "None") 0
    else x.slots.foldl(0, (a, t) => a + (if (t.phase == "empty") 0 else 1))
  pure def schedulerRoom(x: State): int = x.limit - x.head.i
  pure def allDone(x: State): bool = x.done.size() == x.size
  pure def joinKey(x: State): Key = { serial: x.size + 2, item: -2, attempt: 1 }
  pure def nextSlot(x: State): int = if (x.slots[0].phase == "empty") 0 else 1

  action configure(lane: str, mode: str, rowCount: int, width: int, limit: int): bool = all {
    s.lane == "none",
    publishStep({ ...s, lane: lane, mode: mode, size: rowCount, width: width, limit: limit },
      { ...blank("configure", 0), mode: mode, lane: lane, width: width, size: rowCount, limit: limit })
  }

  action source(op: str, at: int): bool = {
    val e = if (op == "Reserve") reserveRow(sourceKey, at)
            else if (op == "Dispatch") dispatchRow(sourceKey, at, s.head.rev + 1)
            else row("Complete", sourceKey, at)
    val x = if (op == "Reserve" and s.mode == "Window" and schedulerRoom(s) < s.size + 2)
      shortReserve(s, at)
      else { ...reserve(s, e), source: if (op == "Reserve") "reserved"
        else if (op == "Dispatch") "dispatched" else "done" }
    all {
      s.lane != "none", s.term == "None",
      (op == "Reserve" and s.source == "empty") or
        (op == "Dispatch" and s.source == "reserved") or (op == "Complete" and s.source == "dispatched"),
      schedulerStep(x, { ...blank(op, at), key: sourceKey })
    }
  }

  action issue(at: int): bool = {
    val boundary = s.next % s.width == 0
    val b = low(s.width, s.size - s.next)
    val short = s.mode == "Normal" and boundary and schedulerRoom(s) < b
    val key = workerKey(s.next, 1)
    val idx = nextSlot(s)
    val t = { ...free(idx), key: key, phase: "reserved", engineId: 1 }
    val x = if (live(s) == s.width or (short and live(s) > 0))
      { ...s, status: "Idle", reason: "None" }
      else if (short) shortReserve(s, at)
      else if (debit(s.head, s.limit, s.cap, "Reserve", 1) != "Applied")
        { ...stop(s, "Step_Limit", at), reason: "Root_Limit" }
      else {
        val q = reserve(s, reserveRow(key, at))
        { ...q, next: s.next + 1, slots: s.slots.replaceAt(idx, t),
          openedAt: if (boundary) s.next else s.openedAt,
          openingRoom: if (boundary) schedulerRoom(s) else s.openingRoom,
          batch: if (boundary) b else s.batch }
      }
    all {
      s.term == "None", s.source == "done", s.next < s.size,
      schedulerStep(x, { ...blank("Reserve", at), slot: idx, key: key })
    }
  }

  action worker(op: str, idx: int, at: int): bool = {
    val t = s.slots[idx]
    val epoch = if (op == "Dispatch") s.head.rev + 1 else t.epoch
    val start = op == "Start"
    val operation = if (start) startRow(t.key, at, epoch) else dispatchRow(t.key, at, epoch)
    val e = { ...operation, engineId: t.engineId + 1 }
    val q = reserve(s, e)
    all {
      s.term == "None",
      (op == "Dispatch" and t.phase == "reserved") or (op == "Start" and t.phase == "dispatched"),
      schedulerStep({ ...q, slots: s.slots.replaceAt(idx, { ...t, epoch: epoch,
        phase: if (start) "started" else "dispatched", engineId: e.engineId }),
        launched: s.launched + (if (start) 1 else 0), pending: s.pending + (if (start) 1 else 0) },
        { ...blank(op, at), key: t.key, slot: idx })
    }
  }

  pure def unitsIn(e: Row): int = if (e.cost == "reported") e.units else 0
  pure def fits(a: int, b: int): bool = a <= maxU64 and b <= maxU64 - a
  pure def closedCost(x: State, e: Row): State =
    { ...x, pending: x.pending - (if (e.usageId > 0) 1 else 0),
      reported: x.reported + (if (e.cost == "reported") 1 else 0),
      unreported: x.unreported + (if (e.cost == "absent") 1 else 0),
      zero: x.zero + (if (e.cost == "reported" and e.units == 0) 1 else 0) }

  pure def pairMatches(done: Row, usage: Row): bool = and {
    done.kind == "Complete" or done.kind == "Replace_Reserve" or done.kind == "Watch_Meta",
    usage.kind == "Usage", usage.engineId == done.engineId + 1,
    usage.key == done.key, usage.route == done.route, usage.sample == done.sample,
    usage.session == done.session, usage.teardown == done.teardown,
  }
  pure def pairedUsage(e: Row, tamper: str): Row =
    { ...e, kind: "Usage",
      key: if (tamper == "key") workerKey(1 - e.key.item, 1) else e.key,
      route: if (tamper == "route") e.route + 1 else e.route,
      sample: if (tamper == "sample") e.sample + 1 else e.sample,
      session: if (tamper == "session") e.session + 1 else e.session,
      teardown: if (tamper == "teardown") not(e.teardown) else e.teardown,
      engineId: if (tamper == "id") e.usageId + 1 else e.usageId }

  action completeWith(idx: int, cost: str, units: int, at: int, tamper: str): bool = {
    val t = s.slots[idx]
    val e = settleRow("Complete", t, at, cost, units)
    val lineFits = fits(t.lineUnits, unitsIn(e))
    val retiredFits = fits(s.retiredUnits, t.lineUnits + unitsIn(e))
    val x = if (e.usageId > 0 and not(pairMatches(e, pairedUsage(e, tamper)))) reject(s, "Corrupt")
      else if (not(lineFits)) { ...reject(s, "Usage_Overflow"), status: "Invalid" }
      else if (not(retiredFits)) reject(s, "Retired_Add")
      else {
        val q = closedCost(reserve(s, e), e)
        { ...q, slots: s.slots.replaceAt(idx, free(idx)), done: s.done.union(Set(t.key.item)),
          retiredUnits: s.retiredUnits + t.lineUnits + unitsIn(e),
          activeUnits: s.activeUnits - t.lineUnits,
          overflow: not(fits(s.retiredUnits + t.lineUnits + unitsIn(e), s.activeUnits - t.lineUnits)) }
      }
    val input = { ...blank("Complete", at), slot: idx, key: t.key, value: units, cost: cost,
      route: e.route, session: e.session, teardown: e.teardown, engineId: e.engineId, tamper: tamper }
    val lineAt = s.head.rows.foldl(0, (last, old) =>
      if (old.key.serial == t.key.serial and old.engineId > 0) later(last, old.sample) else last)
    all {
      s.term == "None",
      t.phase == "started",
      countKey(s.head, "Nudge", t.key) == countKey(s.head, "Nudge_Result", t.key),
      if (at < lineAt or at >= runEnd)
        publishStep({ ...reject(s, if (at < lineAt) "Clock" else "Deadline"), status: "Latched" }, input)
      else schedulerStep(x, input)
    }
  }

  action complete(idx: int, cost: str, units: int, at: int): bool =
    completeWith(idx, cost, units, at, "none")

  action openSession(idx: int, at: int): bool = {
    val t = s.slots[idx]
    val e = { ...row("Heartbeat", t.key, at), epoch: t.epoch, engineId: t.engineId + 1,
      route: 1, session: 1 }
    val q = reserve(s, e)
    all {
      s.term == "None", t.phase == "started", t.session == "Absent",
      s.head.rows.foldl(true, (ok, old) => ok and old.sample <= at),
      schedulerStep({ ...q, slots: s.slots.replaceAt(idx,
        { ...t, engineId: e.engineId, session: "Live_Conversational" }) },
        { ...blank("Heartbeat", at), key: t.key, slot: idx, engineId: e.engineId, route: 1, session: 1 })
    }
  }

  action nudge(idx: int, at: int): bool = {
    val t = s.slots[idx]
    val verdict = debit(s.head, s.limit, s.cap, "Nudge", 1)
    val x = if (verdict == "Applied") reserve(s, { ...row("Nudge", t.key, at),
      epoch: t.epoch, engineId: t.engineId + 1, route: 1, session: 1 })
      else stop(s, "Step_Limit", at)
    all {
      s.term == "None", s.head.n == 0, t.phase == "started", t.session == "Live_Conversational",
      schedulerStep({ ...x, reason: verdict, slots: x.slots.replaceAt(idx,
        { ...t, engineId: t.engineId + (if (verdict == "Applied") 1 else 0) }) },
        { ...blank("Tick", at), slot: idx, key: t.key, mode: "Nudge" })
    }
  }

  action receipt(idx: int, at: int): bool = {
    val t = s.slots[idx]
    val e = { ...row("Nudge_Result", t.key, at), epoch: t.epoch, engineId: t.engineId + 1, route: 1, session: 1 }
    val q = reserve(s, e)
    all {
      s.term == "None", s.slots[idx].phase == "started",
      countKey(s.head, "Nudge", t.key) == 1, countKey(s.head, "Nudge_Result", t.key) == 0,
      schedulerStep({ ...q, slots: s.slots.replaceAt(idx, { ...t, engineId: e.engineId }) },
        { ...blank("Nudge_Result", at), slot: idx, key: t.key, mode: "Delivered" })
    }
  }

  action stall(idx: int, mode: str, at: int): bool = {
    val t = s.slots[idx]
    val q = reserve(s, { ...row("Stop_Attempt", t.key, at), epoch: t.epoch, engineId: t.engineId + 1 })
    all {
      s.term == "None", s.slots[idx].phase == "started",
      t.key.attempt == 1,
      (mode == "Rerun" and t.session == "Absent") or
        (mode == "Handover" and t.session == "Live_Conversational" and countKey(s.head, "Nudge_Result", t.key) == 1),
      schedulerStep({ ...q, slots: s.slots.replaceAt(idx, { ...t, phase: mode, engineId: t.engineId + 1 }) },
        { ...blank("Tick", at), slot: idx, key: t.key, mode: mode })
    }
  }

  action replaceCost(idx: int, at: int, cost: str, units: int): bool = {
    val t = s.slots[idx]
    val verdict = debit(s.head, s.limit, s.cap, "Replace_Reserve", 1)
    val e = settleRow(if (verdict == "Applied") "Replace_Reserve" else "Watch_Meta", t, at, cost, units)
    val base = closedCost(reserve(s, e), e)
    val q = { ...base, slots: s.slots.replaceAt(idx, { ...t, engineId: e.usageId }),
      activeUnits: s.activeUnits + unitsIn(e),
      overflow: not(fits(s.retiredUnits, s.activeUnits + unitsIn(e))) }
    val x = if (verdict == "Applied")
      { ...q, slots: s.slots.replaceAt(idx, { ...free(idx), key: workerKey(t.key.item, 2),
        phase: "reserved", engineId: e.usageId, lineUnits: t.lineUnits + unitsIn(e) }) }
      else if (verdict == "Restart_Cap") freeze(q, "Timeout", "Complete", "None", t.key, at)
      else stop(q, "Step_Limit", at)
    all {
      s.term == "None",
      t.phase == "Rerun" or t.phase == "Handover", fits(t.lineUnits, unitsIn(e)),
      pairMatches(e, pairedUsage(e, "none")),
      schedulerStep({ ...x, reason: verdict },
        { ...blank("Stop_Confirmed", at), slot: idx, key: t.key, mode: t.phase, cost: cost, value: units,
          route: e.route, session: e.session, teardown: e.teardown, engineId: e.engineId })
    }
  }

  action replace(idx: int, at: int): bool = replaceCost(idx, at, "absent", 0)

  action join(at: int): bool = {
    val key = joinKey(s)
    val x = if (s.joined or not(allDone(s))) { ...s, status: "Idle", reason: "None" }
      else if (s.mode == "Normal" and schedulerRoom(s) == 0) shortReserve(s, at)
      else if (debit(s.head, s.limit, s.cap, "Reserve", 1) != "Applied")
        stop(s, "Step_Limit", at)
      else {
        val q = reserve(s, reserveRow(key, at))
        { ...q, joined: true, joinActive: key, joinRevision: q.head.rev,
          outputs: range(0, s.size).foldl([], (a, i) => a.append(i)) }
      }
    all {
      s.source == "done", s.term == "None",
      (s.next == s.size or live(s) == s.width),
      schedulerStep(x, { ...blank("Join", at), key: key })
    }
  }

  action cancel(at: int): bool = all {
    s.term == "None", s.source == "done",
    schedulerStep(s, blank("Cancel", at))
  }

  action poll(at: int, lost: bool, cancelled: bool): bool = all {
    s.term == "None", s.source == "done",
    schedulerStep({ ...s, status: "Idle", reason: "None" },
      { ...blank(if (cancelled) "Cancel" else "Poll", at), mode: if (lost) "Clock_Lost" else "none" })
  }

  pure def historySum(h: Head): int = h.rows.foldl(0, (a, e) => a + unitsIn(e))
  pure def totalSettled(h: Head, cost: str): int =
    h.rows.foldl(0, (a, e) => a + (if (e.cost == cost and e.usageId > 0) 1 else 0))
  pure def rowDone(h: Head): Set[int] = h.rows.foldl(Set(), (a, e) =>
    if (e.kind == "Complete" and e.key.item >= 0) a.union(Set(e.key.item)) else a)
  pure def historyLive(h: Head): Set[Key] = h.rows.foldl(Set(), (a, e) =>
    if (e.kind == "Reserve" and e.key.item >= 0) a.union(Set(e.key))
    else if (e.kind == "Complete") a.exclude(Set(e.key))
    else if (e.kind == "Replace_Reserve") a.exclude(Set(e.key)).union(Set(workerKey(e.key.item, 2)))
    else a)
  // Pure joins live in the scheduler's active set outside the worker cursor.
  pure def selectedJoin(h: Head, initial: Key): Key =
    h.rows.foldl(noKey, (k, e) =>
      if ((e.kind == "Reserve" and e.key == initial) or
        (e.kind == "Recover" and e.key.serial == initial.serial)) e.key else k)
  pure def joinReservationRevision(h: Head, key: Key): int =
    range(0, h.rev).foldl(0, (revision, i) => if (h.rows[i].key == key and
      (h.rows[i].kind == "Reserve" or h.rows[i].kind == "Recover")) i + 1 else revision)
  pure def replay(x: State): State =
    { ...x, launched: countKind(x.head, "Start"), done: rowDone(x.head),
      next: x.head.rows.foldl(0, (a, e) => a + (if (e.kind == "Reserve" and e.key.item >= 0) 1 else 0)),
      joined: countKey(x.head, "Reserve", joinKey(x)) == 1,
      joinActive: selectedJoin(x.head, joinKey(x)),
      joinRevision: joinReservationRevision(x.head, selectedJoin(x.head, joinKey(x))),
      outputs: if (countKey(x.head, "Reserve", joinKey(x)) == 1) range(0, x.size) else [],
      pending: countKind(x.head, "Start") - totalSettled(x.head, "reported") - totalSettled(x.head, "absent") - x.suffix.size(),
      reported: totalSettled(x.head, "reported") + x.suffix.size(), unreported: totalSettled(x.head, "absent"),
      zero: x.head.rows.foldl(0, (a, e) => a + (if (e.cost == "reported" and e.units == 0) 1 else 0)),
      activeUnits: x.slots.foldl(0, (a, t) => a + t.lineUnits) + 7 * x.suffix.size(),
      retiredUnits: historySum(x.head) - x.slots.foldl(0, (a, t) => a + t.lineUnits) }

  action reopen(at: int): bool = {
    val q = replay(s)
    val rotate = q.term == "None" and q.joinActive != noKey
    val key = { ...q.joinActive, attempt: q.joinActive.attempt + 1 }
    val x = if (rotate) {
      val reservedState = reserve(q, row("Recover", key, at))
      { ...reservedState, joinActive: key, joinRevision: reservedState.head.rev }
    } else q
    val input = blank("Reopen", at)
    val reopened = { ...x, reopens: s.reopens + 1, status: "Reopened", reason: "None" }
    all {
      s.reopens < 2, live(s) == 0,
      if (rotate) schedulerStep(reopened, input) else publishStep(reopened, input)
    }
  }

  action late(op: str, key: Key, id: int, units: int, at: int): bool = {
    val exact = s.head.rows.foldl(false, (a, e) =>
      a or (e.key == key and e.usageId > 0 and e.units == units and e.cost == "reported"))
    val x = if (op == "Complete") reject(s, "Stale")
      else if (exact) { ...s, status: "Idle", reason: "None" }
      else { ...s, status: "Conflict", reason: "Usage_Conflict" }
    val lastId = s.head.rows.foldl(0, (last, e) =>
      if (e.key == key and e.usageId > last) e.usageId
      else if (e.key == key and e.engineId > last) e.engineId else last)
    all {
      countKey(s.head, "Start", key) == 1, id > lastId,
      publishStep(x, { ...blank(op, at), key: key, engineId: id, value: units, cost: "reported" })
    }
  }

  action idle: bool = publishStep(s, blank("Stutter", 0))

  action frozenScheduler(input: Input): bool = all {
    s.term != "None",
    publishStep({ ...s, status: "Frozen", reason: "None" }, input)
  }

  pure def latestSample(rows: List[Row]): int =
    rows.foldl(0, (a, e) => later(a, e.sample))
  pure def lineRevision(h: Head, serial: int): int =
    h.rows.foldl(1, (rev, e) => if (e.key.serial != serial) rev
      else later(rev, later(e.engineId, e.usageId)))

  // Derive closure in serial order from the selected history, independently
  // of the slot iteration used to freeze. Dispatch alone makes a worker
  // uncertain. The decisive completion closes definitively after metadata.
  pure def closedKey(x: State, k: Key): Closure =
    { key: k, disposition: if (k == x.decisive) "Failure"
      else if (countKey(x.head, "Dispatch", k) == 1) "Uncertain" else "Unlaunched",
      cause: if (k == x.decisive) "Timeout" else "None" }
  pure def historyClosed(x: State): List[Closure] = {
    val active = historyLive(x.head)
    val sourceClosure = if (countKey(x.head, "Reserve", sourceKey) == 1 and
      countKey(x.head, "Complete", sourceKey) == 0) [closedKey(x, sourceKey)] else []
    val workers = range(0, x.next).foldl(sourceClosure, (a, workIndex) =>
      if (active.contains(workerKey(workIndex, 1))) a.append(closedKey(x, workerKey(workIndex, 1)))
      else if (active.contains(workerKey(workIndex, 2))) a.append(closedKey(x, workerKey(workIndex, 2))) else a)
    val joinReservation = selectedJoin(x.head, joinKey(x))
    if (joinReservation != noKey) workers.append(closedKey(x, joinReservation)) else workers
  }
  def terminalSafe =
    if (s.term == "None")
      s.closed == [] and s.uncertain == Set() and s.decisive == noKey and
        s.terminalOp == "None" and s.terminalReason == "None"
    else and {
      s.closed == historyClosed(s),
      s.uncertain == s.closed.foldl(Set(), (a, c) =>
        if (c.disposition == "Uncertain") a.union(Set(c.key)) else a),
      if (s.terminalOp == "Complete" and s.head.rev >= 2) and {
        s.term == "Timeout", s.decisive != noKey,
        s.head.rows[s.head.rev - 2].kind == "Watch_Meta",
        s.head.rows[s.head.rev - 2].key == s.decisive,
        s.head.rows[s.head.rev - 2].usageId > 0,
        s.head.rows[s.head.rev - 2].teardown,
        s.head.rows[s.head.rev - 1] == row("Stop", noKey, s.head.rows[s.head.rev - 2].sample),
        s.closed.foldl(false, (a, c) => a or
          (c.key == s.decisive and c.disposition == "Failure" and c.cause == "Timeout")),
      } else s.terminalOp != "Complete",
      s.terminalOp != "Complete" implies s.decisive == noKey,
    }

  // Compare an arbitration winner with the prefix preceding its selected
  // row. On an unselected request that prefix is still the entire head.
  def prioritySafe = {
    val cancelled = inp.op == "Cancel"
    val lost = inp.mode == "Clock_Lost"
    val won = s.terminalOp == "Poll" or s.terminalReason == "Clock_Lost" or s.terminalReason == "Cancel"
    val checked = Set("Reserve", "Join", "Dispatch", "Start", "Heartbeat", "Tick",
      "Nudge_Result", "Stop_Confirmed", "Poll", "Cancel").contains(inp.op) or
      (inp.op == "Complete" and (inp.slot >= 0 or inp.key == sourceKey)) or
      (inp.op == "Reopen" and won and s.status == "Prepared")
    if (not(checked) or s.status == "Frozen") true
    else {
      val before = if (won) s.head.rows.slice(0, s.head.rev - 1) else s.head.rows
      // For a selected ordinary row including the input sample in the
      // maximum cannot make that input look regressed.
      val high = latestSample(before)
      val lineAt = before.foldl(0, (a, e) =>
        if (e.key.serial == inp.key.serial and e.engineId > 0) later(a, e.sample) else a)
      val engineRefusal = inp.op == "Complete" and inp.slot >= 0 and (inp.at < lineAt or inp.at >= runEnd)
      if (engineRefusal)
        not(won) and s.term == "None" and s.status == "Latched" and
          s.reason == (if (inp.at < lineAt) "Clock" else "Deadline")
      else if (cancelled or lost or inp.at < high or inp.at >= runEnd) and {
        won, s.status == "Prepared", s.lastMs == later(high, if (lost) high else inp.at),
        s.term == (if (cancelled) "Cancelled" else "Timeout"),
        s.terminalOp == (if (cancelled or lost) "Stop" else "Poll"),
        s.terminalReason == (if (cancelled) "Cancel" else if (lost) "Clock_Lost" else "None"),
        if (won and s.head.rev > 0)
          s.head.rows[s.head.rev - 1] == row(s.terminalOp, noKey, if (lost) high else inp.at)
        else false,
        s.head.i == before.foldl(0, (a, e) => a + e.issuedCount),
        s.head.n == before.foldl(0, (a, e) => a + (if (e.kind == "Nudge") 1 else 0)),
        s.head.r == before.foldl(0, (a, e) => a + (if (e.kind == "Replace_Reserve") 1 else 0)),
      } else not(won)
    }
  }

  def safe = and {
    account(s.head, s.limit, s.cap),
    s.next <= s.size, live(s) <= s.width, s.done == rowDone(s.head),
    s.slots.foldl(Set(), (a, t) => if (t.phase == "empty") a else a.union(Set(t.key))) ==
      historyLive(s.head),
    s.next == s.head.rows.foldl(0, (a, e) => a + (if (e.kind == "Reserve" and e.key.item >= 0) 1 else 0)),
    s.joined == (countKey(s.head, "Reserve", joinKey(s)) == 1),
    countKey(s.head, "Reserve", joinKey(s)) <= 1,
    s.joined implies (allDone(s) and s.outputs == range(0, s.size)),
    s.joinActive == selectedJoin(s.head, joinKey(s)),
    s.joined == (s.joinActive != noKey),
    s.joined implies (s.joinActive.serial == joinKey(s).serial and s.joinActive.item == -2 and
      s.joinActive.attempt == 1 + countKind(s.head, "Recover") and
      s.joinRevision == joinReservationRevision(s.head, s.joinActive)),
    s.slots.foldl(true, (ok, t) => ok and
      ((t.session == "Live_Conversational") == (countEpoch(s.head, "Heartbeat", t.key, t.epoch) == 1))),
    s.head.rows.foldl(true, (ok, e) => ok and
      (e.kind != "Heartbeat" or (countEpoch(s.head, "Dispatch", e.key, e.epoch) == 1 and e.route == 1 and e.session == 1)) and
      (e.kind != "Nudge" or priorHeartbeat(s.head, e)) and
      (e.kind != "Recover" or (e.key.item == -2 and e.issuedCount == 0 and e.epoch == 0))),
    s.done.forall(i => i >= 0 and i < s.next),
    s.term == "None" implies s.dropped == Set(),
    s.term != "None" implies s.dropped == historyLive(s.head).fold(Set(), (a, k) =>
      a.union(Set(k.item))),
    not(s.joined) implies s.outputs == [],
    s.mode == "Normal" and s.batch > 0 implies
      s.openingRoom >= s.batch and (s.joined or schedulerRoom(s) == s.openingRoom - (s.next - s.openedAt)),
    s.mode == "Window" and s.source != "empty" implies s.limit >= s.size + 2,
    s.launched == countKind(s.head, "Start"),
    s.launched == s.pending + s.reported + s.unreported, s.zero <= s.reported,
    s.reported == totalSettled(s.head, "reported") + s.suffix.size(), s.unreported == totalSettled(s.head, "absent"),
    s.activeUnits + s.retiredUnits == historySum(s.head) +
      (if (s.suffix.size() == 1) 7 else 0), s.retiredUnits <= maxU64,
    s.suffix.size() <= 1, s.suffix.forall(k => s.dropped.contains(k.item) and
      countKey(s.head, "Start", k) == 1 and
      not(s.head.rows.foldl(false, (a, e) => a or (e.key == k and e.usageId > 0)))),
    (s.activeUnits + s.retiredUnits > maxU64 implies s.overflow),
    s.head.rows.foldl(true, (ok, e) => ok and
      (e.kind != "Reserve" or countKey(s.head, "Reserve", e.key) == 1) and
      (e.kind != "Start" or countKey(s.head, "Start", e.key) == 1) and
      (e.usageId == 0 or (e.engineId + 1 == e.usageId and e.route == 1 and e.session == 0)) and
      (e.kind != "Replace_Reserve" or (e.usageId > 0 and e.teardown)) and
      (e.usageId == 0 or countKey(s.head, "Start", e.key) == 1)),
    s.lastMs == latestSample(s.head.rows), prioritySafe, terminalSafe,
    s.slots.foldl(true, (ok, t) => ok and
      (t.phase == "empty" or t.engineId == lineRevision(s.head, t.key.serial))),
    if (s.joined and s.joinRevision > 0)
      countKey(s.head, "Dispatch", s.joinActive) == 0 and s.head.rows[s.joinRevision - 1].epoch == 0
    else not(s.joined),
    s.suffix.forall(k => s.uncertain.contains(k) and
      countKey(s.head, "Nudge", k) == countKey(s.head, "Nudge_Result", k)),
  }

  def partial = s.head.i == 4 and s.limit == 4 and s.next == 3 and
    s.slots[0].key == workerKey(0, 1) and s.slots[0].phase == "started" and
    s.slots[1].key == workerKey(2, 1) and live(s) == 2 and s.done == Set(1)
  def last = s.head.i == 3 and s.head.n == 1 and s.term == "Step_Limit" and
    s.next == 2 and countKey(s.head, "Reserve", workerKey(2, 1)) == 0
  def joinBlocked = s.term == "Step_Limit" and s.done == Set(0, 1) and
    s.head.i == 3 and s.head.n == 1 and not(s.joined) and schedulerRoom(s) == 1
  def pair = s.reopens == 2 and s.reported == 2 and s.zero == 1 and
    s.retiredUnits == 7 and s.pending == 0 and s.outputs == [0, 1] and
    s.head.rev == 14 and s.joinRevision == 14 and s.joinActive.attempt == 3 and
    s.head.rows.foldl([], (a, e) => if (e.cost == "reported") a.append(e.key.item) else a) == [1, 0]
  def neverPartial = not(partial)
  def neverLast = not(last)
  def neverJoin = not(joinBlocked)
  def neverPair = not(pair)

  action configureCase = any {
    configure("Partial", "Normal", 3, 2, 3), configure("Partial", "Normal", 3, 2, 4),
    configure("Partial", "Normal", 3, 2, 5), configure("Partial", "Normal", 3, 1, 5),
    configure("Partial", "Normal", 4, 2, 4), configure("Partial", "Normal", 4, 2, 5),
    configure("Partial", "Normal", 4, 2, 6),
    configure("Last", "Normal", 3, 2, 4), configure("Cap", "Normal", 2, 2, 6),
    configure("Inside", "Normal", 2, 2, 3), configure("Inside", "Normal", 2, 2, 4),
    configure("Join", "Window", 2, 2, 3), configure("Join", "Window", 2, 2, 4),
    configure("Join", "Window", 2, 2, 5), configure("Join", "Window", 2, 1, 4),
    configure("Join", "Window", 0, 1, 2), configure("Join", "Window", 3, 2, 5),
    configure("Pair", "Window", 2, 2, 4), configure("Old", "Normal", 2, 2, 6),
    configure("Overflow", "Normal", 2, 2, 4), configure("Line", "Normal", 2, 2, 6),
    configure("Suffix", "Window", 2, 2, 4),
  }

  def initialWorkers = low(s.width, s.size)
  def initialReady = countKind(s.head, "Start") >= initialWorkers
  def latest = s.lastMs
  action sourceStep = any {
    source("Reserve", 1), source("Dispatch", 2), source("Complete", 3),
  }
  action setupWorkers = {
    val at = 4 + 3 * s.next
    any {
      all { s.next < initialWorkers, s.lane != "Inside" or s.next == 0, s.slots.foldl(true, (a, t) =>
        a and (t.phase == "started" or t.phase == "empty")), issue(at) },
      all { not(initialReady), worker("Dispatch", 0, 5) },
      all { not(initialReady), worker("Start", 0, 6) },
      all { not(initialReady), worker("Dispatch", 1, 8) },
      all { not(initialReady), worker("Start", 1, 9) },
    }
  }

  action partialStep = all {
    s.lane == "Partial", initialReady,
    any {
      all { s.next >= initialWorkers, issue(later(latest, 11 + s.next)) },
      all { s.next > initialWorkers, worker("Dispatch", 0, later(latest, 15)) },
      all { s.next > initialWorkers, worker("Dispatch", 1, later(latest, 15)) },
      all { s.next > initialWorkers, worker("Start", 0, later(latest, 16)) },
      all { s.next > initialWorkers, worker("Start", 1, later(latest, 16)) },
      all { s.next >= initialWorkers, complete(1, "reported", 0, later(latest, 10)) },
      all { s.next >= initialWorkers, complete(0, "reported", 7, later(latest, 17)) },
      join(later(latest, 20)),
    },
  }
  action lastStep = all {
    s.lane == "Last", initialReady, s.next >= 2,
    any {
      complete(1, "reported", 0, 10), openSession(0, 10),
      all { s.done == Set(1), issue(2006) },
      all { s.done == Set(1), nudge(0, 2006) },
    },
  }
  action insideStep = all {
    s.lane == "Inside", s.next == 1,
    any {
      openSession(0, 10), nudge(0, 2006), all { s.head.n == 1, issue(2007) },
    },
  }
  action capStep = all {
    s.lane == "Cap", initialReady, s.next == 2,
    any {
      openSession(1, 10), stall(0, "Rerun", 2006), nudge(1, 2009), receipt(1, 2010),
      all { countKind(s.head, "Nudge_Result") == 1, stall(1, "Handover", 4010) },
      all { s.slots[0].phase != "started", s.slots[1].phase != "started", replace(0, 4011) },
      all { s.slots[0].phase != "started", s.slots[1].phase != "started", replace(1, 4011) },
    },
  }
  action joinStep = all {
    s.lane == "Join", initialReady, s.source == "done",
    any {
      all { s.next >= initialWorkers, issue(11) },
      all { s.width == 1 and s.next == 2, worker("Dispatch", 0, 12) },
      all { s.width == 1 and s.next == 2, worker("Start", 0, 13) },
      all { s.width == 2 and s.done.size() == 0, openSession(0, 10) },
      all { s.width == 2 and initialReady and s.done.size() == 0, nudge(0, 2006) },
      receipt(0, 2007),
      all { s.next >= initialWorkers, complete(0, "reported", 7, 2010) },
      all { s.next >= initialWorkers, complete(1, "reported", 0, 2010) },
      join(2011), all { not(allDone(s)), s.done.size() > 0, cancel(2011) },
    },
  }
  pure val pairTampering = Set("key", "route", "sample", "session", "teardown", "id")
  action pairStep = all {
    s.lane == "Pair", initialReady, s.next == 2,
    any {
      complete(0, "reported", 7, 10), complete(1, "reported", 0, 10),
      { nondet tamper = pairTampering.oneOf() completeWith(0, "reported", 7, 10, tamper) },
      all { allDone(s), join(11) },
      all { s.joined, reopen(12) },
      all { s.reopens == 2, late("Usage", workerKey(0, 1), 6, 7, 13) },
      all { s.reopens == 2, late("Usage", workerKey(0, 1), 6, 8, 13) },
    },
  }
  action oldStep = all {
    s.lane == "Old", initialReady, s.next == 2,
    any {
      stall(0, "Rerun", 2006), replace(0, 2007),
      all { s.head.r == 1, worker("Dispatch", 0, 2008) },
      all { s.head.r == 1, worker("Start", 0, 2009) },
      all { s.slots[0].key == workerKey(0, 2) and s.slots[0].phase == "started", late("Complete", workerKey(0, 1), 9, 0, 2010) },
    },
  }
  action overflowStep = all {
    s.lane == "Overflow", initialReady, s.next == 2,
    any {
      complete(1, "reported", maxU64, 10),
      all { s.done == Set(1), complete(0, "reported", 1, 11) },
      complete(0, "unknown", 0, 11),
    },
  }
  action frozenUsage(idx: int, at: int): bool = {
    val t = s.slots[idx]
    val x = if (s.suffix.contains(t.key)) reject(s, "Corrupt")
      else { ...s, suffix: s.suffix.union(Set(t.key)), activeUnits: s.activeUnits + 7,
        pending: s.pending - 1, reported: s.reported + 1, status: "Accounted", reason: "None" }
    all {
      s.term == "Cancelled", t.phase == "started", s.dropped.contains(t.key.item),
      s.suffix.size() == 0 or s.suffix.contains(t.key),
      publishStep(x, { ...blank("Frozen_Usage", at), key: t.key, slot: idx, engineId: t.engineId + 1,
        route: 1, teardown: true, cost: "reported", value: 7 })
    }
  }
  action suffixStep = all {
    s.lane == "Suffix", initialReady,
    any { cancel(10), frozenUsage(0, 11), all { s.suffix.size() == 1, reopen(12) } },
  }
  action lineStep = all {
    s.lane == "Line", initialReady, s.next == 2,
    any {
      stall(0, "Rerun", 2006), replaceCost(0, 2007, "reported", maxU64),
      all { s.head.r == 1, worker("Dispatch", 0, 2008) },
      all { s.head.r == 1, worker("Start", 0, 2009) },
      all { s.head.r == 1, complete(1, "reported", 1, 2010) },
      all { s.slots[0].key.attempt == 2, complete(0, "reported", 1, 2011) },
    },
  }
  action step = any {
    configureCase, sourceStep, all { s.source == "done", setupWorkers },
    partialStep, lastStep, insideStep, capStep, joinStep, pairStep, oldStep, overflowStep, suffixStep, lineStep,
    all { s.lane != "none", idle },
  }

  action begin(lane: str, mode: str, rowCount: int, width: int, limit: int): bool =
    init.expect(safe).then(configure(lane, mode, rowCount, width, limit).expect(safe))
  action seed = source("Reserve", 1).expect(safe).then(source("Dispatch", 2).expect(safe))
    .then(source("Complete", 3).expect(safe))
  action first = issue(4).expect(safe).then(worker("Dispatch", 0, 5).expect(safe))
    .then(worker("Start", 0, 6).expect(safe))
  action second = issue(7).expect(safe).then(worker("Dispatch", 1, 8).expect(safe))
    .then(worker("Start", 1, 9).expect(safe))
  action both = seed.then(first).then(second)
  action aDone = complete(0, "reported", 7, 2010).expect(safe)
  action bDone = complete(1, "reported", 0, 10).expect(safe)
  action third = issue(13).expect(safe).then(worker("Dispatch", 1, later(latest, 15)).expect(safe))
    .then(worker("Start", 1, later(latest, 16)).expect(safe))
  action thirdDone = complete(1, "reported", 0, 18).expect(safe)

  run Partial_run = begin("Partial", "Normal", 3, 2, 4).then(both).then(bDone)
    .then(issue(13)).expect(safe and partial)
    .then(worker("Dispatch", 1, later(latest, 15)).expect(safe))
    .then(worker("Start", 1, later(latest, 16)).expect(safe)).then(thirdDone).then(aDone)
    .then(join(2011)).expect(safe and s.term == "Step_Limit")

  run Partial_join_once_run = begin("Partial", "Normal", 3, 2, 5).then(both).then(bDone)
    .then(third).then(thirdDone).then(aDone).then(join(2011)).expect(safe and s.joined)
    .then(join(2011)).expect(safe and s.status == "Idle" and s.reason == "None" and
      s.head.i == 5 and s.head.rev == 16 and s.joinRevision == 16 and s.joinActive == joinKey(s))

  run Partial_short_run = begin("Partial", "Normal", 3, 2, 3).then(both).then(bDone)
    .then(issue(13)).expect(safe and s.status == "Idle" and s.next == 2)
    .then(aDone).then(issue(2011)).expect(safe and s.term == "Step_Limit" and s.head.i == 3)

  run Partial_width_one_run = begin("Partial", "Normal", 3, 1, 5).then(seed).then(first)
    .then(issue(7)).expect(safe and s.status == "Idle" and s.next == 1)
    .then(complete(0, "reported", 7, 10).expect(safe)).then(issue(11))
    .expect(safe and s.next == 2 and s.batch == 1 and s.slots[0].key == workerKey(1, 1))

  run Partial_full_group_short_run = begin("Partial", "Normal", 4, 2, 4).then(both).then(bDone)
    .then(issue(13)).expect(safe and s.status == "Idle")
    .then(aDone).then(issue(2011)).expect(safe and s.term == "Step_Limit" and s.head.i == 3)

  run Partial_full_group_exact_run = begin("Partial", "Normal", 4, 2, 5).then(both).then(bDone)
    .then(third).then(issue(17)).expect(safe and s.status == "Idle" and s.next == 3)
    .then(thirdDone).then(issue(19)).expect(safe and s.head.i == 5 and s.next == 4 and s.openingRoom == 2)

  run Partial_full_group_surplus_run = begin("Partial", "Normal", 4, 2, 6).then(both).then(bDone)
    .then(third).then(thirdDone).then(issue(19))
    .expect(safe and s.head.i == 5 and s.next == 4 and s.openingRoom == 3)

  run Last_run = begin("Last", "Normal", 3, 2, 4).then(both).then(bDone)
    .then(openSession(0, 10).expect(safe)).then(nudge(0, 2006)).expect(safe and s.head.n == 1)
    .then(issue(2006)).expect(safe and last)

  run Last_issue_first_run = begin("Last", "Normal", 3, 2, 4).then(both).then(bDone)
    .then(openSession(0, 10).expect(safe)).then(issue(2006)).expect(safe and s.head.i == 4)
    .then(nudge(0, 2006)).expect(safe and s.reason == "Root_Limit" and s.term == "Step_Limit" and s.head.n == 0)

  action inside(limit: int): bool = begin("Inside", "Normal", 2, 2, limit).then(seed).then(first)
    .then(openSession(0, 10).expect(safe)).then(nudge(0, 2006).expect(safe and s.head.n == 1 and s.batch == 2 and s.openedAt == 0))
  run Last_inside_group_run = inside(4).then(issue(2007))
    .expect(safe and s.next == 2 and s.head.i == 3 and s.openingRoom == 3 and s.openedAt == 0)
  run Last_inside_group_spent_run = inside(3).then(issue(2007))
    .expect(safe and s.next == 1 and s.head.i == 2 and schedulerRoom(s) == 1 and
      s.reason == "Root_Limit" and s.term == "Step_Limit")

  action capRace = begin("Cap", "Normal", 2, 2, 6).then(both)
    .then(openSession(1, 10).expect(safe)).then(stall(0, "Rerun", 2006).expect(safe))
    .then(nudge(1, 2009).expect(safe)).then(receipt(1, 2010).expect(safe))
    .then(stall(1, "Handover", 4010).expect(safe))
  run Last_rerun_first_run = capRace.then(replace(0, 4011)).expect(safe and s.head.r == 1)
    .then(replace(1, 4011)).expect(safe and s.reason == "Restart_Cap" and s.term == "Timeout" and s.head.r == 1)
  run Last_handover_first_run = capRace.then(replace(1, 4011)).expect(safe and s.head.r == 1)
    .then(replace(0, 4011)).expect(safe and s.reason == "Restart_Cap" and s.term == "Timeout" and s.head.r == 1)

  run Join_run = begin("Join", "Window", 2, 2, 4).then(both)
    .then(openSession(0, 10).expect(safe)).then(nudge(0, 2006).expect(safe)).then(receipt(0, 2007).expect(safe))
    .then(complete(1, "reported", 0, 2009).expect(safe)).then(aDone)
    .then(join(2011)).expect(safe and joinBlocked)

  run Join_source_short_run = begin("Join", "Window", 2, 2, 3)
    .then(source("Reserve", 1)).expect(safe and s.source == "empty" and s.term == "Step_Limit" and s.head.i == 0)
  run Join_exact_run = begin("Join", "Window", 2, 2, 4).then(both).then(bDone).then(aDone)
    .then(join(2011)).expect(safe and s.joined and s.head.i == 4)
  run Join_surplus_run = begin("Join", "Window", 2, 2, 5).then(both)
    .then(openSession(0, 10).expect(safe)).then(nudge(0, 2006).expect(safe)).then(receipt(0, 2007).expect(safe))
    .then(complete(1, "reported", 0, 2009).expect(safe)).then(aDone)
    .then(join(2011)).expect(safe and s.joined and used(s.head) == 5)
  run Join_empty_run = begin("Join", "Window", 0, 1, 2).then(seed)
    .then(join(11)).expect(safe and s.joined and s.outputs == [] and s.head.i == 2)
  run Join_width_one_run = begin("Join", "Window", 2, 1, 4).then(seed).then(first)
    .then(complete(0, "reported", 7, 10).expect(safe)).then(issue(11).expect(safe))
    .then(worker("Dispatch", 0, 12).expect(safe)).then(worker("Start", 0, 13).expect(safe))
    .then(complete(0, "reported", 0, 2010).expect(safe)).then(join(2011))
    .expect(safe and s.joined and s.outputs == [0, 1])
  run Join_cancel_refill_run = begin("Join", "Window", 2, 1, 4).then(seed).then(first)
    .then(complete(0, "reported", 7, 10).expect(safe)).then(cancel(2011))
    .expect(safe and s.term == "Cancelled" and s.next == 1 and not(s.joined))

  run Join_cancel_held_sibling_run = begin("Join", "Window", 3, 2, 5).then(both).then(bDone)
    .then(cancel(2011)).expect(safe and s.term == "Cancelled" and s.next == 2 and s.dropped == Set(0))

  action pairStart = begin("Pair", "Window", 2, 2, 4).then(both)
  action twice = reopen(12).expect(safe and s.reopens == 1).then(reopen(12).expect(safe and s.reopens == 2))
  run Pair_run = pairStart.then(bDone).then(complete(0, "reported", 7, 10).expect(safe))
    .then(join(11).expect(safe)).then(twice).expect(safe and pair)
  run Pair_reserved_join_recovery_run = pairStart.then(bDone).then(complete(0, "reported", 7, 10).expect(safe))
    .then(join(11)).expect(safe and s.head.rev == 12 and s.joinActive == joinKey(s))
    .then(reopen(12)).expect(safe and s.head.rev == 13 and s.joinRevision == 13 and
      s.joinActive == { ...joinKey(s), attempt: 2 } and s.head.i == 4 and used(s.head) == 4 and live(s) == 0)
    .then(join(12)).expect(safe and s.status == "Idle" and s.head.rev == 13 and s.joinActive.attempt == 2)
    .then(reopen(12)).expect(safe and pair and used(s.head) == 4)
  run Pair_reverse_run = pairStart.then(complete(0, "reported", 7, 10).expect(safe)).then(bDone)
    .then(join(11).expect(safe)).then(twice)
    .expect(safe and s.reported == 2 and s.zero == 1 and s.retiredUnits == 7 and s.pending == 0 and s.outputs == [0, 1])
  run Pair_usage_duplicates_run = pairStart.then(bDone).then(complete(0, "reported", 7, 10).expect(safe))
    .then(join(11).expect(safe)).then(twice)
    .then(late("Usage", workerKey(0, 1), 6, 7, 13)).expect(safe and s.status == "Idle")
    .then(late("Usage", workerKey(0, 1), 6, 8, 13)).expect(safe and s.status == "Conflict" and s.reason == "Usage_Conflict")
  action refusedPair(tamper: str): bool = completeWith(0, "reported", 7, 10, tamper)
    .expect(safe and s.reason == "Corrupt" and s.pending == 2 and s.head.rev == 9)
  run Pair_mismatched_delta_run = pairStart
    .then(refusedPair("key")).then(refusedPair("route")).then(refusedPair("sample"))
    .then(refusedPair("session")).then(refusedPair("teardown")).then(refusedPair("id"))
    .then(complete(0, "reported", 7, 10)).expect(safe and s.reported == 1 and s.pending == 1)
  run Pair_old_key_run = begin("Old", "Normal", 2, 2, 6).then(both)
    .then(stall(0, "Rerun", 2006).expect(safe)).then(replace(0, 2007).expect(safe))
    .then(worker("Dispatch", 0, 2008).expect(safe)).then(worker("Start", 0, 2009).expect(safe))
    .then(late("Complete", workerKey(0, 1), 9, 0, 2010))
    .expect(safe and s.reason == "Stale" and s.unreported == 1 and s.pending == 2 and s.slots[0].key.attempt == 2)
  run Pair_retired_overflow_run = begin("Overflow", "Normal", 2, 2, 4).then(both)
    .then(complete(1, "reported", maxU64, 10).expect(safe and s.retiredUnits == maxU64))
    .then(complete(0, "reported", 1, 11))
    .expect(safe and s.status == "Refused" and s.reason == "Retired_Add" and not(s.overflow) and
      s.pending == 1 and s.reported == 1 and s.retiredUnits == maxU64 and s.head.rev == 10)
  run Pair_unknown_pending_run = begin("Overflow", "Normal", 2, 2, 4).then(both)
    .then(complete(0, "unknown", 0, 11)).expect(safe and s.pending == 2 and s.reported == 0)

  run Pair_duplicate_suffix_run = begin("Suffix", "Window", 2, 2, 4).then(both)
    .then(cancel(10).expect(safe)).then(frozenUsage(0, 11))
    .expect(safe and s.status == "Accounted" and s.pending == 1 and s.activeUnits == 7 and s.retiredUnits == 0)
    .then(frozenUsage(0, 11)).expect(safe and s.reason == "Corrupt").then(twice)
    .expect(safe and s.term == "Cancelled" and s.suffix.size() == 1 and s.head.rev == 10 and
      s.activeUnits == 7 and s.retiredUnits == 0 and s.pending == 1 and s.reported == 1)

  action line = begin("Line", "Normal", 2, 2, 6).then(both)
    .then(stall(0, "Rerun", 2006).expect(safe)).then(replaceCost(0, 2007, "reported", maxU64))
    .expect(safe and s.activeUnits == maxU64 and not(s.overflow))
    .then(worker("Dispatch", 0, 2008).expect(safe)).then(worker("Start", 0, 2009).expect(safe))
  run Pair_engine_overflow_run = line.then(complete(0, "reported", 1, 2011))
    .expect(safe and s.status == "Invalid" and s.reason == "Usage_Overflow" and s.activeUnits == maxU64)
  run Pair_aggregate_overflow_run = line.then(complete(1, "reported", 1, 2010))
    .expect(safe and s.overflow and s.activeUnits == maxU64 and s.retiredUnits == 1)

  // Source-derived priority probes. Keep the original fixed samples above
  // and give each competing decision a separate monotone prefix.
  def clockPoll(raw: int, high: int): bool =
    safe and s.term == "Timeout" and s.terminalOp == "Poll" and
      inp.at == raw and s.lastMs == high and s.head.rows[s.head.rev - 1] == row("Poll", noKey, raw)
  action fullNudge = begin("Join", "Window", 3, 2, 5).then(both)
    .then(openSession(0, 10).expect(safe)).then(nudge(0, 2006).expect(safe))
  action fullRegression = fullNudge.then(issue(11))
    .expect(clockPoll(11, 2006) and s.head.rev == 12 and s.head.i == 3 and
      s.head.n == 1 and s.head.r == 0 and s.next == 2 and
      s.uncertain == Set(workerKey(0, 1), workerKey(1, 1)) and s.dropped == Set(0, 1))
  run Refill_full_regression_run = fullRegression
  run Refill_full_monotone_run = fullNudge.then(issue(2006))
    .expect(safe and s.status == "Idle" and s.head.rev == 11 and s.next == 2 and s.term == "None")
  run Refill_full_frozen_tail_run = fullRegression
    .then(frozenScheduler({ ...blank("Nudge_Result", 2007), slot: 0, key: workerKey(0, 1), mode: "Delivered" }))
    .expect(safe and s.status == "Frozen" and s.head.rev == 12 and s.slots[0].engineId == 5)
    .then(frozenScheduler({ ...blank("Complete", 2010), slot: 1, key: workerKey(1, 1),
      route: 1, engineId: 4, cost: "reported" }))
    .expect(safe and s.status == "Frozen" and s.head.rev == 12 and s.done == Set() and s.pending == 2)
    .then(frozenScheduler({ ...blank("Reserve", 11), slot: 1, key: workerKey(2, 1) }))
    .expect(safe and s.status == "Frozen" and s.head.rev == 12 and s.lastMs == 2006 and
      not(s.joined) and s.uncertain == Set(workerKey(0, 1), workerKey(1, 1)))

  action afterSibling = fullNudge.then(complete(1, "reported", 0, 2010).expect(safe))
  run Refill_room_regression_run = afterSibling.then(issue(11))
    .expect(clockPoll(11, 2010) and s.next == 2 and s.head.i == 3 and s.head.n == 1 and
      s.done == Set(1) and s.uncertain == Set(workerKey(0, 1)))
  run Refill_room_monotone_run = afterSibling.then(issue(2010))
    .expect(safe and s.next == 3 and s.head.i == 4 and s.head.n == 1 and
      s.slots[1].key == workerKey(2, 1) and s.slots[1].epoch == 0)

  action widthOneAfterCompletion = begin("Join", "Window", 2, 1, 4).then(seed).then(first).then(aDone)
  run Refill_width_one_regression_run = widthOneAfterCompletion.then(issue(11))
    .expect(clockPoll(11, 2010) and s.next == 1 and s.head.i == 2 and s.closed == [])
  run Refill_width_one_monotone_run = widthOneAfterCompletion.then(issue(2010))
    .expect(safe and s.next == 2 and s.head.i == 3 and s.slots[0].key == workerKey(1, 1))

  run Refill_receipt_regression_run = afterSibling.then(receipt(0, 2007))
    .expect(clockPoll(2007, 2010) and s.slots[0].engineId == 5 and s.head.n == 1 and
      countKind(s.head, "Nudge_Result") == 0 and s.uncertain == Set(workerKey(0, 1)))
  run Refill_receipt_monotone_run = afterSibling.then(receipt(0, 2010))
    .expect(safe and s.slots[0].engineId == 6 and s.head.n == 1 and countKind(s.head, "Nudge_Result") == 1)

  action capAfterNudge = begin("Cap", "Normal", 2, 2, 6).then(both)
    .then(openSession(1, 10).expect(safe)).then(nudge(1, 2009).expect(safe))
  run Refill_stall_regression_run = capAfterNudge.then(stall(0, "Rerun", 2006))
    .expect(clockPoll(2006, 2009) and s.slots[0].phase == "started" and
      s.slots[0].engineId == 3 and s.head.r == 0 and s.uncertain.size() == 2)
  run Refill_stall_monotone_run = capAfterNudge.then(stall(0, "Rerun", 2009))
    .expect(safe and s.slots[0].phase == "Rerun" and s.slots[0].engineId == 4 and s.head.r == 0)
    .then(receipt(1, 2010).expect(safe)).then(stall(1, "Handover", 4010).expect(safe))
    .then(replace(0, 4011)).expect(safe and s.head.r == 1)
    .then(replace(1, 4011)).expect(safe and s.reason == "Restart_Cap" and s.term == "Timeout")

  action overflowAfterUnknown = begin("Overflow", "Normal", 2, 2, 4).then(both)
    .then(complete(0, "unknown", 0, 11)).expect(safe and s.pending == 2 and s.done == Set(0))
  run Refill_overflow_regression_run = overflowAfterUnknown.then(complete(1, "reported", maxU64, 10))
    .expect(clockPoll(10, 11) and s.pending == 2 and s.reported == 0 and s.retiredUnits == 0 and
      s.uncertain == Set(workerKey(1, 1)))
  run Refill_overflow_monotone_run = overflowAfterUnknown.then(complete(1, "reported", maxU64, 11))
    .expect(safe and s.retiredUnits == maxU64 and s.pending == 1 and s.reported == 1 and not(s.overflow))

  action lineAfterSibling = begin("Line", "Normal", 2, 2, 6).then(both)
    .then(stall(0, "Rerun", 2006).expect(safe)).then(replaceCost(0, 2007, "reported", maxU64).expect(safe))
    .then(complete(1, "reported", 1, 2010).expect(safe))
  // Preserve the combined overflow input as a differential obligation.
  // The native fold must retire the Unlaunched lineage and its checked
  // addition can refuse the proposed Poll. The zero-cost companion
  // reaches the same scheduler decision without that retirement conflict.
  run Refill_redispatch_regression_run = lineAfterSibling.then(worker("Dispatch", 0, 2008))
    .expect(clockPoll(2008, 2010) and s.slots[0].engineId == 6 and s.slots[0].epoch == 0 and
      s.head.r == 1 and s.overflow and s.activeUnits == maxU64 and s.retiredUnits == 1 and s.uncertain == Set() and
      s.closed == [{ key: workerKey(0, 2), disposition: "Unlaunched", cause: "None" }])
  run Refill_redispatch_without_overflow_run = begin("Line", "Normal", 2, 2, 6).then(both)
    .then(stall(0, "Rerun", 2006).expect(safe)).then(replace(0, 2007).expect(safe))
    .then(complete(1, "reported", 1, 2010).expect(safe)).then(worker("Dispatch", 0, 2008))
    .expect(clockPoll(2008, 2010) and s.slots[0].engineId == 6 and s.slots[0].epoch == 0 and
      s.head.r == 1 and not(s.overflow) and s.activeUnits == 0 and s.retiredUnits == 1 and
      s.uncertain == Set() and s.closed == [{ key: workerKey(0, 2), disposition: "Unlaunched", cause: "None" }])
  run Refill_redispatch_monotone_run = lineAfterSibling.then(worker("Dispatch", 0, 2010))
    .expect(safe and s.slots[0].phase == "dispatched" and s.slots[0].engineId == 7 and
      s.slots[0].epoch == s.head.rev and s.head.r == 1 and s.launched == 2)
    .then(worker("Start", 0, 2011)).expect(safe and s.slots[0].engineId == 8 and s.launched == 3)
    .then(complete(0, "reported", 1, 2011))
    .expect(safe and s.status == "Invalid" and s.reason == "Usage_Overflow" and s.overflow)

  run Refill_cancel_clock_loss_run = fullNudge.then(poll(11, true, true))
    .expect(safe and s.term == "Cancelled" and s.terminalOp == "Stop" and s.terminalReason == "Cancel" and
      inp.at == 11 and s.lastMs == 2006 and s.head.rows[11] == row("Stop", noKey, 2006))
  run Refill_clock_loss_run = fullNudge.then(poll(11, true, false))
    .expect(safe and s.term == "Timeout" and s.terminalOp == "Stop" and s.terminalReason == "Clock_Lost" and
      inp.at == 11 and s.lastMs == 2006 and s.head.rows[11] == row("Stop", noKey, 2006))
  run Refill_root_equality_run = fullNudge.then(issue(runEnd - 1))
    .expect(safe and s.status == "Idle" and s.lastMs == 2006)
    .then(issue(runEnd)).expect(clockPoll(runEnd, runEnd) and s.next == 2 and s.head.i == 3 and s.uncertain.size() == 2)
  run Refill_engine_clock_refusal_run = fullNudge.then(receipt(0, 2007).expect(safe))
    .then(complete(0, "reported", 7, 2006))
    .expect(safe and s.status == "Latched" and s.reason == "Clock" and s.term == "None" and
      s.lastMs == 2007 and s.head.rev == 12 and s.pending == 2 and s.slots[0].engineId == 6)

  action capExhausted = begin("Cap", "Normal", 2, 2, 5).then(both)
    .then(openSession(1, 10).expect(safe)).then(stall(0, "Rerun", 2006).expect(safe))
    .then(nudge(1, 2009).expect(safe)).then(receipt(1, 2010).expect(safe))
    .then(stall(1, "Handover", 4010).expect(safe))
  def capClosure(winner: int, loser: int): bool = {
    val unlaunched = { key: workerKey(winner, 2), disposition: "Unlaunched", cause: "None" }
    val failed = { key: workerKey(loser, 1), disposition: "Failure", cause: "Timeout" }
    safe and room(s.head, s.limit) == 0 and s.reason == "Restart_Cap" and
      s.terminalOp == "Complete" and s.decisive == failed.key and s.head.rev == 17 and
      s.head.rows[15].key == failed.key and s.head.rows[15].cost == "absent" and
      s.head.rows[15].engineId == (if (loser == 0) 5 else 8) and
      s.closed == (if (winner == 0) [unlaunched, failed] else [failed, unlaunched]) and
      s.uncertain == Set() and s.pending == 0 and s.unreported == 2 and s.head.r == 1
  }
  run Refill_cap_rerun_closure_run = capExhausted.then(replace(0, 4011))
    .expect(safe and room(s.head, s.limit) == 0 and s.term == "None" and s.slots[0].epoch == 0)
    .then(replace(1, 4011)).expect(capClosure(0, 1))
  run Refill_cap_handover_closure_run = capExhausted.then(replace(1, 4011))
    .expect(safe and room(s.head, s.limit) == 0 and s.term == "None" and s.slots[1].epoch == 0)
    .then(replace(0, 4011)).expect(capClosure(1, 0))

  run Refill_single_window_join_run = begin("Join", "Window", 1, 1, 3).then(seed).then(first).then(aDone)
    .then(join(2011)).expect(safe and s.joined and s.head.i == 3 and s.outputs == [0])
    .then(join(2011)).expect(safe and s.status == "Idle" and s.joinRevision == s.head.rev)

  // Directed only. Retain the small exhaustive graph and leave physical
  // dispatch, sink bytes, cache validation and invalid helper inputs to
  // the native maximum-drain controls.
  action drainSibling = issue(latest + 1).then(worker("Dispatch", 1, latest + 1))
    .then(worker("Start", 1, latest + 1))
    .then(complete(1, "reported", s.slots[1].key.item, latest + 1))
    .expect(safe and s.slots[0].key == workerKey(0, 1) and s.slots[0].phase == "started" and s.pending == 1)
  action maximumDrain(mode: str, drainCount: int): bool = {
    val siblings = drainCount - 1
    begin("Drain", mode, drainCount, 2, drainCount + 2).then(seed).then(first)
      .then(siblings.reps(_ => drainSibling))
      .then(complete(0, "reported", 0, latest + 1)).expect(safe and allDone(s))
      .then(join(latest + 1)).expect(safe and s.joinActive == joinKey(s) and s.head.i == drainCount + 2)
      .then(reopen(latest + 1)).expect(safe and s.joinActive.attempt == 2 and s.joinRevision == s.head.rev)
      .then(reopen(latest + 1)).expect(safe and s.joinActive.attempt == 3 and s.joinRevision == s.head.rev and
        s.joinActive.serial == drainCount + 2 and s.head.i == drainCount + 2 and s.head.n == 0 and s.head.r == 0 and
        s.launched == drainCount and s.reported == drainCount and s.zero == 1 and s.pending == 0 and s.unreported == 0 and
        s.outputs == range(0, drainCount) and s.uncertain == Set())
  }
  run Refill_static_maximum_drain_run = maximumDrain("Normal", 8)
    .expect(safe and s.retiredUnits == 28)
  run Refill_window_maximum_drain_run = maximumDrain("Window", 254)
    .expect(safe and s.retiredUnits == 32131)
}
