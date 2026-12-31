// A distinguished desktop slot, one same-target competitor, and one other
// ticket. Record visibility, durability and socket receipt are separate.
module handoff {
  type Binding = { session: int, plan: int, instance: int, grant: int, stamp: int,
                   access: int, bytes: int, route: int, level: int, consent: bool }
  type Event = { op: str, arg: str, key: int, input: Binding, result: str }
  type Slot = { phase: str, child: str, disk: str, durable: str, pending: str,
                ack: str, visible: bool, premature: bool, committed: bool, offer: int, serial: int,
                ticket: int, lastTicket: int, generation: int, nextSession: int, mode: str,
                frozen: Binding, actual: Binding, reviewed: bool, owner: bool,
                live: bool, stop: bool, exited: bool, locked: bool, uncertain: bool,
                blocked: bool, retryable: bool, reaped: bool, orphan: bool, peer: str,
                reserved: bool, abandoned: bool, mkdir: bool, started: bool,
                issued: int, winner: str, loss: str, status: str, physical: bool,
                takenSerial: int, takenKey: int, offerKey: int, hubCounter: int, keyHeld: bool, sendCut: str, fileSynced: bool,
                childFailure: str, childResult: str, pid: int, birth: int, waited: str, elapsed: int, termSent: bool, killSent: bool }
  pure val MAX = 18446744073709551615
  pure val SERIAL_MAX = 72057594037927935
  // The plan and instance digests can differ across bindings for one target.
  pure val A: Binding = { session: 1, plan: 1, instance: 11, grant: 21, stamp: 1,
                          access: 1, bytes: 1, route: 1, level: 1, consent: true }
  pure val B: Binding = A.with("plan", 2).with("instance", 12).with("grant", 22)
  pure def event(op: str, arg: str, key: int, input: Binding, result: str): Event =
    { op: op, arg: arg, key: key, input: input, result: result }

  var s: Slot
  var last: Event
  var dispatched: bool
  pure val initial: Slot = {
    phase: "Idle", child: "None", disk: "Idle", durable: "Idle", pending: "None",
    ack: "None", visible: false, premature: false, committed: false, offer: 0, serial: 0, ticket: 0,
    lastTicket: 0, generation: 0, nextSession: 1, mode: "Instance", frozen: A, actual: A,
    reviewed: false, owner: true, live: true, stop: false, exited: false, locked: false,
    uncertain: false, blocked: false, retryable: false, reaped: false, orphan: false, peer: "None",
    reserved: false, abandoned: false, mkdir: false, started: false, issued: 0,
    winner: "None", loss: "None", status: "Idle", physical: false,
    takenSerial: 0, takenKey: 0, offerKey: 0, hubCounter: 0, keyHeld: false, sendCut: "None", fileSynced: false,
    childFailure: "None", childResult: "None", pid: 0, birth: 0, waited: "None", elapsed: 0, termSent: false, killSent: false,
  }
  action init = all { s' = initial, dispatched' = true, last' = event("init", "", 0, A, "Idle") }
  action physicalStart(serialBefore: int, hubBefore: int): bool = all {
    s' = initial.with("physical", true).with("serial", serialBefore).with("hubCounter", hubBefore),
    dispatched' = true,
    last' = event("init", "physical", serialBefore, A, "Idle"),
  }
  action physicalInit = physicalStart(0, 0)
  action physicalSerialInit = physicalStart(SERIAL_MAX - 1, 0)

  pure def canSend(x: Slot): bool = x.owner and x.live and not(x.stop) and not(x.exited)
  pure def dispatchInput(b: Binding, fault: str): Binding =
    if (fault == "rows") b.with("access", 2)
    else if (fault == "bytes") b.with("bytes", 2)
    else if (fault == "route") b.with("route", 2)
    else if (fault == "level") b.with("level", 2)
    else if (fault == "grant") b.with("grant", 99)
    else if (fault == "stamp") b.with("stamp", 2)
    else if (fault == "consent") b.with("consent", false)
    else b

  action publish(key: int): bool = {
    val ok = key > s.serial and key <= SERIAL_MAX
    all {
      not(s.physical), s.phase == "Idle", s.ticket == 0,
      s' = if (ok) s.with("offer", key).with("serial", key) else s,
      dispatched' = true,
      last' = event("offerPublish", "", key, A, if (ok) "Published" else "Refused"),
    }
  }

  action publishSuccessor(key: int): bool = {
    val nextSerial = s.serial + 1
    val ok = nextSerial <= SERIAL_MAX
    all {
      // Two ordinary publications cover replacement. The ceiling witness starts
      // with a legal persisted counter instead of traversing every successor.
      s.physical, s.phase == "Idle", s.takenSerial == 0,
      s.serial < 2 or s.serial >= SERIAL_MAX - 1,
      s' = if (ok) s.with("offer", nextSerial).with("serial", nextSerial).with("offerKey", key) else s,
      dispatched' = true,
      last' = event("offerSuccessor", "", key, A, if (ok) "Published" else "Refused"),
    }
  }

  action takeExact(serial: int, key: int): bool = {
    val ok = serial != 0 and serial == s.offer and key == s.offerKey
    all {
      s.physical, s.phase == "Idle", s.serial != 0,
      s' = if (ok) s.with("offer", 0).with("offerKey", 0).with("takenSerial", serial).with("takenKey", key) else s,
      dispatched' = true,
      last' = event("offerTakeExact", "", serial, A.with("stamp", key), if (ok) "Taken" else "Refused"),
    }
  }

  action allocateTicket: bool = all {
    s.physical, s.takenSerial != 0, s.ticket == 0, s.hubCounter < MAX,
    s' = s.with("ticket", s.hubCounter + 1).with("hubCounter", s.hubCounter + 1),
    dispatched' = true,
    last' = event("allocateTicket", "", s.takenKey, A, "Allocated"),
  }

  action invalidate(key: int): bool = all {
    not(s.physical), key != 0, s.ticket == 0,
    s' = if (key == s.offer) s.with("offer", 0) else s,
    dispatched' = true,
    last' = event("offerInvalidate", "", key, A, if (key == s.offer) "Invalidated" else "Stale"),
  }

  action invalidateExact(serial: int, key: int): bool = {
    val ok = serial != 0 and serial == s.offer and key == s.offerKey
    all {
      s.physical, serial != 0,
      s' = if (ok) s.with("offer", 0).with("offerKey", 0) else s,
      dispatched' = true,
      last' = event("offerInvalidateExact", "", serial, A.with("stamp", key), if (ok) "Invalidated" else "Stale"),
    }
  }

  action take(key: int): bool = {
    val ok = key == s.offer and key != 0
    all {
      not(s.physical), s.serial != 0, s.phase == "Idle",
      s' = if (ok) s.with("offer", 0).with("ticket", key) else s,
      dispatched' = true,
      last' = event("offerTake", "", key, A, if (ok) "Taken" else "Refused"),
    }
  }

  action review(input: Binding, mode: str): bool = all {
    s.phase == "Idle", s.status == "Idle", s.ticket != 0, not(s.reviewed),
    s' = s.with("frozen", input).with("actual", input).with("mode", mode).with("reviewed", input.consent),
    dispatched' = true,
    last' = event("review", mode, s.ticket, input, if (input.consent) "Affirmative" else "Refused"),
  }

  action peer(state: str): bool = all {
    (s.phase == "Idle" and s.status == "Idle" and s.peer == "None")
      or (s.phase == "Exited" and s.peer == "Confirmed" and state == "Settled"),
    s' = s.with("peer", state),
    dispatched' = true,
    last' = event("peer", state, 2, B, state),
  }

  // One reviewed admission in a ready service. The peer tags distinguish
  // physical availability from the persisted same-target checks at spawn.
  action launch(key: int, mode: str): bool = {
    val valid = key == s.ticket and key > s.lastTicket and s.reviewed and mode == s.mode
    val result = if (not(valid)) "Refused"
      else if (s.peer == "UntargetedBlock") "Indeterminate"
      else if (s.peer == "Full") "Busy" else "Pending"
    val nextState = if (valid) s.with("lastTicket", key) else s
    all {
      s.phase == "Idle", s.status == "Idle",
      s' = if (result == "Pending") nextState.with("phase", "Enqueued").with("status", "Pending") else nextState,
      dispatched' = true,
      last' = event("launch", mode, key, s.frozen, result),
    }
  }

  action boundary: bool = all {
    s.phase == "Idle", s.generation == 0,
    s' = s.with("generation", MAX),
    dispatched' = true,
    last' = event("generationBoundary", "", 0, A, "Max"),
  }

  pure def compatiblePeer(x: Slot): bool =
    x.peer == "None" or (x.peer == "Confirmed" and Set("Concurrent", "Reload").contains(x.mode))

  // The service consumes the queued admission. A successful turn returns
  // Pending with a child and durable Intent; either early denial has neither.
  action spawn: bool = {
    val result = if (not(compatiblePeer(s))) "Busy"
      else if (s.generation == MAX) "Indeterminate" else "Pending"
    all {
      s.phase == "Enqueued", s.durable == "Idle", canSend(s),
      s' = if (result == "Busy") s.with("phase", "Rejected").with("status", result)
        else if (result == "Indeterminate") s.with("phase", "Blocked").with("status", result).with("blocked", true)
        else s.with("phase", "Active").with("child", "Intent").with("disk", "Intent")
          .with("durable", "Intent").with("generation", s.generation + 1)
          .with("pid", if (s.physical) 1 else 0).with("birth", if (s.physical) 1 else 0),
      dispatched' = true,
      last' = event("spawn", s.mode, s.ticket, s.frozen, result),
    }
  }

  val instanceMode = s.mode == "Instance" or s.mode == "Concurrent"

  action frame(kind: str, key: int): bool = {
    val prep = kind == "Prepare"
    val isReserved = kind == "Reserved"
    val phaseOk = if (prep) instanceMode and s.durable == "Intent" and s.child == "Intent" and canSend(s)
      and (not(s.physical) or s.keyHeld)
      else if (isReserved) instanceMode and s.durable == "Prepared" and s.child == "Reserved" and s.owner and s.live
      else not(instanceMode) and s.durable == "Intent" and s.child == "Intent" and canSend(s)
    val result = if (key == s.ticket and phaseOk)
      (if (prep) "Prepared" else if (isReserved) "Confirmed" else "Acknowledged") else "Refused"
    all {
      s.phase == "Active", s.pending == "None", not(s.exited),
      (prep and s.child == "Intent") or (isReserved and s.child == "Reserved") or (kind == "Admitted" and not(instanceMode)),
      s' = if (result == "Refused") s else s.with("pending", result).with("visible", false).with("fileSynced", false),
      dispatched' = true,
      last' = event("frame", kind, key, s.actual, result),
    }
  }

  action write(cut: str): bool = {
    val p = s.pending
    val before = if (p == "Confirmed") "Prepared" else "Intent"
    val failure = if (p == "Prepared") "AdmissionInterrupted" else "Indeterminate"
    val parentFailure = if (s.physical) "Requested" else failure
    all {
      s.phase == "Active", p != "None", s.durable == before, not(s.exited),
      if (cut == "fileSync") s.physical and not(s.fileSynced) and not(s.visible)
      else if (cut == "rename") not(s.visible) and (not(s.physical) or s.fileSynced)
      else if (cut == "directorySync") s.visible else true,
      s' = if (cut == "fileSync") s.with("fileSynced", true)
        else if (cut == "rename") s.with("disk", p).with("visible", true)
        else if (cut == "directorySync") s.with("durable", p).with("pending", "None").with("visible", false)
          .with("committed", p == "Acknowledged").with("status", if (p == "Acknowledged") "Committed" else s.status)
        else s.with("pending", "None").with("stop", true).with("blocked", p != "Prepared" or s.visible)
          .with("status", parentFailure).with("childFailure", if (s.physical) failure else "None"),
      dispatched' = true,
      last' = event("persist", cut, s.ticket, s.actual, if (cut == "broken") parentFailure else p),
    }
  }

  // The ack hook sees the durable predecessor before queueing changes the channel.
  action beforeQueue(kind: str): bool = {
    val preparedAck = kind == "Prepared_Ack"
    val predecessor = if (preparedAck) "Prepared" else "Confirmed"
    val childPhase = if (preparedAck) "Intent" else "Reserved"
    all {
      s.physical, s.phase == "Active", canSend(s), s.ack == "None", s.sendCut == "None",
      s.disk == predecessor, s.durable == predecessor, s.child == childPhase,
      s' = s.with("sendCut", kind),
      dispatched' = true,
      last' = event("beforeQueue", kind, s.ticket, s.actual, "Observed"),
    }
  }

  action enterKey: bool = {
    val exact = s.nextSession == s.frozen.session
    all {
      s.physical, s.phase == "Active", instanceMode, s.child == "Intent",
      canSend(s), not(s.keyHeld), s.pending == "None", s.durable == "Intent",
      s' = if (exact) s.with("keyHeld", true) else s.with("stop", true).with("status", "Stale"),
      dispatched' = true,
      last' = event("enterKey", "", s.ticket, s.frozen, if (exact) "Locked" else "Stale"),
    }
  }

  action queue(kind: str, bypass: bool): bool = {
    val first = kind == "Prepared_Ack"
    val received = if (first) s.child == "Intent" else s.child == "Reserved"
    val exact = if (first) s.durable == "Prepared" else s.durable == "Confirmed"
    all {
      s.phase == "Active", instanceMode, received, s.ack == "None", canSend(s),
      not(s.physical) or s.sendCut == kind or bypass,
      exact or (bypass and s.pending == (if (first) "Prepared" else "Confirmed")),
      s' = s.with("ack", if (first) "PreparedQueued" else "StartQueued").with("premature", s.premature or not(exact))
        .with("sendCut", "None"),
      dispatched' = true,
      last' = event("queue", kind, s.ticket, s.actual, "Queued"),
    }
  }

  action queueFailed: bool = all {
    s.physical, s.phase == "Active", s.sendCut != "None", s.ack == "None", canSend(s),
    s' = s.with("sendCut", "None").with("stop", true).with("status", "Requested")
      .with("childFailure", if (s.sendCut == "Prepared_Ack") "AdmissionInterrupted" else "Indeterminate"),
    dispatched' = true,
    last' = event("queueFailed", s.sendCut, s.ticket, s.actual, "Requested"),
  }

  action flush: bool = {
    val first = s.ack == "PreparedQueued"
    all {
      s.phase == "Active", canSend(s), first or s.ack == "StartQueued",
      s' = s.with("ack", if (first) "PreparedFlushed" else "StartFlushed")
        .with("committed", not(first)).with("status", if (first) s.status else "Committed"),
      dispatched' = true,
      last' = event("flush", s.ack, s.ticket, s.actual, "Flushed"),
    }
  }

  action receive(key: int): bool = {
    val first = s.ack == "PreparedFlushed"
    val ok = key == s.ticket and canSend(s)
    all {
      s.phase == "Active", first or s.ack == "StartFlushed",
      s' = s.with("ack", "None").with("child", if (ok) (if (first) "PreparedReceived" else "StartReceived") else s.child)
        .with("stop", not(ok) or s.stop),
      dispatched' = true,
      last' = event("receive", s.ack, key, s.actual, if (ok) "Received" else "Refused"),
    }
  }

  action reserve: bool = {
    val exact = s.frozen.session == s.nextSession
    all {
      s.phase == "Active", s.child == "PreparedReceived", canSend(s), not(s.reserved),
      not(s.physical) or s.keyHeld,
      s' = if (exact) s.with("child", "Reserved").with("reserved", true).with("nextSession", s.nextSession + 1).with("keyHeld", false)
        else s.with("stop", true).with("status", "Stale"),
      dispatched' = true,
      last' = event("reserve", "", s.ticket, s.frozen, if (exact) "Reserve" else "Stale"),
    }
  }

  action competingReserve: bool = {
    val peerKey = if (s.ticket == 1) 2 else 1
    val wins = s.nextSession == s.frozen.session and not(s.keyHeld)
    all {
      s.phase == "Active", s.peer == "Confirmed", s.mode == "Concurrent",
      s' = if (wins) s.with("nextSession", s.nextSession + 1).with("peer", "Won") else s,
      dispatched' = true,
      last' = event("competingReserve", "", peerKey, s.frozen, if (wins) "Reserve" else if (s.keyHeld) "Blocked" else "Stale"),
    }
  }

  action rejectWrite: bool = all {
    s.phase == "Active", s.pending != "None",
    s' = s,
    dispatched' = true,
    last' = event("persist", "wrongPredecessor", s.ticket, s.actual, "Refused"),
  }

  action start(op: str): bool = {
    val mkdir = op == "mkdir"
    all {
      s.phase == "Active", canSend(s), s.child == (if (mkdir) "StartReceived" else "Directory"),
      s' = s.with("child", if (mkdir) "Directory" else "Started")
        .with("mkdir", true).with("started", not(mkdir)),
      dispatched' = true,
      last' = event(op, "", s.ticket, s.frozen, if (mkdir) "Created" else "Start"),
    }
  }

  action issue(fault: str, bypass: bool): bool = {
    val actual = dispatchInput(s.frozen, fault)
    val ok = s.reviewed and (actual == s.frozen or (bypass and Set("route", "level").contains(fault)))
    all {
      s.phase == "Active", canSend(s), s.issued == 0,
      if (instanceMode) s.started else s.durable == "Acknowledged",
      s' = if (ok) s.with("issued", 1).with("actual", actual)
        else s.with("stop", true).with("status", "Refused"),
      dispatched' = true,
      last' = event("issue", fault, s.ticket, actual, if (ok) "Issued" else "Refused"),
    }
  }

  action finish(winner: str, key: int): bool = {
    val ok = key == s.ticket and s.issued == 1 and s.phase == "Active" and s.winner == "None"
    all {
      s.issued == 1,
      s' = if (ok) s.with("winner", winner) else s,
      dispatched' = true,
      last' = event("finish", winner, key, s.actual, if (ok) winner else "Ignored"),
    }
  }

  action stop(key: int): bool = {
    val liveMatch = key == s.ticket and not(s.exited) and not(s.uncertain)
      and (s.physical or s.winner == "None")
    val settledMatch = s.physical and key == s.ticket and s.reaped and s.winner != "None"
    all {
      s.phase == "Active" or (s.physical and Set("Exited", "Reconciled", "Retired").contains(s.phase)),
      s' = if (liveMatch) s.with("stop", true).with("status", "Requested") else s,
      dispatched' = true,
      last' = event("stop", "", key, s.actual,
        if (liveMatch) "Requested" else if (settledMatch) s.winner else "Stale"),
    }
  }

  action loss(kind: str): bool = {
    val first = s.ack == "PreparedFlushed" or s.ack == "PreparedQueued"
    all {
      s.phase == "Active", not(s.stop),
      kind != "socket" or (s.ack != "None"),
      s' = s.with("owner", s.owner and kind != "owner").with("live", s.live and kind != "expiry")
        .with("stop", true).with("ack", "None")
        .with("loss", if (kind == "socket") (if (first) "Prepared" else "Start") else kind)
        .with("status", if (s.physical) "Requested"
          else if (kind == "socket" and first) "AdmissionInterrupted" else "Indeterminate")
        .with("childFailure", if (not(s.physical)) "None"
          else if (kind == "socket" and first) "AdmissionInterrupted" else "Indeterminate"),
      dispatched' = true,
      last' = event("loss", kind, s.ticket, s.actual, if (first) "PreparedLost" else "Interrupted"),
    }
  }

  action observeChildFailure: bool = all {
    s.physical, s.phase == "Active", s.childFailure != "None", s.childResult == "None",
    s' = s.with("childResult", s.childFailure),
    dispatched' = true,
    last' = event("childFailure", "", s.ticket, s.actual, s.childFailure),
  }

  action exit(proof: str): bool = {
    val exact = proof == "wait" or proof == "orphan"
    all {
      s.phase == "Active", s.pending == "None",
      s' = s.with("phase", "Exited").with("exited", exact).with("reaped", proof == "wait")
        .with("orphan", proof == "orphan").with("uncertain", not(exact)).with("stop", true)
        .with("ack", "None").with("blocked", not(exact) or s.blocked)
        .with("keyHeld", false).with("sendCut", "None")
        .with("pid", if (exact) 0 else s.pid).with("waited", if (proof == "wait") "Exited"
          else if (proof == "uncertain") "Uncertain" else s.waited),
      dispatched' = true,
      last' = event("exit", proof, s.ticket, s.actual, if (exact) "Exited" else "Indeterminate"),
    }
  }

  action reconcile(evidence: str): bool = {
    val pinned = evidence == "exact" or evidence == "absent" or evidence == "settled"
    val intentOnly = s.durable == "Intent" and instanceMode and s.disk == "Intent"
    val confirmed = s.durable == "Confirmed" and s.disk == "Confirmed"
    val absence = confirmed and evidence == "absent" and not(s.started) and s.issued == 0
    val settled = (confirmed or s.durable == "Acknowledged") and evidence == "settled" and s.winner != "None"
    val recoverable = s.exited and not(s.uncertain) and (not(s.blocked) or s.retryable)
    val ok = recoverable and pinned and (intentOnly or settled or absence)
    val result = if (ok) (if (settled) s.winner else "Refused") else "Indeterminate"
    all {
      s.phase == "Exited",
      s' = s.with("phase", if (ok) "Reconciled" else "Exited").with("locked", pinned and s.exited)
        .with("abandoned", ok and absence and s.reserved).with("blocked", not(ok))
        .with("retryable", recoverable and evidence == "busy").with("status", result),
      dispatched' = true,
      last' = event("reconcile", evidence, s.ticket, s.actual, result),
    }
  }

  action retire: bool = all {
    s.phase == "Reconciled", s.locked, s.exited,
    s' = s.with("phase", "Retired").with("disk", "Idle").with("durable", "Idle").with("ack", "None"),
    dispatched' = true,
    last' = event("retire", "", s.ticket, s.frozen, "Idle"),
  }

  action signal: bool = {
    val ok = s.phase == "Active" and s.stop and not(s.uncertain) and not(s.exited)
    all {
      s.stop,
      s' = s,
      dispatched' = true,
      last' = event("signal", "", s.ticket, s.actual, if (ok) "Signalled" else "Suppressed"),
    }
  }

  action sampleRunningWait(elapsed: int): bool = {
    val kill = elapsed >= 1900 and not(s.killSent)
    val term = not(kill) and elapsed >= 1000 and not(s.termSent)
    val observedSignal = if (kill) "KILL" else if (term) "TERM" else "None"
    all {
      s.physical, s.phase == "Active", s.pid != 0, s.stop, not(s.uncertain), elapsed >= s.elapsed,
      s' = s.with("elapsed", elapsed).with("waited", "Running")
        .with("killSent", s.killSent or kill).with("termSent", s.termSent or term),
      dispatched' = true,
      last' = event("sampleRunningWait", "", elapsed, s.actual, observedSignal),
    }
  }

  action stutter: bool = all {
    Set("Retired", "Blocked", "Rejected").contains(s.phase),
    s' = s, last' = last, dispatched' = false,
  }

  action step = any {
    publishSuccessor(1), publishSuccessor(2), takeExact(s.offer, 1), takeExact(s.offer, 2),
    takeExact(s.serial, 1), allocateTicket, enterKey, queueFailed,
    invalidateExact(s.serial, 1), invalidateExact(s.serial, 2),
    sampleRunningWait(999), sampleRunningWait(1000), sampleRunningWait(1899), sampleRunningWait(1900),
    beforeQueue("Prepared_Ack"), beforeQueue("Start_Ack"), observeChildFailure,
    publish(1), publish(2), publish(SERIAL_MAX), publish(SERIAL_MAX + 1),
    invalidate(1), invalidate(2), take(1), take(2), take(SERIAL_MAX), boundary,
    review(A, "Instance"), review(B, "Concurrent"), review(B, "Reload"), review(A, "Catalog"),
    review(A.with("consent", false), "Instance"),
    {
      nondet p = Set("Full", "UntargetedBlock", "Confirmed", "Prepared", "AckPending", "Blocked", "Settled").oneOf()
      peer(p)
    },
    launch(s.ticket, s.mode), launch(0, s.mode), spawn,
    frame("Prepare", s.ticket), frame("Reserved", s.ticket), frame("Admitted", s.ticket),
    frame("Prepare", 0), frame("Reserved", 0),
    write("fileSync"), write("rename"), write("directorySync"), write("broken"), rejectWrite,
    queue("Prepared_Ack", false), queue("Start_Ack", false), flush, receive(s.ticket), receive(0), receive(if (s.ticket == 1) 2 else 1), reserve, competingReserve,
    start("mkdir"), start("start"),
    {
      nondet f = Set("exact", "rows", "bytes", "route", "level", "grant", "stamp", "consent").oneOf()
      issue(f, false)
    },
    finish("Completed", s.ticket), finish("Cancelled", s.ticket), finish("Failed", 0),
    stop(s.ticket), stop(0), loss("socket"), loss("owner"), loss("expiry"),
    exit("wait"), exit("orphan"), exit("uncertain"),
    {
      nondet proof = Set("exact", "absent", "settled", "damaged", "busy", "wrongBirth", "wrongPin").oneOf()
      reconcile(proof)
    },
    retire, signal,
    stutter,
  }

  action skipPrepared = any { step, queue("Prepared_Ack", true) }
  action skipConfirmed = any { step, queue("Start_Ack", true) }
  action replaceRoute = any { step, issue("route", true) }
  action replaceLevel = any { step, issue("level", true) }

  val safe = and {
    not(s.premature),
    s.physical implies ((s.offer == 0) == (s.offerKey == 0)),
    s.physical and s.phase == "Active" implies (s.pid != 0 and s.birth != 0),
    s.physical and s.reaped implies (s.pid == 0 and s.waited == "Exited"),
    s.physical and s.visible implies s.fileSynced,
    s.childResult != "None" implies (s.physical and s.childResult == s.childFailure),
    s.termSent implies s.elapsed >= 1000,
    s.killSent implies s.elapsed >= 1900,
    s.physical and s.ticket != 0 implies (s.ticket == s.hubCounter and s.takenSerial != 0 and s.takenKey != 0),
    s.physical and s.child == "PreparedReceived" and s.phase == "Active" implies s.keyHeld,
    last.op == "competingReserve" and last.result == "Blocked" implies (s.keyHeld and s.peer == "Confirmed"),
    last.op == "beforeQueue" implies (s.ack == "None" and s.sendCut == last.arg),
    s.phase == "Enqueued" implies (s.ticket == s.lastTicket and s.status == "Pending" and s.child == "None"
      and s.disk == "Idle" and s.durable == "Idle" and not(s.blocked) and s.issued == 0),
    (last.op == "spawn" and last.result == "Pending") implies
      (compatiblePeer(s) and s.phase == "Active" and s.child == "Intent" and s.durable == "Intent"),
    (last.op == "spawn" and last.result != "Pending") implies
      (s.child == "None" and s.disk == "Idle" and s.durable == "Idle" and s.issued == 0),
    (last.op == "spawn" and last.result == "Busy") implies
      (not(compatiblePeer(s)) and s.phase == "Rejected" and not(s.blocked)),
    (last.op == "spawn" and last.result == "Indeterminate") implies
      (compatiblePeer(s) and s.generation == MAX and s.phase == "Blocked" and s.blocked),
    s.issued >= 0 and s.issued <= 1,
    s.issued > 0 implies (s.actual == s.frozen and s.reviewed and (not(instanceMode) or s.started)),
    s.reserved implies s.nextSession == s.frozen.session + 1,
    s.peer == "Won" implies (not(s.reserved) and s.nextSession == s.frozen.session + 1),
    s.mkdir implies s.reserved,
    s.started implies s.mkdir,
    Set("PreparedQueued", "PreparedFlushed").contains(s.ack) implies s.durable == "Prepared",
    Set("StartQueued", "StartFlushed").contains(s.ack) implies s.durable == "Confirmed",
    (last.op == "queue" or last.op == "flush") implies canSend(s),
    s.durable == "Confirmed" implies s.reserved,
    s.winner != "None" implies s.issued == 1,
    not(s.reaped and s.orphan),
    s.phase == "Retired" implies (s.exited and s.locked and not(s.blocked) and s.generation != 0),
    s.abandoned implies (s.reserved and s.exited and s.locked and not(s.started) and s.issued == 0),
    s.uncertain implies (s.blocked and not(s.retryable) and last.result != "Signalled"),
    s.retryable implies (s.blocked and s.exited and not(s.locked)),
    s.generation <= MAX,
  }

  val noPreparedLoss = not(s.loss == "Prepared" and s.blocked and not(s.reserved) and s.peer == "Settled")
  val noStartLoss = not(s.loss == "Start" and s.abandoned and s.phase == "Retired" and s.durable == "Idle")
  val noBlocked = not(s.uncertain and s.blocked and last.result == "Suppressed")

  action taken = init.then(publish(1)).then(take(1))
  action liveInstance = taken.then(review(A, "Instance")).then(launch(1, "Instance"))
    .expect(last.result == "Pending" and s.phase == "Enqueued" and s.durable == "Idle")
    .then(spawn).expect(last.result == "Pending" and s.phase == "Active" and s.durable == "Intent")
  action prepared = liveInstance.then(frame("Prepare", 1)).then(write("rename")).then(write("directorySync"))
  action reserved = prepared.then(queue("Prepared_Ack", false)).then(flush).then(receive(1)).then(reserve)
  action confirmed = reserved.then(frame("Reserved", 1)).then(write("rename")).then(write("directorySync"))
  action started = confirmed.then(queue("Start_Ack", false)).then(flush)
    .expect(s.committed and not(s.mkdir)).then(receive(1)).then(start("mkdir")).then(start("start"))
  run round_trip_run = started.then(issue("exact", false)).then(stop(1)).then(finish("Completed", 1))
    .then(finish("Cancelled", 1)).expect(last.result == "Ignored" and s.winner == "Completed")
    .then(stop(1)).expect(last.result == "Stale" and s.issued == 1)
    .then(exit("wait")).then(reconcile("settled")).then(retire).expect(safe and s.reaped and s.issued == 1)
  run prepared_loss_run = taken.then(peer("Confirmed")).then(review(B, "Concurrent"))
    .then(launch(1, "Concurrent")).then(spawn).then(frame("Prepare", 1)).then(write("rename"))
    .then(write("directorySync")).then(queue("Prepared_Ack", false)).then(flush).then(loss("socket"))
    .then(exit("wait")).then(reconcile("exact")).then(peer("Settled")).expect(safe and not(noPreparedLoss))
  run competing_reserve_run = taken.then(peer("Confirmed")).then(review(B, "Concurrent"))
    .then(launch(1, "Concurrent")).then(spawn).then(frame("Prepare", 1)).then(rejectWrite)
    .expect(last.result == "Refused" and s.durable == "Intent")
    .then(write("rename")).then(write("directorySync")).then(queue("Prepared_Ack", false))
    .then(flush).then(receive(1)).then(competingReserve).expect(last.result == "Reserve")
    .then(reserve).expect(safe and last.result == "Stale" and not(s.reserved) and s.issued == 0)
  run start_loss_run = confirmed.then(queue("Start_Ack", false)).then(flush).then(loss("socket"))
    .then(exit("wait")).then(reconcile("absent")).then(retire)
    .expect(safe and not(noStartLoss) and s.generation == 1 and s.nextSession == 2 and not(s.mkdir))
  run uncertain_run = confirmed.then(exit("uncertain")).then(reconcile("absent")).then(signal)
    .expect(safe and not(noBlocked))
  run stopped_buffer_run = reserved.then(stop(1)).then(frame("Reserved", 1)).then(write("rename"))
    .then(write("directorySync")).expect(safe and s.durable == "Confirmed" and s.ack == "None")
    .then(exit("wait")).then(reconcile("absent")).then(retire).expect(safe and s.abandoned)
  run intent_only_run = liveInstance.then(exit("orphan")).then(reconcile("exact")).then(retire)
    .expect(safe and s.orphan and not(s.reaped) and s.status == "Refused")
  run broken_prepare_run = liveInstance.then(frame("Prepare", 1)).then(write("broken"))
    .expect(safe and s.status == "AdmissionInterrupted")
  run broken_reserved_run = reserved.then(frame("Reserved", 1)).then(write("rename")).then(write("broken"))
    .expect(safe and s.disk == "Confirmed" and s.durable == "Prepared" and s.status == "Indeterminate")
  run prepared_rename_cut_run = liveInstance.then(frame("Prepare", 1)).then(write("rename"))
    .expect(safe and s.disk == "Prepared" and s.durable == "Intent" and s.ack == "None")
    .then(write("directorySync")).then(queue("Prepared_Ack", false)).expect(safe and s.ack == "PreparedQueued")
  run confirmed_rename_cut_run = reserved.then(frame("Reserved", 1)).then(write("rename"))
    .expect(safe and s.disk == "Confirmed" and s.durable == "Prepared" and s.ack == "None")
    .then(write("directorySync")).then(queue("Start_Ack", false)).expect(safe and s.ack == "StartQueued")
  run owner_loss_run = confirmed.then(queue("Start_Ack", false)).then(flush).then(loss("owner"))
    .then(exit("wait")).then(reconcile("absent")).then(retire).expect(safe and s.issued == 0)
  run expiry_run = confirmed.then(queue("Start_Ack", false)).then(flush).then(loss("expiry"))
    .expect(safe and not(s.live) and not(s.mkdir))
  run stale_receipt_run = confirmed.then(queue("Start_Ack", false)).then(flush).then(receive(2))
    .expect(safe and last.result == "Refused" and not(s.mkdir))
  run offer_run = init.then(publish(1)).then(publish(2)).then(invalidate(1)).expect(s.offer == 2)
    .then(take(2)).then(take(2)).expect(last.result == "Refused").then(review(A, "Instance"))
    .then(launch(1, "Instance")).expect(last.result == "Refused").then(launch(2, "Instance"))
    .then(spawn).then(stop(1)).expect(last.result == "Stale").then(stop(2)).expect(safe and last.result == "Requested")
  run full_run = taken.then(peer("Full")).then(review(B, "Concurrent")).then(launch(1, "Concurrent"))
    .expect(safe and last.result == "Busy" and s.phase == "Idle" and s.child == "None" and s.lastTicket == 1)
    .then(launch(1, "Concurrent")).expect(safe and last.result == "Refused")
  run peer_ack_run = taken.then(peer("AckPending")).then(review(B, "Concurrent")).then(launch(1, "Concurrent"))
    .expect(safe and last.result == "Pending" and s.phase == "Enqueued")
    .then(spawn).expect(safe and last.result == "Busy" and s.phase == "Rejected" and s.generation == 0)
  run generation_run = taken.then(boundary).then(review(A, "Instance")).then(launch(1, "Instance"))
    .expect(safe and last.result == "Pending" and s.phase == "Enqueued" and s.generation == MAX)
    .then(spawn).expect(safe and last.result == "Indeterminate" and s.blocked and s.status == "Indeterminate")
  run spawn_peer_before_generation_run = taken.then(boundary).then(peer("Blocked")).then(review(B, "Concurrent"))
    .then(launch(1, "Concurrent")).expect(safe and last.result == "Pending" and s.phase == "Enqueued")
    .then(spawn).expect(safe and last.result == "Busy" and s.phase == "Rejected" and s.generation == MAX)
  run spawn_peer_mode_run = taken.then(peer("Confirmed")).then(review(A, "Instance"))
    .then(launch(1, "Instance")).expect(safe and last.result == "Pending" and s.phase == "Enqueued")
    .then(spawn).expect(safe and last.result == "Busy" and s.phase == "Rejected")
  run untargeted_block_run = taken.then(peer("UntargetedBlock")).then(review(B, "Concurrent"))
    .then(launch(1, "Concurrent")).expect(safe and last.result == "Indeterminate" and s.phase == "Idle"
      and s.child == "None" and s.durable == "Idle" and not(s.blocked))
  run serial_run = init.then(publish(SERIAL_MAX)).then(publish(SERIAL_MAX + 1))
    .expect(safe and s.offer == SERIAL_MAX and last.result == "Refused")
  run reload_run = taken.then(peer("Confirmed")).then(review(B, "Reload")).then(launch(1, "Reload"))
    .then(spawn).then(frame("Admitted", 1)).then(write("rename")).then(write("directorySync"))
    .then(issue("exact", false)).then(finish("Completed", 1)).then(exit("wait")).then(reconcile("settled")).then(retire)
    .expect(safe and not(s.reserved) and not(s.mkdir))
  run catalog_run = taken.then(review(A, "Catalog")).then(launch(1, "Catalog"))
    .then(spawn).then(frame("Admitted", 1)).then(write("rename")).then(write("directorySync"))
    .expect(safe and s.committed and s.durable == "Acknowledged" and s.ack == "None")
  run wrong_birth_run = confirmed.then(exit("orphan")).then(reconcile("wrongBirth")).expect(safe and s.blocked)
  run wrong_pin_run = confirmed.then(exit("orphan")).then(reconcile("wrongPin")).expect(safe and s.blocked)
  run damaged_run = confirmed.then(exit("orphan")).then(reconcile("damaged")).expect(safe and s.blocked)
  run busy_lifetime_run = confirmed.then(exit("orphan")).then(reconcile("busy"))
    .expect(safe and s.blocked and not(s.locked)).then(reconcile("absent")).then(retire)
    .expect(safe and s.abandoned and s.orphan)
  run rows_run = started.then(issue("rows", false)).expect(safe and s.issued == 0)
  run bytes_run = started.then(issue("bytes", false)).expect(safe and s.issued == 0)
  run route_run = started.then(issue("route", false)).expect(safe and s.issued == 0)
  run level_run = started.then(issue("level", false)).expect(safe and s.issued == 0)
  run grant_run = started.then(issue("grant", false)).expect(safe and s.issued == 0)
  run stamp_run = started.then(issue("stamp", false)).expect(safe and s.issued == 0)
  run consent_run = started.then(issue("consent", false)).expect(safe and s.issued == 0)
  action exactTake = physicalInit.then(publishSuccessor(1)).then(takeExact(1, 1)).then(allocateTicket)
  action exactEnqueue = exactTake.then(review(A, "Instance")).then(launch(1, "Instance"))
  action exactSpawn = exactEnqueue.then(spawn).then(enterKey)
  run physical_broken_prepare_run = exactSpawn.then(frame("Prepare", 1)).then(write("broken"))
    .expect(safe and s.disk == "Intent" and s.durable == "Intent" and s.ack == "None"
      and s.status == "Requested" and s.childResult == "None" and s.issued == 0)
    .then(observeChildFailure).expect(safe and s.status == "Requested" and s.childResult == "AdmissionInterrupted")
  action concurrentSpawn = exactTake.then(peer("Confirmed")).then(review(B, "Concurrent"))
    .then(launch(1, "Concurrent")).then(spawn)
  run physical_competitor_before_lock_run = concurrentSpawn.then(competingReserve)
    .expect(last.result == "Reserve").then(enterKey)
    .expect(safe and last.result == "Stale" and not(s.keyHeld) and s.durable == "Intent" and s.issued == 0)
  action lockedPrepare = enterKey.then(frame("Prepare", 1)).then(write("fileSync")).then(write("rename")).then(write("directorySync"))
    .then(beforeQueue("Prepared_Ack")).expect(safe and s.ack == "None")
    .then(queue("Prepared_Ack", false)).then(flush).then(receive(1))
  run physical_competitor_while_locked_run = concurrentSpawn.then(lockedPrepare).then(competingReserve)
    .expect(safe and last.result == "Blocked" and s.nextSession == 1)
    .then(reserve).then(competingReserve).expect(safe and last.result == "Stale" and s.nextSession == 2)
  run physical_finish_before_stop_run = concurrentSpawn.then(lockedPrepare).then(reserve)
    .then(frame("Reserved", 1)).then(write("fileSync")).then(write("rename")).then(write("directorySync")).then(beforeQueue("Start_Ack"))
    .then(queue("Start_Ack", false)).then(flush).expect(safe and s.committed and not(s.mkdir))
    .then(receive(1)).then(start("mkdir")).then(start("start")).then(issue("exact", false))
    .then(finish("Completed", 1)).then(stop(1)).expect(safe and last.result == "Requested" and s.winner == "Completed")
    .then(exit("wait")).then(reconcile("settled")).then(retire).then(stop(1)).expect(last.result == "Completed")
    .then(finish("Cancelled", 1)).then(finish("Cancelled", 1)).expect(dispatched and last.result == "Ignored")
    .then(stutter).expect(safe and not(dispatched) and last.result == "Ignored" and s.winner == "Completed")
  run physical_independent_ticket_run = physicalStart(0, 6).then(publishSuccessor(2))
    .then(takeExact(1, 1)).expect(last.result == "Refused").then(takeExact(1, 2)).then(allocateTicket)
    .then(review(B, "Concurrent")).then(peer("Full")).then(launch(7, "Concurrent"))
    .expect(safe and s.takenSerial == 1 and s.ticket == 7 and s.lastTicket == 7 and last.result == "Busy")
  run physical_serial_ceiling_run = physicalSerialInit.then(publishSuccessor(1))
    .then(publishSuccessor(2)).expect(safe and last.result == "Refused" and s.offer == SERIAL_MAX)
    .then(takeExact(SERIAL_MAX, 1)).then(allocateTicket)
    .expect(safe and s.takenSerial == SERIAL_MAX and s.ticket == 1)

  run physical_ack_queue_failure_run = concurrentSpawn.then(enterKey)
    .then(frame("Prepare", 1)).then(write("fileSync")).then(write("rename")).then(write("directorySync")).then(beforeQueue("Prepared_Ack"))
    .then(queueFailed).expect(safe and s.ack == "None" and s.durable == "Prepared"
      and s.status == "Requested" and s.childResult == "None" and not(s.reserved))
    .then(observeChildFailure).expect(safe and s.childResult == "AdmissionInterrupted")
  run physical_wait_escalation_run = exactSpawn.then(stop(1)).then(sampleRunningWait(999))
    .expect(safe and not(s.termSent) and not(s.killSent))
    .then(sampleRunningWait(1000)).expect(safe and last.result == "TERM")
    .then(sampleRunningWait(1899)).expect(safe and last.result == "None" and not(s.killSent))
    .then(sampleRunningWait(1900)).expect(safe and last.result == "KILL" and s.waited == "Running")
    .then(sampleRunningWait(1900)).expect(safe and last.result == "None")
    .then(exit("wait")).expect(safe and s.reaped and s.pid == 0)
  run physical_untargeted_ticket_run = exactTake.then(peer("UntargetedBlock")).then(review(B, "Concurrent"))
    .then(launch(1, "Concurrent")).expect(safe and last.result == "Indeterminate" and s.lastTicket == 1)
    .then(launch(1, "Concurrent")).expect(safe and last.result == "Refused" and s.pid == 0)
  run physical_stale_offer_run = physicalInit.then(publishSuccessor(1)).then(publishSuccessor(2))
    .then(invalidateExact(1, 1)).expect(safe and last.result == "Stale" and s.offer == 2)
    .then(takeExact(2, 2)).expect(safe and last.result == "Taken").then(allocateTicket)
    .expect(safe and s.takenSerial == 2 and s.ticket == 1)

}
