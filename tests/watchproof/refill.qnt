module refill {
  import prefix.* from "./prefix"

  type Slot = { index: int, key: Key, epoch: int, phase: str, engineId: int, lineUnits: int, session: str }
  type Input = { op: str, slot: int, key: Key, at: int, value: int, mode: str,
    cost: str, route: int, session: int, teardown: bool, engineId: int,
    lane: str, size: int, width: int, limit: int, tamper: str }
  type State = {
    lane: str, mode: str, size: int, width: int, limit: int, cap: int,
    source: str, next: int, done: Set[int], dropped: Set[int], slots: List[Slot],
    joined: bool, joinActive: Key, joinRevision: int, outputs: List[int], openedAt: int, openingRoom: int, batch: int,
    head: Head, status: str, reason: str, term: str, reopens: int,
    launched: int, pending: int, reported: int, unreported: int, zero: int,
    activeUnits: int, retiredUnits: int, overflow: bool, suffix: Set[Key]
  }
  var s: State
  var inp: Input

  pure val maxU64 = 18446744073709551615
  pure def low(a: int, b: int): int = if (a < b) a else b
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
      launched: 0, pending: 0, reported: 0, unreported: 0, zero: 0,
      activeUnits: 0, retiredUnits: 0, overflow: false, suffix: Set() }

  action init = all { s' = fresh, inp' = blank("init", 0) }
  action publishStep(x: State, input: Input): bool = all { s' = x, inp' = input }
  pure def reserve(x: State, e: Row): State =
    { ...x, head: selectCandidate(x.head, e, "candidate", true), status: "Prepared", reason: "None" }
  pure def settleRow(kind: str, t: Slot, at: int, cost: str, units: int): Row =
    { ...row(kind, t.key, at), epoch: t.epoch, engineId: t.engineId + 1,
      route: 1, teardown: kind != "Complete",
      usageId: if (cost == "unknown") 0 else t.engineId + 2, cost: cost, units: units }
  pure def stop(x: State, cause: str, at: int): State =
    { ...x, head: selectCandidate(x.head, row("Stop", noKey, at), "candidate", true), status: "Prepared",
      reason: cause, term: cause,
      dropped: x.slots.foldl(Set(), (s0, t) =>
        if (t.phase == "empty") s0 else s0.union(Set(t.key.item))) }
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
      stop(s, "Step_Limit", at)
      else { ...reserve(s, e), source: if (op == "Reserve") "reserved"
        else if (op == "Dispatch") "dispatched" else "done" }
    all {
      s.lane != "none", s.term == "None",
      (op == "Reserve" and s.source == "empty") or
        (op == "Dispatch" and s.source == "reserved") or (op == "Complete" and s.source == "dispatched"),
      publishStep(x, { ...blank(op, at), key: sourceKey })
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
      else if (short) stop(s, "Step_Limit", at)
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
      publishStep(x, { ...blank("Reserve", at), slot: idx, key: key })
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
      publishStep({ ...q, slots: s.slots.replaceAt(idx, { ...t, epoch: epoch,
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
    all {
      s.term == "None",
      t.phase == "started",
      countKey(s.head, "Nudge", t.key) == countKey(s.head, "Nudge_Result", t.key),
      publishStep(x, { ...blank("Complete", at), slot: idx, key: t.key, value: units, cost: cost,
        route: e.route, session: e.session, teardown: e.teardown, engineId: e.engineId, tamper: tamper })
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
      publishStep({ ...q, slots: s.slots.replaceAt(idx,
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
      publishStep({ ...x, reason: verdict, slots: x.slots.replaceAt(idx,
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
      publishStep({ ...q, slots: s.slots.replaceAt(idx, { ...t, engineId: e.engineId }) },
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
      publishStep({ ...q, slots: s.slots.replaceAt(idx, { ...t, phase: mode, engineId: t.engineId + 1 }) },
        { ...blank("Tick", at), slot: idx, key: t.key, mode: mode })
    }
  }

  action replaceCost(idx: int, at: int, cost: str, units: int): bool = {
    val t = s.slots[idx]
    val verdict = debit(s.head, s.limit, s.cap, "Replace_Reserve", 1)
    val e = settleRow(if (verdict == "Applied") "Replace_Reserve" else "Watch_Meta", t, at, cost, units)
    val base = closedCost(reserve(s, e), e)
    val q = { ...base, activeUnits: s.activeUnits + unitsIn(e),
      overflow: not(fits(s.retiredUnits, s.activeUnits + unitsIn(e))) }
    val x = if (verdict == "Applied")
      { ...q, slots: s.slots.replaceAt(idx, { ...free(idx), key: workerKey(t.key.item, 2),
        phase: "reserved", engineId: e.usageId, lineUnits: t.lineUnits + unitsIn(e) }) }
      else stop(q, if (verdict == "Restart_Cap") "Timeout" else "Step_Limit", at)
    all {
      s.term == "None",
      t.phase == "Rerun" or t.phase == "Handover", fits(t.lineUnits, unitsIn(e)),
      pairMatches(e, pairedUsage(e, "none")),
      publishStep({ ...x, reason: verdict },
        { ...blank("Stop_Confirmed", at), slot: idx, key: t.key, mode: t.phase, cost: cost, value: units,
          route: e.route, session: e.session, teardown: e.teardown, engineId: e.engineId })
    }
  }

  action replace(idx: int, at: int): bool = replaceCost(idx, at, "absent", 0)

  action join(at: int): bool = {
    val key = joinKey(s)
    val x = if (s.joined or not(allDone(s))) { ...s, status: "Idle", reason: "None" }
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
      publishStep(x, { ...blank("Join", at), key: key })
    }
  }

  action cancel(at: int): bool = all {
    s.term == "None", s.source == "done",
    publishStep(stop(s, "Cancelled", at), blank("Cancel", at))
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
      val h = selectCandidate(q.head, row("Recover", key, at), "candidate", true)
      { ...q, head: h, joinActive: key, joinRevision: h.rev }
    } else q
    all {
      s.reopens < 2, live(s) == 0,
      publishStep({ ...x, reopens: s.reopens + 1, status: "Reopened", reason: "None" }, blank("Reopen", at))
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
  pure def later(a: int, b: int): int = if (a < b) b else a
  def latest = s.head.rows.foldl(0, (a, e) => later(a, e.sample))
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
}
