module Authority {
  // These are opaque identities, not cryptographic computations. The source
  // verification result and explicit affirmative approval are separate inputs.
  type Proposal = { store: int, host: int, sourceId: int, answer: int, manifest: int,
    destination: int, issuer: int, instance: int, ticket: int, slot: int,
    generation: int, commitment: int, nonce: int, lease: int,
    suffix: List[str], prefixVisits: int, suffixVisits: int }
  type Input = { op: str, mode: str, actor: int, signature: bool, approved: bool,
    binding: str, wall: int, finalWall: int, elapsed: int, ttl: int, approvalEnd: int, cut: str,
    stepName: str, compose: bool, ordinal: int, prefixVisits: int, suffixVisits: int,
    planLength: int }
  type Reply = { disposition: str, refusal: str, decision: str, exitCode: int, consumed: bool }
  type Slot = { approval: bool, token: bool, frozen: Proposal, expiresAt: int, leaseTtl: int }
  type Durable = { phase: str, version: int, fence: int, generation: int,
    release: bool, reservation: bool, sourceSpent: bool, nonceSpent: bool,
    claim: bool, registration: str, rawRegistration: str, winner: int, cursor: int,
    cursorStep: str, destinationLease: str, registeredExpiry: int, durableStatus: str,
    accepted: List[str], receipt: int, reports: int, humanResult: int }
  type Host = { mode: str, closed: bool, uncertain: bool, expired: bool,
    signed: bool, queuedPending: bool, validPending: bool, a: Slot, b: Slot,
    entries: int, sinks: int, effect: int, restored: int, humanAuthority: bool, usedHuman: bool }
  // Compare the raw marker separately before checking equality of the
  // remaining durable image and the execution observations.
  type Before = { rawRegistration: str, sameDurable: bool, sameExceptRaw: bool, sameSinks: bool }
  var input: Input
  var db: Durable
  var host: Host
  var reply: Reply
  var before: Before

  pure val predecessorRows = ["prefix0", "prefix1"]
  pure val handoverRows = ["handover"]
  pure val signedPrefix = predecessorRows.concat(handoverRows)
  pure val restoredSourceValue = 3
  pure val second = 1000000000
  pure val issued = 100 * second
  pure val ttl = 40 * second
  pure val shortTtl = 10 * second
  pure val predecessorAdmission = 90 * second
  pure val predecessorExpiry = predecessorAdmission + ttl
  pure val approvalEnd = issued + 30 * second
  pure val validWall = issued + 1
  pure val noReply: Reply = {disposition: "", refusal: "", decision: "", exitCode: 0, consumed: false}
  pure val in0: Input = {op: "init", mode: "", actor: 0, signature: false, approved: false,
    binding: "", wall: 0, finalWall: 0, elapsed: 0, ttl: 0, approvalEnd: 0, cut: "", stepName: "",
    compose: false, ordinal: 0, prefixVisits: 0, suffixVisits: 0, planLength: 0}
  pure val initial: Durable = {phase: "init", version: 2, fence: 1, generation: 1,
    release: false, reservation: false, sourceSpent: false, nonceSpent: false,
    claim: false, registration: "", rawRegistration: "", winner: 0, cursor: 0,
    cursorStep: "", destinationLease: "", registeredExpiry: 0, durableStatus: "",
    accepted: [], receipt: 0, reports: 0, humanResult: 0}
  pure val noBefore: Before = {rawRegistration: "", sameDurable: false, sameExceptRaw: false, sameSinks: false}
  pure def proposal(actor: int, sourceGeneration: int): Proposal =
    {store: 1, host: 1, sourceId: 1, answer: 1, manifest: 1, destination: actor,
      issuer: 1, instance: 1, ticket: actor, slot: actor - 1, generation: sourceGeneration + 1,
      commitment: actor, nonce: actor, lease: actor, suffix: ["next", "last"],
      prefixVisits: signedPrefix.length(), suffixVisits: 2}
  pure def slot(actor: int): Slot =
    {approval: false, token: false, frozen: proposal(actor, initial.generation), expiresAt: 0, leaseTtl: 0}
  pure def cleared(s: Slot): Slot = { ...s, approval: false, token: false, expiresAt: 0, leaseTtl: 0 }
  pure val emptyHost: Host = {mode: "", closed: false, uncertain: false, expired: false,
    signed: false, queuedPending: false, validPending: false, a: slot(1), b: slot(2),
    entries: 0, sinks: 0, effect: 0, restored: 0, humanAuthority: false, usedHuman: false}

  pure val substitutions = Set("store", "host", "source", "answer", "manifest", "destination",
    "issuer", "instance", "ticket", "slot", "generation", "commitment", "nonce", "lease",
    "suffix", "prefixVisits", "suffixVisits")
  pure def presented(p: Proposal, change: str): Proposal =
    {
      store: if (change == "store") 2 else p.store,
      host: if (change == "host") 2 else p.host,
      sourceId: if (change == "source") 2 else p.sourceId,
      answer: if (change == "answer") 2 else p.answer,
      manifest: if (change == "manifest") 2 else p.manifest,
      destination: if (change == "destination") 3 else p.destination,
      issuer: if (change == "issuer") 2 else p.issuer,
      instance: if (change == "instance") 2 else p.instance,
      ticket: if (change == "ticket") 3 else p.ticket,
      slot: if (change == "slot") 2 else p.slot,
      generation: if (change == "generation") 3 else p.generation,
      commitment: if (change == "commitment") 3 else p.commitment,
      nonce: if (change == "nonce") 3 else p.nonce,
      lease: if (change == "lease") 3 else p.lease,
      suffix: if (change == "suffix") ["last", "next"] else p.suffix,
      prefixVisits: if (change == "prefixVisits") p.prefixVisits + 1 else p.prefixVisits,
      suffixVisits: if (change == "suffixVisits") p.suffixVisits + 1 else p.suffixVisits,
    }
  pure def response(d: str): Reply = { ...noReply, disposition: d }
  pure def denied(r: str): Reply = { ...noReply, disposition: "Refused", refusal: r }
  pure def pureRefusal(r: str): Reply = { ...denied(r), decision: r }
  pure def which(h: Host, actor: int): Slot = if (actor == 1) h.a else h.b
  pure def setSlot(h: Host, actor: int, s: Slot): Host =
    if (actor == 1) { ...h, a: s } else { ...h, b: s }
  pure def wipe(h: Host): Host = { ...h, a: cleared(h.a), b: cleared(h.b) }
  pure def window(ttl: int): int = if (ttl < 30 * second) ttl else 30 * second
  pure def registeredTtl(mode: str): int = if (mode == "short_lease") shortTtl else ttl
  pure def timeValid(at: int, elapsed: int, ttl: int, approvalEnd: int): bool =
    issued <= at and at < approvalEnd and elapsed >= 0 and elapsed < window(ttl)
  pure def fits(prefix: int, suffix: int): bool =
    prefix >= 2 and prefix < 8192 and suffix >= 1 and suffix <= 8192 - prefix
  pure def published(o: Durable): Durable =
    { ...o, phase: "suspended/waiting", version: 3, fence: 2, reports: 1, release: true,
      durableStatus: "Suspended"}
  pure def transferred(o: Durable, actor: int, frozen: Proposal, expiry: int): Durable = {
    val running = { ...o, phase: "running", version: 5, fence: 3, generation: frozen.generation,
      durableStatus: "Running" }
    val claimed = { ...running, reservation: false, sourceSpent: true, nonceSpent: true, claim: true, winner: actor }
    val registered = { ...claimed, registration: "queued", rawRegistration: "queued",
      destinationLease: "active", registeredExpiry: expiry }
    { ...registered, cursor: frozen.prefixVisits, cursorStep: "next" }
  }
  pure def settled(o: Durable, accepted: List[str]): Durable = {
    val completed = { ...o, phase: "succeeded", version: 6, fence: 4, durableStatus: "Completed" }
    val released = { ...completed, registration: "settled", rawRegistration: "settled",
      claim: false, destinationLease: "released" }
    { ...released, accepted: accepted, cursor: o.cursor + 1, cursorStep: "", receipt: 1 }
  }
  pure val successorModes = Set("gate", "transfer", "single", "recovery", "short_lease")

  action init = all {input' = in0, db' = initial, host' = emptyHost, reply' = noReply, before' = noBefore}
  action apply(i: Input, o: Durable, h: Host, r: Reply): bool = {
    val inspect = Set("recover", "confirm_stop", "reopen").contains(i.op) or
      (i.op == "save" and (i.cut == "failed_report" or r.disposition == "Refused")) or
      (i.op == "transfer" and Set("source_version", "source_generation_column", "source_generation_both").contains(i.binding)) or
      (i.op == "deliver" and i.binding == "owner_generation")
    all {input' = i, db' = o, host' = h, reply' = r,
      before' = if (inspect) {rawRegistration: db.rawRegistration, sameDurable: db == o,
        sameExceptRaw: { ...db, rawRegistration: o.rawRegistration } == o and h == host,
        sameSinks: h.sinks == host.sinks} else noBefore}
  }
  action configure(mode: str): bool = {
    val base = if (mode == "human") { ...initial, phase: "needsDecision", version: 3, fence: 2 }
      else if (mode == "budget") { ...initial, phase: "budget", version: 4, fence: 2 }
      else if (mode == "recovery") { ...initial, phase: "predecessor", durableStatus: "Running" }
      else { ...published(initial), phase: "scheduled", version: 4, reservation: true }
    val a = if (mode == "single") { ...emptyHost.a, frozen: { ...emptyHost.a.frozen, suffix: ["next"], suffixVisits: 1 } } else emptyHost.a
    val b = if (mode == "single") { ...emptyHost.b, frozen: { ...emptyHost.b.frozen, suffix: ["next"], suffixVisits: 1 } } else emptyHost.b
    all {host.mode == "", apply({ ...in0, op: "configure", mode: mode }, base,
      { ...emptyHost, a: a, b: b, mode: mode, signed: successorModes.contains(mode) and mode != "recovery" }, noReply)}
  }
  action suspend(signature: bool, cut: str): bool = {
    val allowed = db.phase == "predecessor" and not(host.queuedPending)
    all {allowed, apply({ ...in0, op: "suspend", signature: signature, cut: cut },
      if (signature and cut == "commit") published(db) else db,
      { ...host, queuedPending: cut == "rollback", validPending: signature, signed: signature,
        sinks: if (signature and cut == "commit") 1 else 0 },
      if (not(signature)) denied("Unverified")
      else if (cut == "rollback") response("Rolled_Back") else { ...response("Published"), exitCode: 5 })}
  }
  action recoverWith(signature: bool, wall: int, binding: str): bool = {
    // The one signed fixture binding denotes the exact predecessor packet.
    // The task projection must still match the waiting row for recovery.
    val authenticated = host.signed and signature
    val exactPacket = binding != "report_binding"
    val taskPayloadVersion = if (binding == "task_payload") db.version + 1 else db.version
    val observed = authenticated and exactPacket and taskPayloadVersion == db.version and
      db.reports == 1 and db.release and db.durableStatus == "Suspended"
      and db.phase == "suspended/waiting" and db.version == 3 and db.fence == 2
    val allowed = host.queuedPending and host.validPending and authenticated and exactPacket and db.phase == "predecessor"
      and taskPayloadVersion == db.version and predecessorAdmission <= wall and wall < predecessorExpiry
    all {host.mode == "recovery", apply({ ...in0, op: "recover", signature: signature, wall: wall, binding: binding },
      if (db.reports == 0 and allowed) published(db) else db,
      if (db.reports == 0 and allowed) { ...host, queuedPending: false, sinks: host.sinks + 1 } else host,
      if (observed) { ...response("Observed"), exitCode: 5 }
      else if (db.reports == 0 and allowed) { ...response("Published"), exitCode: 5 }
      else denied("Pending_Refused"))}
  }
  action recover(signature: bool, wall: int): bool = recoverWith(signature, wall, "")
  action answer: bool = all {host.mode == "recovery" and db.phase == "suspended/waiting",
    apply({ ...in0, op: "answer" }, { ...db, phase: "scheduled", version: 4, reservation: true },
      host, response("Applied"))}
  action ordinaryStart: bool = all {db.phase == "scheduled" and host.mode != "human",
    apply({ ...in0, op: "ordinary_start" }, db, host, denied("Reservation_Pending"))}
  pure def proposalInput(actor: int, signature: bool, change: str, wall: int,
      elapsed: int, leaseTtl: int, expiry: int): Input = {
    val presentedInput = { ...in0, actor: actor, signature: signature, binding: change }
    { ...presentedInput, wall: wall, elapsed: elapsed, ttl: leaseTtl, approvalEnd: expiry }
  }
  action prompt(actor: int, signature: bool, approval: bool, change: str, wall: int, elapsed: int, leaseTtl: int, expiry: int): bool = {
    val s = which(host, actor)
    val exact = presented(s.frozen, change) == s.frozen
    val allowed = host.signed and signature and approval and exact and not(host.closed) and
      not(host.uncertain) and db.reservation and timeValid(wall, elapsed, leaseTtl, expiry) and
      (host.mode != "short_lease" or leaseTtl == shortTtl)
    all {successorModes.contains(host.mode) and db.phase == "scheduled" and not(s.approval),
      apply({ ...proposalInput(actor, signature, change, wall, elapsed, leaseTtl, expiry),
        op: "prompt", approved: approval }, db,
        if (allowed) setSlot(host, actor, { ...s, approval: true, token: true, leaseTtl: leaseTtl, expiresAt: expiry }) else host,
        if (allowed) response("Approved") else denied("Approval"))}
  }
  action close: bool = all {successorModes.contains(host.mode) and not(host.closed),
    apply({ ...in0, op: "close" }, db, { ...wipe(host), closed: true }, response("Closed"))}
  pure def transferWriterRefusal(o: Durable, h: Host, signature: bool, change: str, wall: int, expiry: int): str = {
    // The writer rereads both persisted representations of the predecessor
    // generation. The frozen proposal is untouched by either fixture edit.
    val sourceColumn = if (Set("source_generation_column", "source_generation_both").contains(change)) 2 else 1
    val sourcePayload = if (change == "source_generation_both") 2 else 1
    if (h.uncertain) "Inspection_Required"
      else if (wall < issued or wall >= expiry) "Writer_Deadline"
      else if (not(signature and h.signed) or Set("store", "host", "source", "answer", "manifest", "lease").contains(change))
        "Writer_Unverified"
      else if (sourceColumn != 1 or sourcePayload != 1) "Writer_Unverified"
      else if (o.sourceSpent or o.nonceSpent) "Writer_Spent"
      else if (not(o.reservation)) "Reservation" else ""
  }
  pure def transferHost(consumed: Host, allowed: bool, cut: str): Host = {
    val moved = { ...consumed, restored: restoredSourceValue }
    if (not(allowed) or cut == "rollback") consumed
    else if (cut == "unknown_empty") { ...wipe(consumed), uncertain: true }
    else if (cut == "unknown") { ...wipe(moved), uncertain: true }
    else moved
  }
  pure def transferReply(writerRefusal: str, gate: bool, consume: bool, finalLive: bool, cut: str): Reply =
    if (writerRefusal != "") denied(writerRefusal)
    else if (not(gate)) { ...denied("Commit_Gate"), consumed: consume }
    else if (not(finalLive)) { ...denied("Final_Deadline"), decision: "None", consumed: true }
    else if (cut == "rollback") { ...response("Rolled_Back"), decision: "None", consumed: true }
    else if (cut == "unknown" or cut == "unknown_empty")
      { ...response("Unknown"), decision: "None", consumed: true }
    else { ...response("Committed"), decision: "None", consumed: true }
  action transferAt(actor: int, signature: bool, change: str, wall: int, finalWall: int,
      elapsed: int, leaseTtl: int, expiry: int, cut: str): bool = {
    val s = which(host, actor)
    val writerRefusal = transferWriterRefusal(db, host, signature, change, wall, expiry)
    val consume = writerRefusal == "" and not(host.closed) and s.approval
    val gate = and {
      consume, s.token, leaseTtl == s.leaseTtl, expiry == s.expiresAt,
      timeValid(wall, elapsed, s.leaseTtl, s.expiresAt),
      presented(s.frozen, change) == s.frozen, change != "source_version",
    }
    val destinationTtl = registeredTtl(host.mode)
    val finalLive = finalWall >= wall and finalWall < s.expiresAt and finalWall < wall + destinationTtl
    val allowed = gate and finalLive
    val consumed = setSlot(host, actor, cleared(s))
    all {successorModes.contains(host.mode) and db.version >= 4,
      apply({ ...proposalInput(actor, signature, change, wall, elapsed, leaseTtl, expiry),
        op: "transfer", finalWall: finalWall, cut: cut },
        if (allowed and cut != "rollback" and cut != "unknown_empty") transferred(db, actor, s.frozen, wall + destinationTtl) else db,
        transferHost(consumed, allowed, cut), transferReply(writerRefusal, gate, consume, finalLive, cut))}
  }
  action transfer(actor: int, signature: bool, change: str, wall: int, elapsed: int,
      leaseTtl: int, expiry: int, cut: str): bool =
    transferAt(actor, signature, change, wall, wall, elapsed, leaseTtl, expiry, cut)
  action decisionOnly(prefix: int, suffix: int): bool = all {host.mode == "budget",
    apply({ ...in0, op: "decide_successor", prefixVisits: prefix, suffixVisits: suffix }, db, host,
      if (fits(prefix, suffix)) { ...response("Admissible"), decision: "None" } else pureRefusal("Budget"))}
  action authorityDecision(sourceUnspent: bool, nonceUnspent: bool, verifiedGrant: bool): bool = all {host.mode == "budget",
    apply({ ...in0, op: "authority_decision", signature: verifiedGrant,
      prefixVisits: if (sourceUnspent) 1 else 0, suffixVisits: if (nonceUnspent) 1 else 0 }, db, host,
      if (not(sourceUnspent and nonceUnspent)) pureRefusal("Spent")
      else if (not(verifiedGrant)) pureRefusal("Grant")
      else { ...response("Admissible"), decision: "None" })}
  action planLength(n: int): bool = all {host.mode == "budget",
    apply({ ...in0, op: "validate_plan", planLength: n }, db, host,
      if (n >= 1 and n <= 256) response("Plan_Valid") else denied("Plan_Bound"))}
  action expire: bool = all {db.claim and not(host.expired),
    apply({ ...in0, op: "expire", wall: 200 * second }, db, { ...host, expired: true }, response("Expired"))}
  action deliverAt(actor: int, binding: str, wall: int): bool = {
    val ownerGeneration = if (binding == "owner_generation") 3 else db.generation
    val allowed = db.winner == actor and ownerGeneration == db.generation and
      wall < db.registeredExpiry and not(host.expired) and not(host.uncertain)
    all {db.rawRegistration == "queued",
      apply({ ...in0, op: "deliver", actor: actor, wall: wall, binding: binding },
        if (allowed) { ...db, registration: "delivered", rawRegistration: "delivered",
          registeredExpiry: wall + registeredTtl(host.mode) } else db,
        host, if (allowed) response("Delivered") else denied("Lease_Lost"))}
  }
  action deliver(actor: int): bool = deliverAt(actor, "", validWall)
  action enter(actor: int, compose: bool, stepName: str): bool = {
    val allowed = db.rawRegistration == "delivered" and db.winner == actor and compose and stepName == "next"
      and not(host.expired) and not(host.uncertain) and host.entries == 0
    all {db.claim, apply({ ...in0, op: "enter", actor: actor, compose: compose, stepName: stepName, wall: validWall },
      db, if (allowed) { ...host, entries: 1 } else host,
      if (allowed) response("Entered") else denied("Entry"))}
  }
  action confirmStop(actor: int): bool = {
    val allowed = db.rawRegistration == "delivered" and db.winner == actor and not(host.expired or host.uncertain)
    all {db.claim and db.accepted == ["next"],
      apply({ ...in0, op: "confirm_stop", actor: actor, wall: validWall },
        if (allowed) { ...db, rawRegistration: "stopped" } else db,
        host, if (allowed) response("Stopped") else denied("Cursor"))}
  }
  pure def saveInput(actor: int, compose: bool, ordinal: int, stepName: str, cut: str): Input = {
    val stepInput = { ...in0, actor: actor, compose: compose, ordinal: ordinal, stepName: stepName }
    { ...stepInput, op: "save", wall: validWall, cut: cut }
  }
  pure def saveReply(allowed: bool, first: bool, short: bool, cut: str): Reply =
    if (not(allowed)) denied("Cursor")
    else if (cut == "failed_report") response("Rolled_Back")
    else if (first and not(short)) response("Saved_Running")
    else if (cut == "lost_reply") response("Unknown")
    else response("Committed")
  action save(actor: int, compose: bool, ordinal: int, stepName: str, cut: str): bool = {
    val ordered = which(host, actor).frozen.suffix
    val nextOrdinal = db.accepted.length()
    val finalStep = nextOrdinal == ordered.length() - 1
    val expected = if (nextOrdinal < ordered.length()) ordered.nth(nextOrdinal) else ""
    val running = db.rawRegistration == "delivered" or
      (finalStep and Set("stopped", "publishing").contains(db.rawRegistration))
    val allowed = and {
      running, not(host.expired), not(host.uncertain), actor == db.winner,
      host.entries == 1, compose, ordinal == nextOrdinal, stepName == expected, expected != "",
    }
    val first = nextOrdinal == 0
    val rows = db.accepted.append(stepName)
    val short = ordered.length() == 1
    val wrote = allowed and cut != "failed_report"
    // Final save from delivered confirms stop before beginning publication.
    // On a receipt rollback only the independently persisted marker remains.
    val nextValue = if (allowed and finalStep and cut == "failed_report") { ...db, rawRegistration: "publishing" }
      else if (not(wrote)) db
      else if (first and not(short)) { ...db, registration: "publishing", accepted: rows, cursor: db.cursor + 1, cursorStep: "last" }
      else settled(db, rows)
    all {db.claim, not(short) or first,
      apply(saveInput(actor, compose, ordinal, stepName, cut),
        nextValue,
        if (wrote) { ...host, effect: host.restored + 4,
          sinks: if ((short or not(first)) and cut == "commit") 1 else 0 } else host,
        saveReply(allowed, first, short, cut))}
  }
  action reopen: bool = all {host.mode != "" and (db.claim or db.receipt == 1 or host.uncertain or db.humanResult == 1),
    apply({ ...in0, op: "reopen" }, db, host,
      if (db.receipt == 1) response("Observed") else if (db.claim or host.uncertain) response("Inspection_Required")
      else response("Observed"))}
  action observe: bool = all {db.receipt == 1 or db.claim or host.uncertain,
    apply({ ...in0, op: "observe" }, db, host,
      if (db.receipt == 1) response("Observed") else denied("Unsettled"))}

  pure val rootSubstitutions = Set("attempt", "session", "evidence", "toVersion", "generation",
    "fence", "unreconciled", "not_latest", "not_applied", "machine", "successor")
  action humanDecision(binding: str): bool = {
    // The original human decision was issued against needsDecision 3/2.
    // Its expected version stays pinned across a completed rerun.
    val matchesVersion = db.version == 3
    val allowed = binding == "human" and matchesVersion
    all {host.mode == "human" and db.phase == "needsDecision",
      apply({ ...in0, op: "human_decision", binding: binding },
        if (allowed) { ...db, phase: "scheduled", version: db.version + 1 } else db,
        if (allowed) { ...host, humanAuthority: true } else host,
        if (not(matchesVersion)) denied("Version_Conflict")
        else if (allowed) response("Applied") else denied("Rerun_Required"))}
  }
  action humanStart(binding: str): bool = {
    val allowed = host.mode == "human" and host.humanAuthority and not(host.usedHuman) and
      db.phase == "scheduled" and binding == "human"
    all {host.mode != "" and host.mode != "budget",
      apply({ ...in0, op: "human_start", binding: binding }, if (allowed)
        { ...db, phase: "running", version: 5, fence: 3, generation: 2, durableStatus: "Running" } else db,
        if (allowed) { ...host, usedHuman: true, entries: 1 } else host,
        if (allowed) response("Admitted") else denied("Rerun_Required"))}
  }
  action humanFinish: bool = all {host.mode == "human" and host.usedHuman and db.phase == "running",
    apply({ ...in0, op: "human_finish" },
      { ...db, phase: "needsDecision", version: 6, fence: 4, durableStatus: "Completed", humanResult: 1 },
      host, response("Committed"))}
  action crossBoundary: bool = all {host.mode == "human",
    apply({ ...in0, op: "successor_with_human", binding: "human" }, db, host, pureRefusal("Grant"))}

  action pick = { nondet m = successorModes.union(Set("budget", "human")).oneOf() configure(m) }
  action nominate(actor: int): bool = prompt(actor, true, true, "current", issued, 0, ttl, approvalEnd)
  action commit(actor: int, cut: str): bool = transfer(actor, true, "current", validWall, 1, ttl, approvalEnd, cut)
  action approvalCases = {
    nondet actor = Set(1, 2).oneOf()
    all {host.mode != "recovery" and host.mode != "short_lease", host.mode != "gate" or actor == 1,
      any {nominate(actor), prompt(actor, true, false, "current", issued, 0, ttl, approvalEnd),
        prompt(actor, false, true, "current", issued, 0, ttl, approvalEnd)}}
  }
  action transferCases = {
    nondet actor = Set(1, 2).oneOf()
    nondet cut = Set("commit", "rollback", "unknown", "unknown_empty").oneOf()
    all {host.mode != "short_lease", host.mode != "gate" or (actor == 1 and (cut == "commit" or cut == "rollback")),
      host.mode != "recovery" or not(host.a.approval or host.b.approval),
      commit(actor, cut)}
  }
  action bindingCases = { nondet change = substitutions.oneOf()
    all {host.mode == "gate", db.phase == "scheduled",
      transfer(1, true, change, validWall, 1, ttl, approvalEnd, "commit")} }
  action timeCases = {
    nondet timeCase = Set("pre_issue", "issue", "last", "expiry", "negative", "elapsed_limit", "short_ttl").oneOf()
    val wall = if (timeCase == "pre_issue") issued - 1 else if (timeCase == "expiry") approvalEnd
      else if (timeCase == "last") approvalEnd - 1 else issued
    val elapsed = if (timeCase == "negative") -1 else if (timeCase == "elapsed_limit") 30 * second
      else if (timeCase == "short_ttl") 10 * second else if (timeCase == "last") 30 * second - 1 else 0
    val leaseTtl = if (timeCase == "short_ttl") 10 * second else ttl
    val expiry = issued + window(leaseTtl)
    all {host.mode == "gate", db.phase == "scheduled",
      any {prompt(1, true, true, "current", wall, elapsed, leaseTtl, expiry),
        transfer(1, true, "current", wall, elapsed, leaseTtl, expiry, "commit")}}
  }
  action bounds = any {decisionOnly(1, 1), decisionOnly(2, 0), decisionOnly(2, 1), decisionOnly(8191, 1),
    decisionOnly(8191, 2), decisionOnly(8192, 1), planLength(256), planLength(257),
    authorityDecision(false, true, false), authorityDecision(true, false, true), authorityDecision(true, true, false)}
  action humanCases = {
    nondet binding = rootSubstitutions.union(Set("human")).oneOf()
    any {humanDecision(binding), all {host.mode == "human", humanStart(binding)}}
  }
  action cursorCases = {
    nondet actor = Set(0, 1, 2).oneOf()
    all {host.mode == "transfer" or host.mode == "single",
      any {deliver(actor), enter(actor, true, "next"), enter(actor, true, "prefix"),
      enter(actor, false, "next"), save(actor, true, 0, "next", "commit"),
      save(actor, false, 0, "next", "commit"),
      save(actor, true, 0, "last", "commit"), save(actor, true, 1, "last", "commit"),
      save(actor, true, 1, "last", "failed_report"), save(actor, true, 1, "last", "lost_reply")}}
  }
  action sourceRereadCases = {
    nondet change = Set("source_version", "source_generation_column", "source_generation_both").oneOf()
    all {host.mode == "gate" and db.phase == "scheduled" and host.a.approval,
      transfer(1, true, change, validWall, 1, ttl, approvalEnd, "commit")}
  }
  action shortLeaseCases = {
    val end = issued + shortTtl
    all {host.mode == "short_lease", any {
      prompt(1, true, true, "current", issued, shortTtl, shortTtl, end),
      prompt(1, true, true, "current", issued, shortTtl - 1, shortTtl, end),
      transfer(1, true, "current", validWall, shortTtl, shortTtl, end, "commit"),
      transfer(1, true, "current", end - 1, shortTtl - 1, shortTtl, end, "commit"),
      deliverAt(1, "", end)
    }}
  }
  action step = any {pick, suspend(true, "rollback"), suspend(false, "rollback"), suspend(true, "commit"),
    recover(true, validWall), recover(false, validWall), recover(true, predecessorExpiry), answer, ordinaryStart,
    recover(true, predecessorExpiry - 1), recoverWith(true, validWall, "report_binding"), recoverWith(true, validWall, "task_payload"),
    approvalCases, transferCases, bindingCases, timeCases, bounds, close, expire, cursorCases,
    sourceRereadCases, shortLeaseCases,
    all {host.mode == "transfer", deliverAt(1, "owner_generation", validWall)},
    all {host.mode == "transfer", confirmStop(1)},
    all {host.mode == "recovery", prompt(1, true, false, "current", issued, 0, ttl, approvalEnd)},
    all {host.mode == "gate" and db.phase == "scheduled", transfer(1, false, "current", validWall, 1, ttl, approvalEnd, "commit")},
    all {host.mode == "gate" and db.phase == "scheduled",
      prompt(1, true, true, "current", issued, 0, 10 * second, issued + 10 * second)},
    all {host.mode == "gate" and db.phase == "scheduled",
      transferAt(1, true, "current", validWall, approvalEnd, 1, ttl, approvalEnd, "commit")},
    all {host.mode == "gate" and db.phase == "scheduled",
      transferAt(1, true, "current", validWall, issued, 1, ttl, approvalEnd, "commit")},
    reopen, observe, humanCases, humanFinish, crossBoundary, all {host.mode == "gate", humanStart("successor")}
  }

  // The old milestone is still projected from the exact physical marker
  // and the committed prefix. It carries no permission to publish.
  val legacyRegistration = if (db.accepted == ["next"] and db.receipt == 0 and
    Set("delivered", "stopped", "publishing").contains(db.rawRegistration)) "publishing" else db.rawRegistration
  val historicalSource = and {
    host.signed, db.reports == 1, db.release, db.phase == "scheduled",
    db.version == 4, db.fence == 2, db.reservation, not(db.sourceSpent),
  }
  val currentReport = and {
    input.signature, input.binding == "", host.signed, db.phase == "suspended/waiting",
    db.version == 3, db.fence == 2, db.reports == 1, db.release, db.durableStatus == "Suspended",
  }
  pure def frozenIdentities(p: Proposal, actor: int, count: int): bool = and {
    p.store == 1, p.host == 1, p.sourceId == 1, p.answer == 1, p.manifest == 1,
    p.destination == actor, p.issuer == 1, p.instance == 1, p.ticket == actor, p.slot == actor - 1,
    p.commitment == actor, p.nonce == actor, p.lease == actor,
    p.suffix == (if (count == 1) ["next"] else ["next", "last"]),
    p.prefixVisits == 3, p.suffixVisits == count, p.generation == 2,
  }
  val generationRefinement = and {
    host.a.approval implies frozenIdentities(host.a.frozen, 1, if (host.mode == "single") 1 else 2),
    host.b.approval implies frozenIdentities(host.b.frozen, 2, if (host.mode == "single") 1 else 2),
    db.sourceSpent implies db.generation == (if (db.winner == 1) host.a.frozen.generation else host.b.frozen.generation),
    (input.op == "transfer" and Set("source_generation_column", "source_generation_both").contains(input.binding)) implies
      before.sameDurable and reply.refusal == "Writer_Unverified" and not(reply.consumed) and db.reservation,
    (input.op == "transfer" and input.binding == "source_version") implies
      before.sameDurable and reply.refusal == "Commit_Gate" and reply.consumed and db.reservation,
    (input.op == "deliver" and input.binding == "owner_generation") implies
      before.sameDurable and db.rawRegistration == "queued" and reply.refusal == "Lease_Lost",
  }
  val prefixCut = and {
    db.phase == "running", db.durableStatus == "Running", db.accepted == ["next"],
    db.cursor == 4, db.cursorStep == "last", db.claim, db.destinationLease == "active", db.receipt == 0,
  }
  val approvalClocks = and {
    ((input.op == "prompt" and reply.disposition == "Approved") or
      (input.op == "transfer" and reply.decision == "None")) implies
      issued <= input.wall and input.wall < input.approvalEnd and
      input.elapsed >= 0 and input.elapsed < input.ttl and input.elapsed < 30 * second,
    (input.op == "transfer" and Set("Committed", "Unknown", "Rolled_Back").contains(reply.disposition)) implies
      input.finalWall >= input.wall and input.finalWall < input.approvalEnd and reply.consumed,
    (input.op == "transfer" and reply.refusal == "Final_Deadline") implies
      reply.consumed and db.reservation and not(db.claim or db.sourceSpent or db.nonceSpent),
  }

  val custodySafe = and {
    db.reports <= 1, db.receipt <= 1, host.entries <= 1, host.sinks <= 1,
    db.sourceSpent == db.nonceSpent, db.reservation implies not(db.sourceSpent),
    db.sourceSpent iff db.winner != 0, db.claim implies db.sourceSpent,
    host.a.approval == host.a.token, host.b.approval == host.b.token,
    host.closed implies not(host.a.approval or host.b.approval),
    host.uncertain implies not(host.a.approval or host.b.approval) and host.entries == 0,
    db.sourceSpent implies db.version == 5 + db.receipt and db.fence == 3 + db.receipt and db.generation == 2,
    db.claim implies db.version == 5 and db.registration != "settled" and db.receipt == 0,
    db.receipt == 1 implies db.phase == "succeeded" and not(db.claim) and host.entries == 1,
    db.accepted == [] or db.accepted == ["next"] or db.accepted == ["next", "last"],
    db.sourceSpent implies db.cursor == predecessorRows.length() + 1 + db.accepted.length(),
    db.registration == "publishing" implies db.accepted == ["next"] and db.durableStatus == "Running",
    db.sourceSpent implies host.restored == 3,
    db.accepted.length() > 0 implies host.effect == host.restored + 4 and host.entries == 1,
    db.accepted.length() == 2 implies db.receipt == 1,
    reply.disposition == "Saved_Running" implies db.receipt == 0 and db.durableStatus == "Running",
    (input.op == "transfer" and reply.disposition == "Rolled_Back") implies
      db.reservation and not(db.nonceSpent or db.sourceSpent or db.claim) and
      (if (input.actor == 1) not(host.a.token) else not(host.b.token)),
    (input.op == "save" and reply.disposition == "Unknown") implies db.receipt == 1 and host.sinks == 0,
    host.mode == "human" implies not(db.sourceSpent or db.claim) and db.receipt == 0,
    db.humanResult == 1 implies host.entries == 1 and db.version == 6 and db.fence == 4 and db.generation == 2,
  }
  val recoverySafe = and {
    (input.op == "recover" and reply.disposition == "Observed") implies
      currentReport and before.sameDurable and before.sameSinks and host.sinks == 1 and reply.exitCode == 5,
    (input.op == "recover" and currentReport and reply.disposition != "Published") implies reply.disposition == "Observed",
    (input.op == "recover" and reply.disposition == "Published") implies
      currentReport and input.wall >= predecessorAdmission and input.wall < predecessorExpiry and
      not(host.queuedPending) and host.sinks == 1 and not(before.sameSinks) and reply.exitCode == 5,
    (input.op == "recover" and not(currentReport)) implies reply == denied("Pending_Refused") and
      before.sameDurable and before.sameSinks,
    (historicalSource and input.op == "recover") implies db.release and host.entries == 0 and
      not(db.nonceSpent or db.claim) and before.sameDurable and before.sameSinks,
  }
  val publicationSafe = and {
    db.registration == legacyRegistration,
    db.rawRegistration == "queued" implies db.accepted == [] and db.claim,
    db.rawRegistration == "settled" iff db.receipt == 1,
    db.claim iff db.destinationLease == "active",
    db.receipt == 1 iff db.destinationLease == "released",
    db.registration == "publishing" implies prefixCut,
    (input.op == "save" and reply.disposition == "Saved_Running") implies
      prefixCut and db.rawRegistration == "delivered",
    (input.op == "confirm_stop" and reply.disposition == "Stopped") implies
      prefixCut and before.rawRegistration == "delivered" and db.rawRegistration == "stopped" and
      before.sameExceptRaw and before.sameSinks,
    (input.op == "save" and reply.disposition == "Rolled_Back") implies
      prefixCut and Set("delivered", "stopped", "publishing").contains(before.rawRegistration) and
      db.rawRegistration == "publishing" and before.sameExceptRaw and before.sameSinks,
    (input.op == "save" and reply.disposition == "Refused") implies before.sameDurable and before.sameSinks,
    input.op == "reopen" implies before.sameDurable and before.sameSinks,
  }
  val registeredLeaseSafe = and {
    (input.op == "transfer" and db.sourceSpent and Set("Committed", "Unknown").contains(reply.disposition)) implies
      db.registeredExpiry == input.wall + (if (host.mode == "short_lease") 10 else 40) * second,
    (input.op == "deliver" and reply.disposition == "Delivered") implies
      db.registeredExpiry == input.wall + (if (host.mode == "short_lease") 10 else 40) * second,
    input.op == "transfer" implies
      (if (input.actor == 1) not(host.a.token or host.a.approval) and host.a.expiresAt == 0 and host.a.leaseTtl == 0
       else not(host.b.token or host.b.approval) and host.b.expiresAt == 0 and host.b.leaseTtl == 0),
  }
  val safe = and {
    custodySafe, generationRefinement, approvalClocks, recoverySafe, publicationSafe, registeredLeaseSafe,
  }
  val noRecovery = not(input.op == "recover" and reply.disposition == "Published" and db.phase == "suspended/waiting"
    and db.version == 3 and db.fence == 2 and reply.exitCode == 5)
  val noGate = not(input.op == "transfer" and input.binding == "commitment" and
    reply.refusal == "Commit_Gate" and reply.consumed and db.reservation and not(host.a.token))
  val noTransfer = not(input.op == "transfer" and reply.disposition == "Committed" and db.claim and db.sourceSpent and db.nonceSpent)
  val noCursor = not(db.accepted == ["next"] and db.registration == "publishing" and db.cursor == 4 and db.receipt == 0)
  val noLostAck = not(input.op == "save" and reply.disposition == "Unknown" and db.receipt == 1 and host.sinks == 0)
  val noCross = not(input.op == "human_start" and input.binding == "successor" and
    (host.a.approval or host.b.approval) and host.entries == 0 and reply.disposition == "Refused")
  val noRoot = not(db.humanResult == 1 and db.phase == "needsDecision" and db.generation == 2 and host.entries == 1)
  val noStaleRefusal = not(input.op == "recover" and input.signature and input.wall == validWall and
    input.binding == "" and historicalSource and reply.refusal == "Pending_Refused" and reply.exitCode == 0)
  val noRawPrefix = not(input.op == "save" and reply.disposition == "Saved_Running" and
    prefixCut and db.rawRegistration == "delivered")
  val noPublicationCut = not(input.op == "save" and reply.disposition == "Rolled_Back" and
    prefixCut and before.rawRegistration == "stopped" and db.rawRegistration == "publishing")

  action recoveryObserved = init.then(configure("recovery")).then(suspend(true, "rollback"))
    .expect(db.reports == 0 and host.sinks == 0).then(recover(false, validWall)).expect(reply.disposition == "Refused")
    .then(recover(true, approvalEnd)).expect(reply.disposition == "Refused")
    .then(recover(true, validWall)).expect(not(noRecovery) and host.sinks == 1)
    .then(recover(true, validWall)).expect(reply.disposition == "Observed" and host.sinks == 1)
  run recovery_run = recoveryObserved
    .then(answer).then(ordinaryStart).expect(db.version == 4 and db.fence == 2 and reply.refusal == "Reservation_Pending" and safe)
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd)).expect(not(host.a.token))
    .then(commit(1, "commit")).expect(db.reservation and reply.refusal == "Commit_Gate" and safe)
  run invalid_pending_run = init.then(configure("recovery")).then(suspend(false, "rollback"))
    .then(recover(true, validWall)).expect(db.reports == 0 and reply.disposition == "Refused" and safe)
  run gate_run = init.then(configure("gate")).then(nominate(1))
    .expect(host.a.approval)
    .then(transfer(1, true, "commitment", validWall, 1, ttl, approvalEnd, "commit")).expect(not(noGate) and safe)
    .then(commit(1, "commit")).expect(reply.refusal == "Commit_Gate" and db.reservation and safe)
  action bindingsThroughSource = init.then(configure("gate"))
    .then(nominate(1)).then(transfer(1, true, "store", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(and {reply.refusal == "Writer_Unverified", db.reservation, not(host.a.token), safe,
      not(reply.consumed), input.binding == "store"})
    .then(nominate(1)).then(transfer(1, true, "host", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "source", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
  action bindingsThroughIssuer = bindingsThroughSource
    .then(nominate(1)).then(transfer(1, true, "answer", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "manifest", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "destination", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "issuer", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
  action bindingsThroughGeneration = bindingsThroughIssuer
    .then(nominate(1)).then(transfer(1, true, "instance", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "ticket", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "slot", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "generation", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
  action bindingsThroughSuffix = bindingsThroughGeneration
    .then(nominate(1)).then(transfer(1, true, "commitment", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(and {reply.refusal == "Commit_Gate", db.reservation, not(host.a.token), safe,
      reply.consumed, input.binding == "commitment"})
    .then(nominate(1)).then(transfer(1, true, "nonce", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "lease", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "suffix", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
  run bindings_run = bindingsThroughSuffix
    .then(nominate(1)).then(transfer(1, true, "prefixVisits", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "suffixVisits", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
  action commitTimeThroughNegativeElapsed = init.then(configure("gate")).then(nominate(1))
    .then(transfer(1, true, "current", issued - 1, 0, ttl, approvalEnd, "commit")).expect(reply.refusal == "Writer_Deadline")
    .then(nominate(1)).then(transfer(1, true, "current", approvalEnd, 0, ttl, approvalEnd, "commit")).expect(reply.refusal == "Writer_Deadline")
    .then(nominate(1)).then(transfer(1, true, "current", issued, -1, ttl, approvalEnd, "commit")).expect(reply.consumed)
  run commit_time_run = commitTimeThroughNegativeElapsed
    .then(prompt(1, true, true, "current", issued, 0, 10 * second, issued + 10 * second))
    .then(transfer(1, true, "current", validWall, 10 * second, 10 * second, issued + 10 * second, "commit"))
    .expect(reply.refusal == "Commit_Gate" and reply.consumed and db.reservation)
    .then(nominate(1)).then(transferAt(1, true, "current", validWall, approvalEnd, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Final_Deadline" and reply.decision == "None" and db.reservation)
    .then(nominate(1)).then(transferAt(1, true, "current", validWall, issued, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Final_Deadline" and db.reservation)
    .then(nominate(1)).then(transfer(1, true, "current", issued, 0, ttl, approvalEnd, "commit"))
    .expect(db.claim and safe)
  run commit_last_run = init.then(configure("gate")).then(nominate(1))
    .then(transfer(1, true, "current", approvalEnd - 1, 30 * second - 1, ttl, approvalEnd, "commit"))
    .expect(db.claim and safe)
  run pure_authority_run = init.then(configure("budget"))
    .then(authorityDecision(false, true, false)).expect(reply.decision == "Spent")
    .then(authorityDecision(true, false, true)).expect(reply.decision == "Spent")
    .then(authorityDecision(true, true, false)).expect(reply.decision == "Grant" and safe)
  run close_gate_run = init.then(configure("gate")).then(nominate(1)).then(close)
    .then(commit(1, "commit")).expect(reply.refusal == "Commit_Gate" and db.reservation and safe)
  run prompt_time_run = init.then(configure("gate"))
    .then(prompt(1, true, true, "current", issued - 1, 0, ttl, approvalEnd)).expect(not(host.a.approval))
    .then(prompt(1, true, true, "current", approvalEnd, 0, ttl, approvalEnd)).expect(not(host.a.approval))
    .then(prompt(1, true, true, "current", issued, -1, ttl, approvalEnd)).expect(not(host.a.approval))
    .then(prompt(1, true, true, "current", issued, 30 * second, ttl, approvalEnd)).expect(not(host.a.approval))
    .then(prompt(1, true, true, "current", issued, 10 * second, 10 * second, issued + 10 * second)).expect(not(host.a.approval))
    .then(prompt(1, true, true, "current", approvalEnd - 1, 30 * second - 1, ttl, approvalEnd)).expect(host.a.approval and safe)
  run elapsed_gate_run = init.then(configure("gate")).then(nominate(1))
    .then(transfer(1, true, "current", validWall, 30 * second, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and not(host.a.token))
    .then(commit(1, "commit")).expect(reply.refusal == "Commit_Gate" and db.reservation and safe)
    .then(nominate(1)).then(commit(1, "commit")).expect(not(noTransfer) and safe)
  run transfer_run = init.then(configure("transfer")).then(nominate(1)).then(nominate(2))
    .then(commit(1, "commit")).expect(not(noTransfer)).then(commit(2, "commit"))
    .expect(reply.refusal == "Writer_Spent" and reply.decision == "" and db.winner == 1 and safe)
    .then(close).then(reopen).expect(db.claim and db.registration == "queued" and safe)
  run transfer_reverse_run = init.then(configure("transfer")).then(nominate(1)).then(nominate(2))
    .then(commit(2, "commit")).then(commit(1, "commit"))
    .expect(db.winner == 2 and reply.refusal == "Writer_Spent" and reply.decision == "" and safe)
  run retry_run = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "rollback"))
    .expect(db.reservation and not(db.claim or host.a.token) and safe)
    .then(commit(1, "commit")).expect(reply.refusal == "Commit_Gate")
    .then(nominate(1)).then(commit(1, "commit")).expect(not(noTransfer) and safe)
  run uncertain_run = init.then(configure("transfer")).then(nominate(1)).then(nominate(2)).then(commit(1, "unknown"))
    .expect(db.claim and host.uncertain and reply.disposition == "Unknown")
    .then(deliver(1)).then(enter(1, true, "next")).then(expire).then(reopen)
    .expect(db.claim and db.registration == "queued" and host.entries == 0 and safe)
  run uncertain_empty_run = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "unknown_empty"))
    .then(nominate(2)).then(commit(2, "commit")).expect(host.uncertain and db.reservation and
      not(db.claim) and reply.refusal == "Inspection_Required" and safe)
  run bounds_run = init.then(configure("budget")).then(decisionOnly(1, 1)).expect(reply.decision == "Budget")
    .then(decisionOnly(2, 0)).expect(reply.decision == "Budget")
    .then(decisionOnly(8191, 1)).expect(reply.decision == "None")
    .then(decisionOnly(8191, 2)).expect(reply.decision == "Budget")
    .then(decisionOnly(8192, 1)).expect(reply.decision == "Budget")
    .then(planLength(256)).expect(reply.disposition == "Plan_Valid")
    .then(planLength(257)).expect(reply.refusal == "Plan_Bound" and safe)
  action cursorEntered = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "commit"))
    .then(deliver(1)).then(enter(1, true, "prefix")).expect(host.entries == 0)
    .then(enter(1, false, "next")).expect(host.entries == 0)
    .then(enter(1, true, "next")).expect(host.entries == 1 and db.cursor == 3)
  run cursor_run = cursorEntered
    .then(save(1, true, 0, "last", "commit")).expect(db.accepted == [])
    .then(save(2, true, 0, "next", "commit")).expect(db.accepted == [])
    .then(save(0, true, 0, "next", "commit")).expect(db.accepted == [])
    .then(save(1, false, 0, "next", "commit")).expect(db.accepted == [])
    .then(save(1, true, 0, "next", "commit")).expect(not(noCursor) and safe)
    .then(save(1, true, 0, "next", "commit")).expect(reply.refusal == "Cursor")
    .then(save(1, true, 1, "last", "failed_report"))
    .expect(and {db.receipt == 0, db.claim, db.rawRegistration == "publishing",
      before.rawRegistration == "delivered", before.sameExceptRaw, before.sameSinks})
    .then(save(1, true, 1, "last", "commit")).expect(db.accepted == ["next", "last"] and db.receipt == 1 and safe)
  run delivered_reopen_run = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "commit"))
    .then(deliver(1)).then(expire).then(reopen).then(enter(1, true, "next"))
    .expect(db.claim and db.registration == "delivered" and host.entries == 0 and safe)
  run publishing_reopen_run = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "commit"))
    .then(deliver(1)).then(enter(1, true, "next")).then(save(1, true, 0, "next", "commit"))
    .then(expire).then(reopen).then(save(1, true, 1, "last", "commit"))
    .expect(db.claim and db.registration == "publishing" and db.receipt == 0 and safe)
  run lost_ack_run = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "commit"))
    .then(deliver(1)).then(enter(1, true, "next")).then(save(1, true, 0, "next", "commit"))
    .then(save(1, true, 1, "last", "lost_reply")).expect(not(noLostAck) and safe)
    .then(observe).then(observe).expect(reply.disposition == "Observed" and host.sinks == 0 and db.receipt == 1 and safe)
  run live_sink_run = init.then(configure("single")).then(nominate(1)).then(commit(1, "commit"))
    .then(deliver(1)).then(enter(1, true, "next")).then(save(1, true, 0, "next", "commit"))
    .expect(db.receipt == 1 and db.accepted == ["next"] and host.effect == 7 and host.sinks == 1 and safe)
  run cross_run = init.then(configure("gate")).then(nominate(1)).then(humanStart("successor")).expect(not(noCross) and safe)
  run cross_reverse_run = init.then(configure("human")).then(humanDecision("human")).then(crossBoundary)
    .expect(reply.decision == "Grant" and host.entries == 0 and safe)
  // Minimized seed 12345 counterexample. Reapplying the old decision
  // must not rewind a completed rerun from version 6 to 4.
  run stale_decision_run = init.then(configure("human")).then(humanDecision("human"))
    .then(humanStart("human")).then(humanFinish).then(humanDecision("human"))
    .expect(reply.refusal == "Version_Conflict" and db.phase == "needsDecision" and
      db.version == 6 and db.fence == 4 and host.entries == 1 and db.humanResult == 1 and safe)
  action rootThroughGeneration = init.then(configure("human")).then(humanDecision("machine"))
    .expect(reply.refusal == "Rerun_Required").then(humanDecision("human"))
    .then(humanStart("attempt")).then(humanStart("session")).then(humanStart("evidence")).then(humanStart("toVersion"))
    .then(humanStart("generation"))
  run root_run = rootThroughGeneration.then(humanStart("fence")).then(humanStart("unreconciled")).then(humanStart("not_latest"))
    .then(humanStart("not_applied")).expect(host.entries == 0 and db.version == 4 and safe)
    .then(humanStart("human")).then(humanStart("human")).expect(host.entries == 1 and db.version == 5 and safe)
    .then(humanFinish).then(reopen).expect(not(noRoot) and safe)

  run stale_recovery_run = init.then(configure("recovery")).then(suspend(true, "commit"))
    .then(answer).then(recover(true, validWall))
    .expect(not(noStaleRefusal) and historicalSource and host.sinks == 1 and safe)

  action recoveryAcrossExpiry = init.then(configure("recovery"))
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(suspend(true, "rollback")).then(recover(true, predecessorExpiry))
    .expect(db.reports == 0 and reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, predecessorExpiry - 1)).expect(not(noRecovery) and safe)
    .then(recover(true, predecessorExpiry)).expect(reply.disposition == "Observed" and safe)
    .then(recover(true, predecessorExpiry + 1)).expect(reply.disposition == "Observed" and safe)
  action recoveryAfterAnswer = recoveryAcrossExpiry
    .then(recoverWith(true, validWall, "report_binding")).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recoverWith(true, validWall, "task_payload")).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(false, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(answer).then(recover(true, predecessorExpiry)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(false, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
  run recovery_boundary_run = recoveryAfterAnswer
    .then(ordinaryStart).expect(reply.refusal == "Reservation_Pending" and historicalSource and safe)
    .then(commit(1, "commit")).expect(reply.refusal == "Commit_Gate" and historicalSource and safe)
    .then(nominate(1)).expect(host.a.approval and historicalSource and safe)
    .then(close).then(recover(true, predecessorExpiry + 1))
    .expect(reply.refusal == "Pending_Refused" and historicalSource and not(host.a.token) and safe)

  run raw_prefix_run = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "commit"))
    .then(deliver(1)).then(enter(1, true, "next")).then(save(1, true, 0, "next", "commit"))
    .expect(not(noCursor) and not(noRawPrefix) and safe)
    .then(expire).then(reopen).then(save(1, true, 1, "last", "commit"))
    .expect(reply.refusal == "Cursor" and prefixCut and db.rawRegistration == "delivered" and safe)

  run publication_cut_run = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "commit"))
    .then(deliver(1)).then(enter(1, true, "next")).then(save(1, true, 0, "next", "commit"))
    .expect(not(noRawPrefix) and safe)
    .then(confirmStop(1)).expect(db.rawRegistration == "stopped" and safe)
    .then(save(1, true, 1, "last", "failed_report")).expect(not(noPublicationCut) and safe)
    .then(expire).then(reopen).then(save(1, true, 1, "last", "commit"))
    .expect(reply.refusal == "Cursor" and prefixCut and db.rawRegistration == "publishing" and safe)

  run publication_retry_run = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "commit"))
    .then(deliver(1)).then(enter(1, true, "next")).then(save(1, true, 0, "next", "commit"))
    .then(confirmStop(1)).then(save(1, true, 1, "last", "failed_report")).expect(not(noPublicationCut) and safe)
    .then(save(1, true, 1, "last", "commit"))
    .expect(db.accepted == ["next", "last"] and db.receipt == 1 and db.rawRegistration == "settled" and
      db.version == 6 and db.fence == 4 and db.cursor == 5 and host.sinks == 1 and not(db.claim) and safe)
    .then(reopen).expect(reply.disposition == "Observed" and db.receipt == 1 and host.sinks == 1 and safe)

  action generationRereadRefusals = init.then(configure("gate"))
    .then(nominate(1)).then(transfer(1, true, "source_version", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and safe)
    .then(nominate(1)).then(transfer(1, true, "source_generation_column", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and safe)
    .then(nominate(1)).then(transfer(1, true, "source_generation_both", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and safe)
  run generation_reread_run = generationRereadRefusals
    .then(nominate(1)).then(commit(1, "commit")).expect(not(noTransfer) and safe)
    .then(deliverAt(1, "owner_generation", validWall)).expect(reply.refusal == "Lease_Lost" and safe)
    .then(deliver(1)).expect(db.rawRegistration == "delivered" and db.generation == 2 and safe)

  run short_lease_run = init.then(configure("short_lease"))
    .then(prompt(1, true, true, "current", issued, shortTtl, shortTtl, issued + shortTtl))
    .expect(reply.refusal == "Approval" and safe)
    .then(prompt(1, true, true, "current", issued + shortTtl, 0, shortTtl, issued + shortTtl))
    .expect(reply.refusal == "Approval" and safe)
    .then(prompt(1, true, true, "current", issued, shortTtl - 1, shortTtl, issued + shortTtl))
    .expect(host.a.approval and safe)
    .then(transfer(1, true, "current", validWall, shortTtl, shortTtl, issued + shortTtl, "commit"))
    .expect(reply.refusal == "Commit_Gate" and reply.consumed and db.reservation and safe)
    .then(prompt(1, true, true, "current", issued + shortTtl - 1, shortTtl - 1, shortTtl, issued + shortTtl))
    .expect(host.a.expiresAt == issued + shortTtl and safe)
    .then(transfer(1, true, "current", issued + shortTtl - 1, shortTtl - 1, shortTtl, issued + shortTtl, "commit"))
    .expect(db.rawRegistration == "queued" and db.registeredExpiry == issued + 2 * shortTtl - 1 and safe)
    .then(deliverAt(1, "", issued + shortTtl))
    .expect(db.rawRegistration == "delivered" and db.registeredExpiry == issued + 2 * shortTtl and safe)

  // All 61 input rows of the archived seed 12345 run-113, in order.
  // Prefix actions keep the serialized then/expect trees shallow.
  action retainedThroughRow9 = init
    .then(configure("recovery"))
    .then(suspend(true, "commit"))
    .then(close)
    .then(recover(true, validWall)).expect(reply.disposition == "Observed" and safe)
    .then(answer)
    .then(commit(1, "rollback"))
    .then(commit(2, "rollback"))
    .then(recover(false, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(commit(2, "commit"))
  action retainedThroughRow18 = retainedThroughRow9
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(ordinaryStart)
    .then(recover(false, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd))
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd))
    .then(recover(false, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(commit(2, "commit"))
  action retainedThroughRow27 = retainedThroughRow18
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd))
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(commit(1, "rollback"))
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd))
    .then(ordinaryStart)
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(commit(2, "rollback"))
    .then(ordinaryStart)
    .then(recover(false, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
  action retainedThroughRow36 = retainedThroughRow27
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(commit(1, "unknown_empty"))
    .then(recover(true, predecessorExpiry)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, predecessorExpiry)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, predecessorExpiry)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(commit(2, "commit"))
    .then(ordinaryStart)
  action retainedThroughRow45 = retainedThroughRow36
    .then(commit(2, "commit"))
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd))
    .then(recover(false, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(commit(1, "unknown_empty"))
    .then(recover(true, predecessorExpiry)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, predecessorExpiry)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(commit(1, "unknown_empty"))
    .then(ordinaryStart)
  action retainedThroughRow54 = retainedThroughRow45
    .then(ordinaryStart)
    .then(ordinaryStart)
    .then(commit(2, "rollback"))
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(false, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(commit(1, "commit"))
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd))
    .then(recover(false, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
  run retained_run113_run = retainedThroughRow54
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd))
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd))
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, predecessorExpiry)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, validWall)).expect(reply.refusal == "Pending_Refused" and safe)
    .then(recover(true, predecessorExpiry)).expect(reply.refusal == "Pending_Refused" and safe)
    .expect(historicalSource and before.sameDurable and host.sinks == 1 and safe)
}
