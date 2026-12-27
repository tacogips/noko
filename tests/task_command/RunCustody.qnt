// Separate traces keep the positional witnesses in TaskRun and TaskCommand stable.
module RunCustody {
  type Input = { op: str, slot: int, ticket: int, flag: bool }
  type Slot = { phase: str, ticket: int }
  type World = { a: Slot, b: Slot, last: int, closed: bool, allowed: bool,
                 starts: int, messages: int, reports: int, version: int, fence: int,
                 expired: bool, cancelled: bool, current: bool, disposition: str }

  var inp: Input
  var w: World
  type Successor = { permitA: int, permitB: int, winner: int, phase: str, closed: bool,
    spent: bool, claim: bool, expired: bool, entries: int, accepted: int, sends: int,
    version: int, fence: int, allowed: bool }
  var s: Successor
  pure val source: Successor = {permitA: 0, permitB: 0, winner: 0, phase: "scheduled",
    closed: false, spent: false, claim: false, expired: false, entries: 0, accepted: 0,
    sends: 0, version: 4, fence: 2, allowed: false}

  pure def permit(o: Successor, slot: int): int = if (slot == 0) o.permitA else o.permitB

  pure def stepSuccessor(prior: Successor, i: Input): Successor = {
    val o = { ...prior, allowed: false }
    val live = o.claim and not(o.expired) and o.winner == i.ticket
    val matching = i.ticket > 0 and permit(o, i.slot) == i.ticket
    if (i.op == "succ-approve" and i.flag and i.ticket > 0 and not(o.closed) and not(o.spent) and o.phase == "scheduled")
      if (i.slot == 0) { ...o, permitA: i.ticket, allowed: true } else { ...o, permitB: i.ticket, allowed: true }
    else if (i.op == "succ-close") { ...o, closed: true, permitA: 0, permitB: 0, allowed: true }
    else if (i.op == "succ-rollback" and matching)
      if (i.slot == 0) { ...o, permitA: 0, allowed: true } else { ...o, permitB: 0, allowed: true }
    else if (i.op == "succ-commit" and not(o.closed) and matching and not(o.spent) and i.flag)
      { ...o, winner: i.ticket, phase: "queued", spent: true, claim: true, version: 5, fence: 3, allowed: true }
    else if (i.op == "succ-unknown" and not(o.closed) and matching and not(o.spent))
      { ...o, winner: i.ticket, phase: "uncertain", spent: true, claim: true, version: 5, fence: 3,
        allowed: true, permitA: 0, permitB: 0 }
    else if (i.op == "succ-deliver" and live and o.phase == "queued")
      { ...o, phase: "delivered", allowed: true }
    else if (i.op == "succ-renew" and live and o.phase == "queued") { ...o, allowed: true }
    else if (i.op == "succ-lose" and live and o.phase == "queued")
      { ...o, phase: "uncertain", allowed: true }
    else if (i.op == "succ-enter" and live and i.flag and o.phase == "delivered" and o.entries == 0)
      { ...o, entries: 1, allowed: true }
    else if (i.op == "succ-publish" and live and o.phase == "delivered" and o.entries == 1)
      { ...o, phase: "settled", claim: false, accepted: 1, sends: 1, version: 6, fence: 4, allowed: true }
    else if (i.op == "succ-expire") { ...o, expired: true }
    else if (i.op == "succ-reopen")
      { ...o, permitA: 0, permitB: 0, closed: false, expired: false,
        phase: if (o.claim) "uncertain" else o.phase, allowed: true }
    else o
  }

  pure val free: Slot = {phase: "Free", ticket: 0}
  pure val initial: World = {a: free, b: free, last: 0, closed: false, allowed: false,
    starts: 0, messages: 0, reports: 0, version: 2, fence: 1,
    expired: false, cancelled: false, current: true, disposition: "Unknown"}

  pure def readSlot(o: World, i: int): Slot = if (i == 0) o.a else o.b

  pure def writeSlot(o: World, i: int, slot: Slot): World =
    if (i == 0) { ...o, a: slot, allowed: true } else { ...o, b: slot, allowed: true }

  pure def isTicket(o: World, i: Input, phase: str): bool =
    i.ticket > 0 and readSlot(o, i.slot).ticket == i.ticket and readSlot(o, i.slot).phase == phase

  pure def registered(o: World, i: Input, phase: str): World =
    writeSlot(o, i.slot, {phase: phase, ticket: i.ticket})

  pure def canDeliver(o: World, i: Input): bool =
    isTicket(o, i, "Queued") and o.a.phase != "Executing" and o.b.phase != "Executing" and
    ((readSlot(o, 1 - i.slot).phase != "Queued" and readSlot(o, 1 - i.slot).phase != "Preparing") or
      i.ticket < readSlot(o, 1 - i.slot).ticket)

  pure def reserve(o: World): World =
    if (o.closed or (o.a != free and o.b != free)) o
    else writeSlot({ ...o, last: o.last + 1 }, if (o.a == free) 0 else 1,
             {phase: "Preparing", ticket: o.last + 1})

  pure def recover(o: World, i: Input): World =
    if (o.disposition == "Reported" and o.current and i.flag) { ...o, allowed: true }
    else if (o.disposition == "Pending" and not(o.expired) and not(o.cancelled) and o.current and i.flag)
      { ...o, disposition: "Reported", allowed: true, reports: o.reports + 1, messages: o.messages + 1,
        version: o.version + 1, fence: o.fence + 1 }
    else o

  pure def stepWorld(prior: World, i: Input): World = {
    val o = { ...prior, allowed: false }
    if (i.op == "reserve") reserve(o)
    else if (i.op == "close") { ...o, closed: true, allowed: true }
    else if (i.op == "commit" and not(o.closed) and isTicket(o, i, "Preparing")) registered(o, i, "Queued")
    else if (i.op == "rollback" and isTicket(o, i, "Preparing")) writeSlot(o, i.slot, free)
    else if (i.op == "deliver" and canDeliver(o, i)) registered({ ...o, starts: o.starts + 1 }, i, "Executing")
    else if (i.op == "finish" and isTicket(o, i, "Executing"))
      if (i.flag) writeSlot(o, i.slot, free) else registered(o, i, "Unresolved")
    else if (i.op == "unknown" and isTicket(o, i, "Preparing")) registered(o, i, "Unresolved")
    else if (i.op == "join") { ...o, allowed: o.closed and
      (o.a == free or o.a.phase == "Unresolved") and (o.b == free or o.b.phase == "Unresolved") }
    else if (i.op == "expire") { ...o, expired: true }
    else if (i.op == "cancel") { ...o, cancelled: true }
    else if (i.op == "stale") { ...o, current: false }
    else if (i.op == "fresh") { ...o, expired: false, cancelled: false, current: true }
    else if (i.op == "suspend" and o.disposition == "Unknown") { ...o, disposition: "Pending" }
    else if (i.op == "recover") recover(o, i)
    // Ticket values here are independent process observations: 0 unknown,
    // 1 present, 2 absent. Slot 0 means foreground, slot 1 means composed.
    else if (i.op == "orphan") { ...o, allowed: o.expired and o.current and
      (i.flag or (i.slot == 0 and i.ticket == 2)) }
    else o
  }

  action init = all { w' = initial, s' = source, inp' = {op: "init", slot: 0, ticket: 0, flag: false} }
  action effect(op: str, slot: int, ticket: int, flag: bool): bool = {
    val input = {op: op, slot: slot, ticket: ticket, flag: flag}
    all { w' = stepWorld(w, input), s' = stepSuccessor(s, input), inp' = input }
  }
  action doOp(op: str): bool = effect(op, 0, 0, false)
  action step = {
    nondet op = Set("reserve", "close", "commit", "rollback", "deliver", "finish", "unknown", "join",
      "expire", "cancel", "stale", "fresh", "suspend", "recover", "orphan",
      "succ-approve", "succ-close", "succ-rollback", "succ-commit", "succ-unknown", "succ-deliver",
      "succ-renew", "succ-lose", "succ-enter", "succ-publish", "succ-expire", "succ-reopen").oneOf()
    nondet slot = Set(0, 1).oneOf()
    nondet ticket = Set(0, 1, 2, 3, 4).oneOf()
    nondet flag = Set(true, false).oneOf()
    effect(op, slot, ticket, flag)
  }
  val safe = and {
    w.a.ticket <= w.last, w.b.ticket <= w.last, w.starts <= w.last,
    w.a.ticket == 0 or w.b.ticket == 0 or w.a.ticket != w.b.ticket,
    not(w.a.phase == "Executing" and w.b.phase == "Executing"),
    w.reports <= 1, w.messages == w.reports, w.version == 2 + w.reports, w.fence == 1 + w.reports,
    s.entries <= 1, s.accepted <= s.entries, s.sends == s.accepted,
    s.spent == (s.winner > 0), s.claim implies s.spent,
    s.version == 4 + (if (s.spent) 1 else 0) + s.sends, s.fence == s.version - 2,
  }

  run early_send_run = init.then(doOp("reserve")).then(effect("deliver", 0, 1, false))
    .then(effect("rollback", 0, 1, false)).expect(w.starts == 0)
  run late_admit_run = init.then(doOp("reserve")).then(doOp("close"))
    .then(effect("commit", 0, 1, false)).expect(w.a.phase == "Preparing" and not(w.allowed))
  run lost_custody_run = init.then(doOp("reserve")).then(effect("commit", 0, 1, false))
    .then(effect("deliver", 0, 1, false)).then(doOp("close")).then(doOp("join")).expect(not(w.allowed))
    .then(effect("finish", 0, 1, false)).then(doOp("expire")).then(effect("orphan", 0, 0, false))
    .expect(not(w.allowed) and w.a.phase == "Unresolved")
  run drain_run = init.then(doOp("reserve")).then(doOp("reserve")).then(doOp("reserve")).expect(not(w.allowed))
    .then(effect("commit", 0, 1, false)).then(effect("commit", 1, 2, false)).then(doOp("close"))
    .then(effect("deliver", 1, 2, false)).expect(not(w.allowed))
    .then(effect("deliver", 0, 1, false)).then(effect("finish", 0, 1, true))
    .then(effect("deliver", 1, 2, false)).then(effect("finish", 1, 2, true))
    .then(doOp("join")).expect(w.starts == 2 and w.allowed)
  run orphan_absent_run = init.then(doOp("expire")).then(effect("orphan", 0, 2, false)).expect(w.allowed)
  run orphan_live_run = init.then(doOp("expire")).then(effect("orphan", 0, 1, false)).expect(not(w.allowed))
    .then(effect("orphan", 0, 0, false)).expect(not(w.allowed))
    .then(effect("orphan", 1, 2, false)).expect(not(w.allowed))
    .then(effect("orphan", 1, 0, true)).expect(w.allowed)
  run stale_settlement_run = init.then(doOp("suspend")).then(doOp("expire"))
    .then(effect("recover", 0, 0, true)).expect(w.messages == 0)
    .then(doOp("fresh")).then(doOp("stale")).then(effect("recover", 0, 0, true)).expect(w.messages == 0)
    .then(doOp("fresh")).then(doOp("cancel")).then(effect("recover", 0, 0, true)).expect(w.messages == 0)
  run duplicate_report_run = init.then(doOp("suspend")).then(effect("recover", 0, 0, true))
    .then(effect("recover", 0, 0, true)).expect(w.reports == 1 and w.messages == 1)

  run successor_race_run = init.then(effect("succ-approve", 0, 1, true))
    .then(effect("succ-approve", 1, 2, true)).then(effect("succ-commit", 0, 1, true))
    .then(effect("succ-commit", 1, 2, true)).expect(s.winner == 1 and not(s.allowed))
    .then(effect("succ-renew", 0, 1, false)).expect(s.allowed)
    .then(effect("succ-deliver", 0, 1, false)).then(effect("succ-enter", 0, 1, true))
    .then(effect("succ-publish", 0, 1, false)).then(doOp("succ-reopen")).expect(s.sends == 1 and not(s.claim))

  run successor_inferred_run = init.then(effect("succ-approve", 0, 1, false))
    .then(effect("succ-commit", 0, 1, true)).expect(not(s.spent))

  run successor_host_run = init.then(effect("succ-approve", 0, 1, true))
    .then(effect("succ-commit", 0, 1, false)).expect(not(s.spent))

  run successor_entry_run = init.then(effect("succ-approve", 0, 1, true))
    .then(effect("succ-deliver", 0, 1, false)).expect(s.entries == 0 and not(s.allowed))
    .then(effect("succ-commit", 0, 1, true)).then(effect("succ-deliver", 0, 1, false))
    .then(effect("succ-enter", 0, 1, false)).expect(s.entries == 0)

  run successor_expired_run = init.then(effect("succ-approve", 0, 1, true))
    .then(effect("succ-commit", 0, 1, true)).then(effect("succ-deliver", 0, 1, false))
    .then(effect("succ-enter", 0, 1, true)).then(doOp("succ-expire"))
    .then(effect("succ-publish", 0, 1, false)).expect(s.sends == 0 and s.claim)

  run successor_unknown_run = init.then(effect("succ-approve", 0, 1, true))
    .then(effect("succ-unknown", 0, 1, false)).then(doOp("succ-reopen"))
    .then(effect("succ-approve", 0, 2, true)).expect(s.claim and s.permitA == 0 and s.phase == "uncertain")

  run successor_rollback_run = init.then(effect("succ-approve", 1, 1, true))
    .then(effect("succ-rollback", 1, 1, false)).then(doOp("succ-reopen"))
    .then(effect("succ-approve", 1, 2, true)).then(effect("succ-commit", 1, 2, true))
    .then(effect("succ-lose", 1, 2, false)).then(doOp("succ-reopen")).expect(s.claim and s.entries == 0)
}
