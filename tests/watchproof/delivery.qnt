module delivery {
  import prefix.* from "./prefix"

  // engineSeq counts selected engine requests since Claim. Request IDs
  // also include the initial engine revision and Claim itself.
  type Slot = { index: int, key: Key, phase: str, owner: int, epoch: int,
    claim: int, token: int, binding: int, right: str, start: int, producer: int,
    collected: int, engineSeq: int, progress: int, heartbeat: int, session: str, fenced: bool,
    jobStop: bool, joined: bool }
  type Input = { op: str, slot: int, key: Key, now: int, owner: int, epoch: int,
    grant: int, binding: int, ordinal: int, seq: int, token: int, route: int,
    outcome: str, digest: str, lost: bool, cancelled: bool, missing: str,
    selectedAt: int, lane: str, clipped: bool, costUnits: int,
    terminalReceipt: bool, cleanupOK: bool, toolsRan: bool }
  type State = { lane: str, head: Head, source: str, slots: List[Slot], oldA: Slot, owner: int,
    grant: int, cursor: bool, receipt: int, provisional: str, stagedRev: int, stagedDigest: str, readCount: int, lostAck: bool, reopens: int,
    now: int, nextTick: int, delay: int, runEnd: int, stepEnd: int, clipped: bool,
    ordinal: int, pending: int, nudge: str, claim: int, delivered: int, due: int,
    mailbox: str, takes: Set[Key], launches: Set[Key], launchCount: int, takeCount: int, result: str, watermark: int,
    receipts: int, evidence: bool, cause: str, status: str, reason: str, effect: str,
    term: str, frozenRev: int, outstanding: Set[Key], suffix: Set[Key], units: int,
    remainingRun: int, remainingStep: int, nextMode: str }
  var s: State
  var inp: Input

  pure val checkMs = 1000
  pure val stallMs = 2000
  pure val graceMs = 2000
  pure val runMs = 20000
  pure val stepMs = 8000
  pure val maxMs = 18446744073709551615
  pure val limit = 6
  pure val cap = 1
  pure def low(a: int, b: int): int = if (a < b) a else b
  pure def left(now: int, end: int): int = if (now < end) end - now else 0
  pure def addMs(now: int, delay: int): int = now + low(delay, maxMs - now)
  pure def wakeDelay(x: State, now: int, due: int): int =
    low(left(now, x.runEnd), if (now < due) low(checkMs, due - now) else checkMs)
  pure def emptySlot(idx: int): Slot = { index: idx, key: noKey, phase: "empty", owner: 0,
    epoch: 0, claim: 0, token: 0, binding: 0, right: "none", start: 0, producer: 0,
    collected: 0, engineSeq: 0, progress: 0, heartbeat: 0, session: "Absent", fenced: false, jobStop: false, joined: false }
  pure def input(op: str, now: int): Input = { op: op, slot: -1, key: noKey, now: now,
    owner: 0, epoch: 0, grant: 0, binding: 0, ordinal: 0, seq: 0, token: 0, route: 0,
    outcome: "none", digest: "none", lost: false, cancelled: false, missing: "none",
    selectedAt: now, lane: "none", clipped: false, costUnits: 0,
    terminalReceipt: false, cleanupOK: false, toolsRan: false }
  pure val fresh: State = { lane: "none", head: emptyHead, source: "empty",
    slots: [emptySlot(0), emptySlot(1)], oldA: emptySlot(0), owner: 1, grant: 1, cursor: true, receipt: 0,
    provisional: "none", stagedRev: 0, stagedDigest: "none", readCount: 0, lostAck: false, reopens: 0, now: 0, nextTick: 0, delay: 0,
    runEnd: runMs, stepEnd: runMs, clipped: true, ordinal: 0, pending: 0, nudge: "None",
    claim: 0, delivered: 0, due: 0, mailbox: "Empty", takes: Set(), launches: Set(), launchCount: 0, takeCount: 0,
    result: "None", watermark: 0, receipts: 0, evidence: true, cause: "None",
    status: "Idle", reason: "None", effect: "None", term: "None", frozenRev: 0,
    outstanding: Set(), suffix: Set(), units: 0, remainingRun: runMs, remainingStep: runMs,
    nextMode: "None" }

  action init = all { s' = fresh, inp' = input("init", 0) }
  action publishStep(x: State, i: Input): bool = all { s' = x, inp' = i }
  pure def sample(x: State, now: int): State = { ...x, now: now,
    remainingRun: left(now, x.runEnd), remainingStep: left(now, x.stepEnd),
    status: "Idle", reason: "None", effect: "None" }
  pure def record(x: State, e: Row): State =
    { ...x, head: selectCandidate(x.head, e, "candidate", true), status: "Applied", reason: "None", effect: "None" }
  pure def putSlot(x: State, t: Slot): State = { ...x, slots: x.slots.replaceAt(t.index, t) }
  pure def bound(op: str, x: State, t: Slot, now: int): Input =
    { ...input(op, now), key: t.key, slot: t.index, owner: t.owner, epoch: t.epoch,
      grant: x.grant, binding: t.binding, token: t.token, ordinal: x.ordinal, route: 1 }
  pure def freezeWith(x: State, outcome: str, e: Row): State = {
    val q = record(x, e)
    { ...q, term: outcome, frozenRev: q.head.rev, effect: "None",
      mailbox: "Empty", provisional: "none",
      outstanding: x.slots.foldl(Set(), (a, t) =>
        if (t.right == "spent" and not(t.joined)) a.union(Set(t.key)) else a) }
  }
  pure def freeze(x: State, outcome: str): State =
    freezeWith(x, outcome, row("Stop", noKey, x.now))
  pure def lastSelected(h: Head): int =
    h.rows.foldl(0, (at, e) => if (e.sample > at) e.sample else at)
  pure def priorityRow(x: State, op: str, lost: bool): Row =
    row(op, noKey, if (lost) lastSelected(x.head) else x.now)
  pure def priority(x: State, now: int, lost: bool, cancelled: bool): str =
    if (cancelled) "Cancelled"
    else if (lost or now < lastSelected(x.head) or now >= x.runEnd) "Timeout"
    else "None"
  pure def expired(x: State, now: int): bool = now >= x.stepEnd
  pure def noAuthority(x: State, why: str): State =
    { ...x, status: "Refused", reason: why, effect: "None" }

  action configure(lane: str, clipped: bool): bool = all {
    s.lane == "none",
    publishStep({ ...s, lane: lane, clipped: clipped },
      { ...input("configure", 0), lane: lane, clipped: clipped })
  }

  action source(op: str, at: int): bool = {
    val e = if (op == "Reserve") reserveRow(sourceKey, at)
            else if (op == "Dispatch") dispatchRow(sourceKey, at, s.head.rev + 1)
            else row("Complete", sourceKey, at)
    val q = record(sample(s, at), e)
    all {
      s.lane != "none", s.term == "None",
      (op == "Reserve" and s.source == "empty") or
        (op == "Dispatch" and s.source == "reserved") or (op == "Complete" and s.source == "dispatched"),
      publishStep({ ...q, source: if (op == "Reserve") "reserved"
        else if (op == "Dispatch") "dispatched" else "done" },
        { ...input(op, at), key: sourceKey })
    }
  }

  action reserveAgent(idx: int, ordinal: int, at: int): bool = {
    val key = workerKey(ordinal, 1)
    val t = { ...emptySlot(idx), key: key, owner: s.owner, phase: "reserved" }
    all {
      s.term == "None", s.source == "done", s.slots[idx].phase == "empty", s.head.i == ordinal + 1,
      publishStep(putSlot(record(sample(s, at), reserveRow(key, at)), t),
        { ...input("Reserve", at), slot: idx, key: key })
    }
  }

  action dispatch(idx: int, at: int, grant: int): bool = {
    val t = s.slots[idx]
    val epoch = s.head.rev + 1
    val x = if (grant != s.grant or t.owner != s.owner or not(s.cursor))
      noAuthority(s, "Grant")
      else putSlot(record(sample(s, at), { ...dispatchRow(t.key, at, epoch), engineId: t.engineSeq + 2 }),
        { ...t, phase: "dispatched", epoch: epoch, claim: at })
    all {
      s.term == "None", t.phase == "reserved",
      publishStep(x, { ...bound("Dispatch", s, t, at), grant: grant })
    }
  }

  action launch(idx: int, at: int, mode: str): bool = {
    val t = s.slots[idx]
    val sameOwner = t.owner == s.owner and s.cursor and mode != "lost_owner"
    val published = mode == "receipt" or mode == "late"
    val valid = published and sameOwner and mode != "visitor" and t.epoch == s.head.rev
      and t.right == "none" and not(s.launches.contains(t.key))
    val q = sample(s, at)
    val x = if (valid) {
      val u = { ...t, right: "spent", token: t.epoch, binding: t.epoch }
      val v = putSlot(q, u)
      { ...v, receipt: t.epoch, launches: s.launches.union(Set(t.key)), launchCount: s.launchCount + 1, status: "Applied", effect: "Launch" }
    } else noAuthority(q, if (t.right == "spent") "Spent" else "Receipt")
    all {
      s.term == "None", t.phase == "dispatched",
      publishStep(x, { ...bound("Consume_Dispatch", s, t, at), outcome: mode })
    }
  }

  action start(idx: int, at: int): bool = {
    val t = s.slots[idx]
    val deadline = if (s.clipped) low(s.runEnd, addMs(t.claim, stepMs)) else s.runEnd
    val q = if (idx == 0) { ...s, stepEnd: deadline } else s
    val e = { ...startRow(t.key, at, t.epoch), engineId: t.engineSeq + 3 }
    val x = putSlot(record(sample(q, at), e),
      { ...t, phase: "started", start: at, engineSeq: t.engineSeq + 1, progress: at, heartbeat: at })
    all {
      s.term == "None", t.phase == "dispatched", t.right == "spent",
      publishStep(if (idx == 0) { ...x, nextTick: addMs(at, checkMs), delay: checkMs } else x,
        bound("Start", s, t, at))
    }
  }

  action rotate(idx: int, at: int): bool = {
    val t = s.slots[idx]
    val key = { ...t.key, attempt: t.key.attempt + 1 }
    val q = record(sample(s, at), row("Recover", key, at))
    all {
      s.term == "None", t.phase == "reserved", s.reopens == 0,
      publishStep(putSlot({ ...q, owner: s.owner + 1, grant: s.grant + 1, reopens: 1 },
        { ...t, key: key, owner: s.owner + 1, epoch: q.head.rev }), bound("Recover", s, t, at))
    }
  }

  action complete(idx: int, at: int): bool = {
    val t = s.slots[idx]
    val e = { ...row("Complete", t.key, at), epoch: t.epoch, engineId: t.engineSeq + 3,
      usageId: t.engineSeq + 4, route: 1, cost: "reported", units: idx }
    val x = record(sample(s, at), e)
    all {
      s.term == "None", t.phase == "started", idx != 0 or s.pending == 0,
      publishStep(putSlot({ ...x, units: s.units + idx, oldA: if (idx == 0) t else s.oldA },
        emptySlot(idx)), bound("Complete", s, t, at))
    }
  }

  pure def ingressDecision(t: Slot, i: Input): str =
    if (t.phase != "started" or i.owner != t.owner or i.epoch != t.epoch or i.token != t.token) "Inactive"
    else if (i.key != t.key) "Stale_Key"
    else if (i.binding != t.binding) "Stale_Generation"
    else if (i.seq != t.producer + 1) "Bad_Sequence"
    else if (i.op == "Heartbeat") "Liveness"
    else "Progress"

  action ingress(op: str, at: int, messageKind: str): bool = {
    val t = s.slots[0]
    val base = { ...bound(op, s, t, at), seq: t.producer + 1 }
    val i = if (messageKind == "old_stamp") { ...base, owner: s.oldA.owner, epoch: s.oldA.epoch,
      key: s.oldA.key, binding: s.oldA.binding, token: s.oldA.token }
      else if (messageKind == "old_key") { ...base, key: s.oldA.key }
      else if (messageKind == "old_generation") { ...base, binding: s.oldA.binding }
      else if (messageKind == "duplicate") { ...base, seq: t.producer }
      else if (messageKind == "gap" or messageKind == "collection_gap") { ...base, seq: t.producer + 2 }
      else base
    val verdict = ingressDecision(t, i)
    val q = sample(s, at)
    val x = if (messageKind == "collection_gap" and i.seq > t.collected + 1)
      freezeWith({ ...q, evidence: false }, "Ambiguous", row("Complete", t.key, at))
      else if (verdict == "Progress")
        putSlot({ ...q, status: verdict }, { ...t, producer: i.seq })
      else { ...q, status: verdict }
    all {
      s.term == "None", t.phase == "started", at >= s.now,
      publishStep(x, { ...i, missing: messageKind })
    }
  }

  // The binding notice selects a keyed heartbeat. It is outside the output
  // ring, so it moves the engine ID and liveness time without consuming a producer event.
  action openSession(at: int): bool = {
    val t = s.slots[0]
    val e = { ...row("Heartbeat", t.key, at), epoch: t.epoch, engineId: t.engineSeq + 3, route: 1, session: 1 }
    val q = putSlot(record(sample(s, at), e),
      { ...t, heartbeat: at, session: "Live_Conversational", engineSeq: t.engineSeq + 1 })
    val delay = wakeDelay(q, at, addMs(t.progress, stallMs))
    all {
      s.term == "None", t.phase == "started", not(t.fenced), t.session == "Absent",
      at >= s.now, at < s.runEnd, t.collected == t.producer,
      publishStep({ ...q, delay: delay, nextTick: addMs(at, delay) },
        { ...bound("Heartbeat", s, t, at), outcome: "session_open" })
    }
  }

  action collect(at: int): bool = {
    val t = s.slots[0]
    val e = { ...row("Progress", t.key, at), epoch: t.epoch, engineId: t.engineSeq + 3, route: 1,
      session: if (t.session == "Live_Conversational") 1 else 0 }
    val q = putSlot(record(sample(s, at), e),
      { ...t, collected: t.producer, engineSeq: t.engineSeq + 1, progress: at, heartbeat: at })
    all {
      s.term == "None", t.phase == "started", t.collected < t.producer, at > t.progress, at >= s.now,
      s.result == "None" or t.producer <= s.watermark,
      publishStep({ ...q, nudge: if (s.nudge == "None") "None" else "Answered",
        nextTick: addMs(at, checkMs), delay: checkMs }, { ...bound("Progress", s, t, at), seq: t.producer })
    }
  }

  pure def claimNudge(x: State, t: Slot): State = {
    val e = { ...row("Nudge", t.key, x.now), epoch: t.epoch, engineId: t.engineSeq + 3, route: 1, session: 1 }
    val q = putSlot(record(x, e), { ...t, engineSeq: t.engineSeq + 1 })
    val delay = wakeDelay(x, x.now, addMs(x.now, graceMs))
    { ...q, ordinal: 1, pending: 1, nudge: "Claimed", claim: x.now,
      due: low(addMs(x.now, graceMs), x.stepEnd), effect: "Send_Nudge",
      delay: delay, nextTick: addMs(x.now, delay), provisional: "none" }
  }
  pure def stopAttempt(x: State, t: Slot, mode: str): State = {
    val e = { ...row("Stop_Attempt", t.key, x.now), epoch: t.epoch, engineId: t.engineSeq + 3 }
    val q = putSlot(record(x, e), { ...t, phase: "stopping", fenced: true,
      jobStop: true, engineSeq: t.engineSeq + 1 })
    val delay = low(checkMs, x.runEnd - x.now)
    { ...q, nextMode: mode, effect: "Stop_Attempt", reason: "Stalled",
      delay: delay, nextTick: addMs(x.now, delay) }
  }
  pure def tick(x: State, t: Slot, i: Input): State = {
    val p = priority(x, i.now, i.lost, i.cancelled)
    val q = sample(x, i.now)
    val timer = if (x.nudge == "Delivered") addMs(x.delivered, graceMs) else addMs(t.progress, stallMs)
    val delay = wakeDelay(x, i.now, timer)
    if (p != "None")
      freezeWith(q, p, priorityRow(q, if (p == "Cancelled" or i.lost) "Stop" else "Poll", i.lost))
    else if (t.fenced or x.pending > 0 or i.now < x.nextTick or expired(x, i.now)) q
    else if (x.nudge == "Failed") stopAttempt(q, t, "Rerun")
    else if (i.now < timer) { ...q, delay: delay, nextTick: addMs(i.now, checkMs) }
    else if (x.nudge == "Delivered") stopAttempt(q, t, "Handover")
    else if (t.session == "Absent") stopAttempt(q, t, "Rerun")
    else if (x.ordinal > 0) stopAttempt(q, t, "Handover")
    else if (i.outcome == "Stage") { ...q, provisional: "candidate", stagedRev: x.head.rev + 1, stagedDigest: "previous", status: "Staged" }
    else claimNudge(q, t)
  }

  action poll(at: int, mode: str, lost: bool, cancelled: bool): bool = {
    val t = s.slots[0]
    val i = { ...bound("Tick", s, t, at), lost: lost, cancelled: cancelled, outcome: mode }
    all {
      s.term == "None", t.phase == "started", s.cursor,
      at >= s.now or s.lane == "Clock",
      publishStep(tick(s, t, i), i)
    }
  }

  action joinedTimeout(at: int): bool = {
    val t = s.slots[0]
    val e = { ...row("Complete", t.key, at), epoch: t.epoch, engineId: t.engineSeq + 3, route: 1, cost: "absent", usageId: t.engineSeq + 4 }
    val q = putSlot(sample(s, at), { ...t, joined: true })
    all {
      s.term == "None", t.phase == "started", s.pending == 0,
      expired(s, at), at < s.runEnd, at >= s.now,
      publishStep(freezeWith(q, "Timeout", e), { ...bound("Complete", s, t, at), outcome: "Timeout", terminalReceipt: true, cleanupOK: true })
    }
  }

  action selectNudge(at: int, digest: str, ack: bool): bool = {
    val t = s.slots[0]
    val q = sample(s, at)
    val selectedCandidate = selected(digest, s.cursor) and s.stagedRev == s.head.rev + 1
    val x = if (selectedCandidate) claimNudge(q, t) else q
    all {
      s.term == "None", s.provisional != "none", at >= s.now,
      publishStep({ ...x, cursor: ack and selectedCandidate, lostAck: not(ack), stagedDigest: digest,
        provisional: "none", effect: if (ack and selectedCandidate) "Send_Nudge" else "None",
        status: if (ack and selectedCandidate) "Applied" else "Unknown",
        reason: if (ack and selectedCandidate) "None" else "Unknown_Commit" },
        { ...bound("Select", s, t, at), digest: digest, outcome: if (ack) "ack" else "lost_ack" })
    }
  }

  action readHead(at: int, digest: str): bool = {
    val same = digest == s.stagedDigest and
      (if (digest == "candidate") s.head.rev == s.stagedRev else s.head.rev + 1 == s.stagedRev)
    all {
      s.readCount < 2, s.stagedRev > 0,
      publishStep({ ...sample(s, at), readCount: if (same) s.readCount + 1 else 0,
        status: if (same) "Observed" else "Unknown" },
        { ...input("Read_Head", at), digest: digest })
    }
  }

  action reopen(at: int, lost: bool, cancelled: bool): bool = {
    val ledger = { ...s.head, i: countKind(s.head, "Reserve"),
      n: countKind(s.head, "Nudge"), r: countKind(s.head, "Replace_Reserve") }
    val live = sample(s, at)
    val q = { ...live, head: ledger, cursor: true, lostAck: false, reopens: s.reopens + 1,
      provisional: "none", mailbox: "Empty", result: "None" }
    val p = priority(s, at, lost, cancelled)
    val x = if (s.term != "None") q
      else if (p != "None")
        freezeWith(q, p, priorityRow(q, if (p == "Cancelled" or lost) "Stop" else "Poll", lost))
      else if (s.slots.foldl(false, (b, t) => b or t.phase == "started" or t.phase == "dispatched"))
        freezeWith(q, "Ambiguous", row("Recover", noKey, at))
      else q
    all {
      s.reopens < 2, not(s.lostAck) or s.readCount == 2,
      publishStep({ ...x, status: "Reopened" },
        { ...input("Reopen", at), lost: lost, cancelled: cancelled,
          digest: if (s.pending > 0) "candidate" else "previous" })
    }
  }

  action publish(at: int, mode: str): bool = {
    val t = s.slots[0]
    val q = sample(s, at)
    val x = if (mode == "cancel") freeze(q, "Cancelled")
      else if (mode != "owner" or not(s.cursor) or t.owner != s.owner)
        noAuthority(q, "Owner")
      else if (at >= s.runEnd) freeze(q, "Timeout")
      else { ...q, mailbox: "Published", status: "Applied", effect: "Publish" }
    all {
      s.term == "None", s.pending == 1, s.mailbox == "Empty", s.effect == "Send_Nudge",
      publishStep(x, { ...bound("Publish", s, t, at), outcome: mode, cancelled: mode == "cancel" })
    }
  }

  action take(at: int, mode: str): bool = {
    val t = s.slots[0]
    val can = s.mailbox == "Published" and mode == "matching" and s.cursor and at < s.due
    val q = sample(s, at)
    all {
      s.term == "None", s.pending > 0, s.mailbox != "Empty", at >= s.now,
      publishStep(if (can) { ...q, mailbox: "Taken", takes: s.takes.union(Set(t.key)), takeCount: s.takeCount + 1,
        effect: "Take", status: "Applied" } else noAuthority(q, "Command"),
        { ...bound("Take", s, t, at), binding: if (mode == "matching") t.binding else 0 })
    }
  }

  action callback(at: int, outcome: str, matchField: str): bool = {
    val t = s.slots[0]
    val i = { ...bound("Callback", s, t, at), outcome: outcome,
      binding: if (matchField == "binding") 0 else t.binding,
      ordinal: if (matchField == "ordinal") 2 else s.ordinal, seq: t.producer }
    val q = sample(s, at)
    val x = if (s.mailbox == "Taken" and s.result == "None" and
        i.binding == t.binding and i.ordinal == s.pending)
      { ...q, result: outcome, watermark: i.seq, status: "Applied" }
      else noAuthority(q, "Callback")
    all { s.term == "None", at >= s.now, publishStep(x, i) }
  }

  action result(at: int, timeout: bool): bool = {
    val t = s.slots[0]
    val outcome = if (s.result != "None") s.result
      else if (s.mailbox == "Taken") "Unknown" else "Failed"
    val e = { ...row("Nudge_Result", t.key, at), epoch: t.epoch, engineId: t.engineSeq + 3, route: 1, session: 1 }
    val q = putSlot(record(sample(s, at), e), { ...t, engineSeq: t.engineSeq + 1,
      fenced: outcome == "Unknown", jobStop: outcome == "Unknown" })
    val delay = if (outcome == "Unknown" or s.nudge == "Answered") 1
      else wakeDelay(s, at, if (outcome == "Delivered") addMs(at, graceMs) else addMs(t.progress, stallMs))
    val x = { ...q, pending: 0, mailbox: "Empty", result: "None", receipts: s.receipts + 1,
      status: if (outcome == "Unknown") "Latched" else if (s.nudge == "Answered") "Superseded" else "Applied",
      nudge: if (s.nudge == "Answered") "Answered" else outcome,
      cause: if (outcome == "Unknown") "Uncertain" else "None",
      effect: if (outcome == "Unknown") "Stop_Attempt" else "None",
      delivered: if (outcome == "Delivered") at else 0,
      delay: delay, nextTick: addMs(at, delay) }
    all {
      s.term == "None", at >= s.now, s.pending > 0, s.mailbox != "Empty", t.collected == t.producer,
      (timeout and at >= s.due) or (not(timeout) and s.result != "None" and t.collected >= s.watermark),
      publishStep(x, { ...bound("Nudge_Result", s, t, at), outcome: if (timeout) "timeout" else outcome })
    }
  }

  pure val missingFacts = Set("exit", "join", "retire", "effects", "spent", "started",
    "ring", "evidence", "receipt", "token", "route", "owner", "grant", "epoch",
    "job_stop", "fence")

  pure def interruption(x: State, t: Slot, i: Input, frozen: bool): bool = and {
    i.missing != "exit", i.missing != "join", i.missing != "retire", i.missing != "effects",
    t.right == "spent", i.missing != "spent",
    t.start > 0, i.missing != "started", i.missing != "ring",
    x.evidence, i.missing != "evidence",
    x.pending == 0, x.ordinal == x.receipts, x.cause != "Uncertain", i.missing != "receipt",
    i.token == t.token, t.token != 0,
    i.route == 1, i.owner == x.owner, i.grant == x.grant, i.epoch == t.epoch,
    if (frozen) x.outstanding.contains(t.key) else
      t.phase == "stopping" and t.jobStop and t.fenced and i.missing != "job_stop" and i.missing != "fence",
  }

  pure def teardownInput(op: str, x: State, t: Slot, at: int, missing: str): Input = {
    ...bound(op, x, t, at),
    token: if (missing == "token") t.token + 1 else t.token,
    route: if (missing == "route") 2 else 1,
    owner: if (missing == "owner") 0 else t.owner,
    grant: if (missing == "grant") 0 else x.grant,
    epoch: if (missing == "epoch") t.epoch + 1 else t.epoch,
    missing: missing
  }

  action confirm(at: int, selectedAt: int, missing: str, tamper: str): bool = {
    val t = s.slots[0]
    val i = teardownInput("Stop_Confirmed", s, t, at, missing)
    val q = sample(s, selectedAt)
    val ok = interruption(s, t, i, false)
    val funded = debit(s.head, limit, cap, "Replace_Reserve", 1) == "Applied"
    val replacing = ok and not(expired(s, selectedAt)) and funded
    val kind = if (replacing) "Replace_Reserve" else "Watch_Meta"
    val e = { ...row(kind, t.key, selectedAt), epoch: t.epoch, route: 1,
      teardown: ok, engineId: t.engineSeq + 3, usageId: if (ok) t.engineSeq + 4 else 0,
      cost: if (ok) "absent" else "unknown" }
    val charged = e.kind == "Replace_Reserve" and tamper != "charge_stripped"
    val validDebit = charged == (e.kind == "Replace_Reserve")
    val closed = { ...row("Complete", t.key, selectedAt), epoch: t.epoch }
    val x = if (not(validDebit)) noAuthority(q, "Corrupt")
      else if (not(ok)) { ...record(q, e), status: "Denied", reason: "Teardown" }
      else if (expired(s, selectedAt))
        freezeWith(putSlot(record(q, e), { ...t, phase: "confirmed", joined: true }), "Timeout", closed)
      else if (not(funded))
        freeze(putSlot(record(q, e), { ...t, phase: "confirmed", joined: true }), "Step_Limit")
      else putSlot(record(q, e), { ...emptySlot(0), key: workerKey(t.key.item, t.key.attempt + 1),
        owner: s.owner, phase: "reserved", engineSeq: t.engineSeq + 3 })
    all {
      s.term == "None", t.phase == "stopping", s.status != "Denied", selectedAt >= at,
      publishStep(x, { ...i, selectedAt: selectedAt, outcome: tamper })
    }
  }

  action orphan(at: int): bool = all {
    s.term == "None", s.provisional == "candidate",
    publishStep({ ...noAuthority(sample(s, at), "Orphan"), provisional: "none" },
      { ...input("Select", at), digest: "unrelated" })
  }

  action suffix(at: int, mode: str): bool = {
    val t = s.slots[0]
    val i = teardownInput("Frozen_Usage", s, t, at, if (mode == "foreign") "route" else "none")
    val q = sample(s, at)
    val known = s.suffix.contains(t.key)
    val x = if (known or mode == "corrupt") noAuthority(q, "Corrupt")
      else if (not(interruption(s, t, i, true))) noAuthority(q, "Teardown")
      else { ...q, suffix: s.suffix.union(Set(t.key)), units: s.units + 7, status: "Accounted" }
    all {
      s.term != "None", s.outstanding.contains(t.key),
      publishStep(x, { ...i, outcome: mode, costUnits: 7 })
    }
  }

  pure def mappedOutcome(reason: str): str =
    if (reason == "Completed") "Success"
    else if (reason == "Cancelled") "Cancelled"
    else if (reason == "Timed_Out") "Timeout"
    else if (reason == "Provider_Refused") "Refused"
    else if (reason == "Failed") "Failed"
    else "Internal"

  action ordinary(at: int, reason: str, receipt: bool, tools: bool): bool = {
    val i = { ...bound("Map_Job", s, s.slots[0], at), outcome: reason,
      terminalReceipt: receipt, cleanupOK: true, toolsRan: tools }
    val effects = if (i.cleanupOK and i.terminalReceipt and not(i.toolsRan)) "None_Outstanding"
      else "Unknown"
    all {
      s.term == "None", s.slots[0].phase == "started",
      publishStep({ ...sample(s, at), status: mappedOutcome(i.outcome), reason: effects }, i)
    }
  }

  action idle = publishStep(s, input("Stutter", 0))
  pure def hasAuthority(x: State, t: Slot): bool =
    x.head.rows.foldl(false, (ok, e) => ok or
      (e.kind == "Dispatch" and e.key == t.key and e.epoch == t.epoch)) and t.owner == x.owner
  pure def historySum(h: Head): int = h.rows.foldl(0, (a, e) => a + e.units)
  pure def rowAuthorized(h: Head, e: Row): bool =
    countEpoch(h, "Dispatch", e.key, e.epoch) == 1
  def safe = and {
    account(s.head, limit, cap),
    s.pending == s.head.n - s.receipts, s.receipts == countKind(s.head, "Nudge_Result"),
    s.takeCount == s.takes.size(), s.takeCount <= s.head.n, s.head.n <= 1,
    s.launchCount == s.launches.size(),
    s.takes.forall(k => countKey(s.head, "Nudge", k) == 1),
    s.launches.forall(k => countKey(s.head, "Dispatch", k) == 1),
    s.receipt <= s.head.rev,
    s.slots.foldl(true, (ok, t) => ok and t.collected <= t.producer and t.progress <= t.heartbeat and
      (t.right != "spent" or (s.launches.contains(t.key) and hasAuthority(s, t))) and
      (t.start == 0 or countEpoch(s.head, "Start", t.key, t.epoch) == 1)),
    s.slots.foldl(true, (ok, t) => ok and
      ((t.session == "Live_Conversational") == (countEpoch(s.head, "Heartbeat", t.key, t.epoch) == 1))),
    s.head.rows.foldl(true, (ok, e) => ok and
      (e.kind != "Heartbeat" or (rowAuthorized(s.head, e) and e.route == 1 and e.session == 1)) and
      (e.kind != "Nudge" or priorHeartbeat(s.head, e)) and
      ((e.kind != "Start" and e.kind != "Nudge" and e.kind != "Nudge_Result") or rowAuthorized(s.head, e)) and
      (e.kind != "Replace_Reserve" or (e.teardown and e.usageId == e.engineId + 1))),
    (s.mailbox == "Published" or s.mailbox == "Taken") implies s.pending == 1 and s.head.n == 1,
    s.effect == "Take" implies s.term == "None" and s.cursor and s.pending == 1 and s.mailbox == "Taken",
    s.effect == "Launch" implies s.term == "None" and s.cursor and s.receipt == s.head.rev,
    s.term != "None" implies s.head.rev == s.frozenRev and s.effect == "None" and s.mailbox == "Empty",
    s.suffix.forall(k => s.outstanding.contains(k)), s.suffix.size() <= 1,
    s.units == historySum(s.head) + 7 * s.suffix.size(),
    s.cause == "Uncertain" implies s.slots[0].fenced and s.pending == 0 and s.head.r == 0,
    s.ordinal > 0 implies s.due == low(addMs(s.claim, graceMs), s.stepEnd),
    s.remainingRun == left(s.now, s.runEnd), s.remainingStep == left(s.now, s.stepEnd),
    s.slots[0].start > 0 implies s.nextTick >= s.slots[0].start,
  }

  def epoch = s.slots[0].key == workerKey(2, 1) and s.slots[0].producer == 0 and
    s.slots[0].collected == 0 and s.status == "Inactive" and inp.key == workerKey(0, 2) and
    inp.epoch == s.oldA.epoch and inp.epoch != s.slots[0].epoch
  def answer = s.takes.size() == 1 and s.nudge == "Answered" and s.status == "Superseded" and
    s.pending == 0 and s.receipts == 1 and s.head.n == 1
  def uncertain = s.nudge == "Answered" and s.status == "Latched" and s.cause == "Uncertain" and
    s.slots[0].fenced and s.effect == "Stop_Attempt" and s.pending == 0 and s.receipts == 1
  def selection = s.reopens == 2 and s.term == "Ambiguous" and s.head.n == 1 and
    not(s.lostAck) and s.readCount == 2 and s.takes.size() == 0 and s.effect == "None"
  def replacement = s.reopens == 1 and s.head.r == 1 and s.slots[0].key.serial == 2 and
    s.slots[0].key.attempt == 3 and s.slots[0].phase == "reserved" and s.slots[0].right == "none"
  def frozen = s.term == "Cancelled" and s.head.rev == s.frozenRev and s.suffix.size() == 1 and
    s.mailbox == "Empty" and s.takes.size() == 0 and s.units == 7

  def neverEpoch = not(epoch)
  def neverAnswer = not(answer)
  def neverUncertain = not(uncertain)
  def neverSelect = not(selection)
  def neverReplace = not(replacement)
  def neverFreeze = not(frozen)

  action configureCase = any {
    configure("Epoch", true), configure("Answer", true), configure("Uncertain", true),
    configure("Select", true), configure("Replace", true), configure("Freeze", true),
    configure("Clock", true), configure("Clock", false),
  }
  action sourceStep = any { source("Reserve", 1), source("Dispatch", 2), source("Complete", 3) }
  action firstStep = any {
    reserveAgent(0, 0, 4),
    all { s.head.i == 2, s.lane == "Epoch", rotate(0, 4) },
    all { s.head.i == 2, s.lane != "Epoch" or s.reopens == 1, dispatch(0, 5, s.grant) },
    all { s.head.i == 2, s.lane == "Epoch" and s.reopens == 1, dispatch(0, 5, 1) },
    all { s.head.i == 2, launch(0, 5, "receipt") },
    all { s.head.i == 2, s.lane == "Epoch", any {
      launch(0, 5, "visitor"), launch(0, 5, "orphan"), launch(0, 5, "failed_receipt"),
      launch(0, 5, "lost_owner"), launch(0, 5, "late"),
    } },
    all { s.head.i == 2, start(0, 6) },
  }
  action secondStep = any {
    all { s.lane == "Clock", openSession(6) },
    all { s.slots[0].phase == "started", reserveAgent(1, 1, 7) },
    all { s.head.i == 3, dispatch(1, 8, s.grant) },
    all { s.head.i == 3, launch(1, 8, "receipt") },
    all { s.head.i == 3, start(1, 9) },
  }

  action epochStep = all {
    s.lane == "Epoch", s.head.i >= 3,
    any {
      all { s.slots[1].phase == "started", complete(0, 10) },
      reserveAgent(0, 2, 11),
      all { s.head.i == 4, s.slots[0].key.item == 2, any {
        dispatch(0, 12, s.grant), launch(0, 12, "receipt"), start(0, 13),
        all { s.slots[0].producer == 0, any {
          ingress("Output", 14, "old_stamp"), ingress("Output", 14, "old_key"),
          ingress("Output", 14, "old_generation"), ingress("Output", 14, "duplicate"),
          ingress("Output", 14, "gap"), ingress("Output", 14, "collection_gap"),
          ingress("Output", 14, "current"),
        } },
        all { s.slots[0].producer == 1, collect(14) },
        all { s.slots[0].collected == 1, ingress("Heartbeat", 15, "current") },
        all { s.slots[0].collected == 1, openSession(15) },
      } },
    },
  }
  action deliveryStep = all {
    s.lane == "Answer" or s.lane == "Uncertain", s.head.i == 3,
    any {
      all { s.slots[1].phase == "started", openSession(10) },
      all { s.slots[1].phase == "started" and s.ordinal == 0 and s.slots[0].session == "Live_Conversational",
        poll(2006, "Nudge", false, false) },
      all { s.now == 2006, publish(2006, "owner") },
      all { s.now == 2006, take(2006, "matching") },
      all { s.now <= 2007, s.mailbox == "Taken", s.slots[0].producer == 0, ingress("Output", 2007, "current") },
      all { s.now <= 2007 and s.mailbox == "Taken", collect(2007) },
      all { s.now <= 2008 and s.mailbox == "Taken", any {
        callback(2008, "Delivered", "binding"), callback(2008, "Failed", "ordinal"),
        callback(2008, "Delivered", "matching"), callback(2008, "Failed", "matching"),
        callback(2008, "Unknown", "matching"),
      } },
      all { s.now <= 2008 and s.result != "None", result(2008, false) },
      all { s.now <= 4006, result(4006, true) },
      all { s.now <= 4007, result(4007, true) },
      all { s.receipts == 1 and s.now <= 2008, callback(2008, "Delivered", "matching") },
      all { s.mailbox == "Published", any { take(4005, "matching"), take(4006, "matching") } },
      all { s.pending == 1 and s.now <= 3006, poll(3006, "Nudge", false, false) },
      all { s.pending == 1 or s.receipts == 1, complete(1, s.now) },
      all { s.nudge == "Failed" and s.slots[0].phase == "started", poll(s.nextTick, "Nudge", false, false) },
      all { s.nudge == "Delivered" and s.slots[0].phase == "started", any {
        poll(addMs(s.delivered, graceMs) - 1, "Nudge", false, false),
        poll(addMs(s.delivered, graceMs), "Nudge", false, false),
        poll(addMs(s.delivered, graceMs) + 1, "Nudge", false, false),
      } },
    },
  }
  action selectionStep = all {
    s.lane == "Select", s.slots[1].phase == "started",
    any {
      openSession(10),
      all { s.ordinal == 0 and s.cursor and s.provisional == "none" and s.slots[0].session == "Live_Conversational",
        poll(2006, "Stage", false, false) },
      orphan(2006), selectNudge(2006, "candidate", false), selectNudge(2006, "previous", false),
      all { s.lostAck, any { readHead(2006, "candidate"), readHead(2006, "previous") } },
      all { not(s.cursor) or s.reopens == 1 or s.provisional == "candidate", reopen(2006, false, false) },
    },
  }
  action replacementStep = all {
    s.lane == "Replace", s.head.i == 3,
    any {
      all { s.now == 9, any {
        ordinary(10, "Completed", true, false), ordinary(10, "Cancelled", false, false),
        ordinary(10, "Cancelled", true, true),
      } },
      all { s.slots[1].phase == "started", complete(1, 10) },
      all { s.slots[1].phase == "empty", poll(2006, "Rerun", false, false) },
      confirm(2007, 2007, "none", "none"), confirm(8004, 8005, "none", "none"),
      confirm(2007, 2007, "none", "charge_stripped"),
      { nondet fact = missingFacts.oneOf() confirm(2007, 2007, fact, "none") },
      all { s.head.r == 1, any {
        rotate(0, 2008), dispatch(0, 2009, s.grant),
        all { s.slots[0].phase == "dispatched", reopen(2010, false, false) },
      } },
    },
  }
  action freezeStep = all {
    s.lane == "Freeze", s.head.i == 3, s.slots[0].phase == "started",
    any {
      all { s.slots[1].phase == "started", openSession(10) },
      all { s.slots[1].phase == "started" and s.ordinal == 0 and s.now <= 2006 and
        s.slots[0].session == "Live_Conversational", poll(2006, "Stage", false, false) },
      all { s.slots[1].phase == "started" and s.ordinal == 0 and s.now <= 2006 and
        s.slots[0].session == "Live_Conversational", poll(2006, "Nudge", false, false) },
      all { s.now <= 2006, poll(2006, "Nudge", false, true) },
      publish(2006, "cancel"), all { s.term == "None", poll(20000, "Nudge", false, false) },
      suffix(2007, "matching"), suffix(2007, "foreign"), suffix(2007, "corrupt"),
    },
  }

  // Sample one before, at, and one after each absolute deadline, or exercise
  // a regressed/lost reading. Separate lanes keep timer exploration bounded.
  pure val samples = Set(1005, 1006, 1007, 2005, 2006, 2007, 4005, 4006, 4007,
    7006, 8004, 8005, 8006, 19999, 20000, 20001)
  action clockStep = all {
    s.lane == "Clock", s.slots[0].phase == "started",
    any {
      { nondet at = samples.oneOf()
        all { s.now == 9, poll(at, "Nudge", false, false) } },
      all { s.now == 9, poll(8, "Nudge", false, false) },
      all { s.now == 9, poll(1006, "Nudge", true, false) },
      all { s.now == 9, poll(20000, "Nudge", true, true) },
      all { s.now == 9, openSession(1006) },
      all { s.now == 1006 and s.slots[0].heartbeat == 1006, poll(2006, "Nudge", false, false) },
      all { s.now == 8005 or s.now == 8006, joinedTimeout(s.now) },
    },
  }

  action step = any {
    configureCase, sourceStep, firstStep, secondStep,
    epochStep, deliveryStep, selectionStep, replacementStep, freezeStep, clockStep,
    all { s.lane != "none", idle },
  }

  action begin(lane: str, clipped: bool): bool = init.expect(safe)
    .then(configure(lane, clipped).expect(safe))
    .then(source("Reserve", 1).expect(safe)).then(source("Dispatch", 2).expect(safe))
    .then(source("Complete", 3).expect(safe))
  action aReserved = reserveAgent(0, 0, 4).expect(safe)
  action aStart = dispatch(0, 5, s.grant).expect(safe)
    .then(launch(0, 5, "receipt").expect(safe)).then(start(0, 6).expect(safe))
  action bStart = reserveAgent(1, 1, 7).expect(safe).then(dispatch(1, 8, s.grant).expect(safe))
    .then(launch(1, 8, "receipt").expect(safe)).then(start(1, 9).expect(safe))
  action both = aReserved.then(aStart).then(bStart)
  action bothLive = both.then(openSession(10)).expect(safe and s.head.rev == 10 and
    s.slots[0].progress == 6 and s.slots[0].producer == 0 and s.slots[0].collected == 0)
  action clockSeed = aReserved.then(aStart).then(openSession(6).expect(safe)).then(bStart)

  action reuse = begin("Epoch", true).then(aReserved).then(rotate(0, 4)).expect(safe and s.head.i == 2)
    .then(dispatch(0, 5, 1)).expect(safe and s.reason == "Grant")
    .then(aStart).then(bStart).then(complete(0, 10).expect(safe))
    .then(reserveAgent(0, 2, 11).expect(safe)).then(dispatch(0, 12, s.grant).expect(safe))
    .then(launch(0, 12, "receipt").expect(safe)).then(start(0, 13).expect(safe))

  run Epoch_run = reuse.then(ingress("Output", 14, "old_stamp")).expect(safe and epoch)
  run Epoch_ingress_run = reuse
    .then(ingress("Output", 14, "old_key")).expect(safe and s.status == "Stale_Key" and s.slots[0].producer == 0)
    .then(ingress("Output", 14, "old_generation")).expect(safe and s.status == "Stale_Generation" and s.slots[0].producer == 0)
    .then(ingress("Output", 14, "duplicate")).expect(safe and s.status == "Bad_Sequence" and s.slots[0].producer == 0)
    .then(ingress("Output", 14, "gap")).expect(safe and s.status == "Bad_Sequence" and s.slots[0].producer == 0)
    .then(ingress("Output", 14, "current")).expect(safe and s.status == "Progress" and s.slots[0].producer == 1)
    .then(collect(14)).expect(safe and s.slots[0].progress == 14 and s.slots[0].engineSeq == 2)
    .then(ingress("Heartbeat", 15, "current"))
    .expect(safe and s.status == "Liveness" and s.slots[0].producer == 1 and s.slots[0].collected == 1)
    .then(openSession(15))
    .expect(safe and s.slots[0].progress == 14 and s.slots[0].heartbeat == 15 and s.slots[0].collected == 1)
  run Epoch_collection_gap_run = reuse.then(ingress("Output", 14, "collection_gap"))
    .expect(safe and not(s.evidence) and s.term == "Ambiguous" and s.slots[0].collected == 0)
  run Epoch_dispatch_rights_run = begin("Epoch", true).then(aReserved).then(rotate(0, 4).expect(safe))
    .then(dispatch(0, 5, s.grant).expect(safe))
    .then(launch(0, 5, "visitor")).expect(safe and s.launches.size() == 0)
    .then(launch(0, 5, "orphan")).expect(safe and s.launches.size() == 0)
    .then(launch(0, 5, "failed_receipt")).expect(safe and s.launches.size() == 0)
    .then(launch(0, 5, "lost_owner")).expect(safe and s.launches.size() == 0)
    .then(launch(0, 5, "receipt")).expect(safe and s.effect == "Launch")
    .then(launch(0, 5, "late")).expect(safe and s.reason == "Spent" and s.launches.size() == 1)

  action nudge = poll(2006, "Nudge", false, false).expect(safe and s.head.n == 1 and s.effect == "Send_Nudge")
  action publishNudge = publish(2006, "owner").expect(safe and s.mailbox == "Published")
  action takeNudge = take(2006, "matching").expect(safe and s.effect == "Take")
  action output = ingress("Output", 2007, "current").expect(safe and s.status == "Progress")
  action progress = collect(2007).expect(safe and s.nudge == "Answered" and s.pending == 1)
  action reply(outcome: str): bool = callback(2008, outcome, "matching").expect(safe and s.watermark == 1)
  action answerStart = begin("Answer", true).then(bothLive).then(nudge).then(publishNudge).then(takeNudge)
  action uncertainStart = begin("Uncertain", true).then(bothLive).then(nudge).then(publishNudge)

  run Answer_run = answerStart.then(take(2006, "matching")).expect(safe and s.effect == "None")
    .then(output).then(complete(1, 2007)).expect(safe and s.pending == 1 and s.units == 1)
    .then(progress).then(reply("Delivered")).then(result(2008, false)).expect(safe and answer)
    .then(callback(2008, "Delivered", "matching")).expect(safe and s.receipts == 1 and s.status == "Refused")
  run Answer_result_first_run = answerStart.then(output).then(progress)
    .then(callback(2008, "Failed", "binding")).expect(safe and s.result == "None")
    .then(callback(2008, "Failed", "ordinal")).expect(safe and s.result == "None")
    .then(reply("Failed")).then(result(2008, false)).expect(safe and answer)
    .then(complete(1, 2008)).expect(safe and s.pending == 0 and s.units == 1)
  run Uncertain_run = uncertainStart.then(takeNudge).then(output).then(progress)
    .then(reply("Unknown")).then(result(2008, false)).expect(safe and uncertain)
  run Uncertain_timeout_after_take_run = uncertainStart.then(takeNudge).then(output).then(progress)
    .then(result(4006, true)).expect(safe and uncertain)
  run Uncertain_timeout_before_take_run = uncertainStart.then(result(4006, true))
    .expect(safe and s.nudge == "Failed" and s.takes.size() == 0)
    .then(poll(5006, "Nudge", false, false)).expect(safe and s.nextMode == "Rerun" and s.effect == "Stop_Attempt")
  action deliveredGrace = uncertainStart.then(takeNudge)
    .then(callback(2008, "Delivered", "matching").expect(safe)).then(result(2008, false))
    .expect(safe and s.delivered == 2008 and s.claim == 2006)
  run Uncertain_delivered_before_grace_run = deliveredGrace
    .then(poll(4007, "Nudge", false, false)).expect(safe and s.nextTick == 5007 and s.delay == 1)
  run Uncertain_delivered_grace_run = deliveredGrace
    .then(poll(4008, "Nudge", false, false)).expect(safe and s.nextMode == "Handover" and s.effect == "Stop_Attempt")
  run Uncertain_delivered_after_grace_run = deliveredGrace
    .then(poll(4009, "Nudge", false, false)).expect(safe and s.nextMode == "Handover" and s.effect == "Stop_Attempt")
  run Uncertain_pending_tick_run = uncertainStart.then(poll(3006, "Nudge", false, false))
    .expect(safe and s.pending == 1 and s.head.n == 1 and s.effect == "None" and s.nextTick == 3006)

  action staged = begin("Select", true).then(bothLive)
    .then(poll(2006, "Stage", false, false)).expect(safe and s.provisional == "candidate" and s.head.n == 0)
  action reopenTwice = reopen(2006, false, false).expect(safe and s.term == "Ambiguous")
    .then(reopen(2006, false, false).expect(safe))
  run Select_run = staged.then(selectNudge(2006, "candidate", false))
    .expect(safe and s.status == "Unknown" and s.reason == "Unknown_Commit" and not(s.cursor) and s.head.n == 1 and s.effect == "None")
    .then(readHead(2006, "candidate").expect(safe and s.status == "Observed"))
    .then(readHead(2006, "candidate").expect(safe and s.status == "Observed"))
    .then(reopenTwice).expect(safe and selection)
  run Select_predecessor_run = staged.then(selectNudge(2006, "previous", false))
    .expect(safe and s.status == "Unknown" and s.reason == "Unknown_Commit" and not(s.cursor) and s.head.n == 0)
    .then(readHead(2006, "previous").expect(safe and s.status == "Observed"))
    .then(readHead(2006, "previous").expect(safe and s.status == "Observed"))
    .then(reopenTwice).expect(safe and s.head.n == 0 and s.takes.size() == 0)
  run Select_before_append_run = staged.then(reopenTwice)
    .expect(safe and s.head.n == 0 and s.takes.size() == 0)
  run Select_orphan_run = staged.then(orphan(2006))
    .expect(safe and s.reason == "Orphan" and s.head.n == 0 and s.effect == "None")

  action stopping = begin("Replace", true).then(both).then(complete(1, 10).expect(safe)).then(poll(2006, "Rerun", false, false))
    .expect(safe and s.slots[0].fenced and s.slots[0].jobStop and s.nextMode == "Rerun")
  action replaced = stopping.then(confirm(2007, 2007, "none", "none"))
    .expect(safe and s.status == "Applied" and s.head.r == 1 and s.slots[0].key == workerKey(0, 2))
  run Replace_run = replaced.then(rotate(0, 2008)).expect(safe and replacement)
  run Replace_dispatch_crash_run = replaced.then(rotate(0, 2008).expect(safe))
    .then(dispatch(0, 2009, s.grant).expect(safe)).then(reopen(2010, false, false))
    .expect(safe and s.term == "Ambiguous" and s.head.r == 1 and not(s.launches.contains(workerKey(0, 3))))
  run Replace_uncharged_delta_run = stopping.then(confirm(2007, 2007, "none", "charge_stripped"))
    .expect(safe and s.reason == "Corrupt" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))
  run Replace_ordinary_mapping_run = begin("Replace", true).then(both)
    .then(ordinary(10, "Completed", true, false))
    .expect(safe and s.status == "Success" and s.reason == "None_Outstanding" and s.head.r == 0)
    .then(ordinary(10, "Cancelled", false, false))
    .expect(safe and s.status == "Cancelled" and s.reason == "Unknown" and s.head.r == 0)
    .then(ordinary(10, "Cancelled", true, true))
    .expect(safe and s.status == "Cancelled" and s.reason == "Unknown" and s.head.r == 0)

  action freezeStart = begin("Freeze", true).then(bothLive)
  run Freeze_run = freezeStart.then(poll(2006, "Nudge", false, true).expect(safe))
    .then(suffix(2007, "matching")).expect(safe and frozen)
    .then(suffix(2007, "matching")).expect(safe and s.reason == "Corrupt" and s.units == 7)
  run Freeze_after_debit_run = freezeStart.then(nudge).then(publish(2006, "cancel"))
    .expect(safe and s.term == "Cancelled" and s.head.n == 1 and s.takes.size() == 0)
    .then(suffix(2007, "matching")).expect(safe and s.reason == "Teardown" and s.suffix.size() == 0)
  run Freeze_before_selection_run = freezeStart.then(poll(2006, "Stage", false, false).expect(safe))
    .then(poll(2006, "Nudge", false, true))
    .expect(safe and s.term == "Cancelled" and s.head.n == 0 and s.effect == "None")
  run Freeze_expiry_run = freezeStart.then(poll(20000, "Nudge", false, false))
    .expect(safe and s.term == "Timeout" and s.remainingRun == 0)
  run Freeze_replace_expiry_run = stopping.then(confirm(8004, 8005, "none", "none"))
    .expect(safe and s.term == "Timeout" and countKind(s.head, "Watch_Meta") == 1 and
      countKind(s.head, "Replace_Reserve") == 0 and s.head.r == 0 and s.remainingStep == 0)
  run Freeze_suffix_wrong_route_run = freezeStart.then(poll(2006, "Nudge", false, true).expect(safe))
    .then(suffix(2007, "foreign")).expect(safe and s.reason == "Teardown" and s.suffix.size() == 0)

  run Replace_missing_exit_run = stopping.then(confirm(2007, 2007, "exit", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_join_run = stopping.then(confirm(2007, 2007, "join", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_retire_run = stopping.then(confirm(2007, 2007, "retire", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_effects_run = stopping.then(confirm(2007, 2007, "effects", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_spent_run = stopping.then(confirm(2007, 2007, "spent", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_started_run = stopping.then(confirm(2007, 2007, "started", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_ring_run = stopping.then(confirm(2007, 2007, "ring", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_evidence_run = stopping.then(confirm(2007, 2007, "evidence", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_receipt_run = stopping.then(confirm(2007, 2007, "receipt", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_token_run = stopping.then(confirm(2007, 2007, "token", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_route_run = stopping.then(confirm(2007, 2007, "route", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_owner_run = stopping.then(confirm(2007, 2007, "owner", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_grant_run = stopping.then(confirm(2007, 2007, "grant", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_epoch_run = stopping.then(confirm(2007, 2007, "epoch", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_job_stop_run = stopping.then(confirm(2007, 2007, "job_stop", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))

  run Replace_missing_fence_run = stopping.then(confirm(2007, 2007, "fence", "none"))
    .expect(safe and s.status == "Denied" and s.reason == "Teardown" and s.head.r == 0 and s.slots[0].key == workerKey(0, 1))


  action clippedClock = begin("Clock", true).then(clockSeed)
  action openClock = begin("Clock", false).then(clockSeed)
  action claimTimeout = uncertainStart
  action claimTaken = uncertainStart.then(takeNudge)
  run Clock_regression_run = clippedClock.then(poll(8, "Nudge", false, false))
    .expect(safe and s.term == "Timeout" and s.head.rows[s.head.rev - 1] == row("Poll", noKey, 8))
  run Clock_lost_run = clippedClock.then(poll(1006, "Nudge", true, false))
    .expect(safe and s.term == "Timeout" and s.head.rows[s.head.rev - 1] == row("Stop", noKey, 9))
  run Clock_cancel_expiry_run = clippedClock.then(poll(20000, "Nudge", true, true))
    .expect(safe and s.term == "Cancelled" and s.remainingRun == 0 and
      s.head.rows[s.head.rev - 1] == row("Stop", noKey, 9))
  run Clock_heartbeat_run = begin("Clock", true).then(both).then(openSession(1006))
    .expect(safe and s.status == "Applied" and s.slots[0].progress == 6 and s.slots[0].heartbeat == 1006)
    .then(nudge).expect(safe and s.claim == 2006)
  run Clock_delivery_clipped_run = clippedClock.then(poll(7006, "Nudge", false, false))
    .expect(safe and s.due == 8005 and s.remainingStep == 999 and s.claim == 7006)
  run Clock_delivery_unclipped_run = openClock.then(poll(7006, "Nudge", false, false))
    .expect(safe and s.due == 9006 and s.remainingStep == 12994 and s.claim == 7006)
  run Clock_check_before_run = clippedClock.then(poll(1005, "Nudge", false, false))
    .expect(safe and s.nextTick == 1006 and s.head.n == 0)
  run Clock_check_equal_run = clippedClock.then(poll(1006, "Nudge", false, false))
    .expect(safe and s.nextTick == 2006 and s.head.n == 0)
  run Clock_check_after_run = clippedClock.then(poll(1007, "Nudge", false, false))
    .expect(safe and s.nextTick == 2007 and s.delay == 999 and s.head.n == 0)
  run Clock_stall_before_run = clippedClock.then(poll(2005, "Nudge", false, false))
    .expect(safe and s.head.n == 0 and s.delay == 1)
  run Clock_stall_equal_run = clippedClock.then(poll(2006, "Nudge", false, false))
    .expect(safe and s.head.n == 1 and s.claim == 2006 and s.due == 4006)
  run Clock_stall_after_run = clippedClock.then(poll(2007, "Nudge", false, false))
    .expect(safe and s.head.n == 1 and s.claim == 2007 and s.due == 4007)
  run Clock_step_before_run = clippedClock.then(poll(8004, "Nudge", false, false))
    .expect(safe and s.term == "None" and s.remainingStep == 1 and s.due == 8005)
  run Clock_step_equal_run = clippedClock.then(poll(8005, "Nudge", false, false))
    .expect(safe and s.term == "None" and s.status == "Idle" and s.head.rev == 10 and s.remainingStep == 0)
    .then(joinedTimeout(s.now)).expect(safe and s.term == "Timeout" and s.head.rev == 11 and s.remainingStep == 0)
  run Clock_step_after_run = clippedClock.then(poll(8006, "Nudge", false, false))
    .expect(safe and s.term == "None" and s.status == "Idle" and s.head.rev == 10 and s.remainingStep == 0)
    .then(joinedTimeout(s.now)).expect(safe and s.term == "Timeout" and s.head.rev == 11 and s.remainingStep == 0)
  run Clock_run_before_run = openClock.then(poll(19999, "Nudge", false, false))
    .expect(safe and s.term == "None" and s.remainingRun == 1 and s.due == 20000)
  run Clock_run_equal_run = openClock.then(poll(20000, "Nudge", false, false))
    .expect(safe and s.term == "Timeout" and s.remainingRun == 0)
  run Clock_run_after_run = openClock.then(poll(20001, "Nudge", false, false))
    .expect(safe and s.term == "Timeout" and s.remainingRun == 0)
  run Clock_absent_session_run = begin("Clock", true).then(both)
    .then(poll(2006, "Nudge", false, false))
    .expect(safe and s.slots[0].session == "Absent" and s.head.n == 0 and
      s.nextMode == "Rerun" and s.effect == "Stop_Attempt")
  run Clock_claim_before_run = claimTimeout.then(take(4005, "matching"))
    .expect(safe and s.effect == "Take" and s.pending == 1)
  run Clock_claim_equal_run = claimTimeout.then(take(4006, "matching"))
    .expect(safe and s.effect == "None" and s.pending == 1)
    .then(result(4006, true)).expect(safe and s.nudge == "Failed")
  run Clock_claim_after_run = claimTaken.then(result(4007, true))
    .expect(safe and s.cause == "Uncertain" and s.pending == 0)
}
