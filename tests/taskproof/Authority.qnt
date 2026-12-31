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
    claim: bool, registration: str, winner: int, cursor: int, durableStatus: str,
    accepted: List[str], receipt: int, reports: int, humanResult: int }
  type Host = { mode: str, closed: bool, uncertain: bool, expired: bool,
    signed: bool, queuedPending: bool, validPending: bool, a: Slot, b: Slot,
    entries: int, sinks: int, effect: int, restored: int, humanAuthority: bool, usedHuman: bool }
  var input: Input
  var db: Durable
  var host: Host
  var reply: Reply

  pure val predecessorRows = ["prefix0", "prefix1"]
  pure val handoverRows = ["handover"]
  pure val signedPrefix = predecessorRows.concat(handoverRows)
  pure val restoredSourceValue = 3
  pure val second = 1000000000
  pure val issued = 100 * second
  pure val ttl = 40 * second
  pure val approvalEnd = 130 * second
  pure val validWall = issued + 1
  pure val noReply: Reply = {disposition: "", refusal: "", decision: "", exitCode: 0, consumed: false}
  pure val in0: Input = {op: "init", mode: "", actor: 0, signature: false, approved: false,
    binding: "", wall: 0, finalWall: 0, elapsed: 0, ttl: 0, approvalEnd: 0, cut: "", stepName: "",
    compose: false, ordinal: 0, prefixVisits: 0, suffixVisits: 0, planLength: 0}
  pure val initial: Durable = {phase: "init", version: 2, fence: 1, generation: 1,
    release: false, reservation: false, sourceSpent: false, nonceSpent: false,
    claim: false, registration: "", winner: 0, cursor: 0, durableStatus: "",
    accepted: [], receipt: 0, reports: 0, humanResult: 0}
  pure def proposal(actor: int): Proposal =
    {store: 1, host: 1, sourceId: 1, answer: 1, manifest: 1, destination: actor,
      issuer: 1, instance: 1, ticket: actor, slot: actor - 1, generation: 2,
      commitment: actor, nonce: actor, lease: actor, suffix: ["next", "last"],
      prefixVisits: signedPrefix.length(), suffixVisits: 2}
  pure def slot(actor: int): Slot =
    {approval: false, token: false, frozen: proposal(actor), expiresAt: 0, leaseTtl: 0}
  pure def cleared(s: Slot): Slot = { ...s, approval: false, token: false, expiresAt: 0, leaseTtl: 0 }
  pure val emptyHost: Host = {mode: "", closed: false, uncertain: false, expired: false,
    signed: false, queuedPending: false, validPending: false, a: slot(1), b: slot(2),
    entries: 0, sinks: 0, effect: 0, restored: 0, humanAuthority: false, usedHuman: false}

  pure val substitutions = Set("store", "host", "source", "answer", "manifest", "destination",
    "issuer", "instance", "ticket", "slot", "generation", "commitment", "nonce", "lease",
    "suffix", "prefixVisits", "suffixVisits")
  pure def presented(p: Proposal, change: str): Proposal =
    if (change == "store") { ...p, store: 2 }
    else if (change == "host") { ...p, host: 2 }
    else if (change == "source") { ...p, sourceId: 2 }
    else if (change == "answer") { ...p, answer: 2 }
    else if (change == "manifest") { ...p, manifest: 2 }
    else if (change == "destination") { ...p, destination: 3 }
    else if (change == "issuer") { ...p, issuer: 2 }
    else if (change == "instance") { ...p, instance: 2 }
    else if (change == "ticket") { ...p, ticket: 3 }
    else if (change == "slot") { ...p, slot: 2 }
    else if (change == "generation") { ...p, generation: 3 }
    else if (change == "commitment") { ...p, commitment: 3 }
    else if (change == "nonce") { ...p, nonce: 3 }
    else if (change == "lease") { ...p, lease: 3 }
    else if (change == "suffix") { ...p, suffix: ["last", "next"] }
    else if (change == "prefixVisits") { ...p, prefixVisits: p.prefixVisits + 1 }
    else if (change == "suffixVisits") { ...p, suffixVisits: p.suffixVisits + 1 }
    else p
  pure def response(d: str): Reply = { ...noReply, disposition: d }
  pure def denied(r: str): Reply = { ...noReply, disposition: "Refused", refusal: r }
  pure def pureRefusal(r: str): Reply = { ...denied(r), decision: r }
  pure def which(h: Host, actor: int): Slot = if (actor == 1) h.a else h.b
  pure def setSlot(h: Host, actor: int, s: Slot): Host =
    if (actor == 1) { ...h, a: s } else { ...h, b: s }
  pure def wipe(h: Host): Host = { ...h, a: cleared(h.a), b: cleared(h.b) }
  pure def window(ttl: int): int = if (ttl < 30 * second) ttl else 30 * second
  pure def timeValid(at: int, elapsed: int, ttl: int, approvalEnd: int): bool =
    issued <= at and at < approvalEnd and elapsed >= 0 and elapsed < window(ttl)
  pure def fits(prefix: int, suffix: int): bool =
    prefix >= 2 and prefix < 8192 and suffix >= 1 and suffix <= 8192 - prefix
  pure def published(o: Durable): Durable =
    { ...o, phase: "suspended/waiting", version: 3, fence: 2, reports: 1, release: true,
      durableStatus: "Suspended"}
  pure def transferred(o: Durable, actor: int, prefix: int): Durable =
    { ...o, phase: "running", version: 5, fence: 3, generation: 2, registration: "queued",
      reservation: false, sourceSpent: true, nonceSpent: true, claim: true, winner: actor,
      durableStatus: "Running", cursor: prefix }
  pure def settled(o: Durable, accepted: List[str]): Durable =
    { ...o, phase: "succeeded", version: 6, fence: 4, registration: "settled",
      claim: false, durableStatus: "Completed", accepted: accepted, cursor: o.cursor + 1, receipt: 1 }
  pure def expired(s: Host, at: int): bool = s.expired or at >= 200 * second

  action init = all {input' = in0, db' = initial, host' = emptyHost, reply' = noReply}
  action apply(i: Input, o: Durable, h: Host, r: Reply): bool = all {input' = i, db' = o, host' = h, reply' = r}
  action configure(mode: str): bool = {
    val base = if (mode == "human") { ...initial, phase: "needsDecision", version: 3, fence: 2 }
      else if (mode == "budget") { ...initial, phase: "budget", version: 4, fence: 2 }
      else if (mode == "recovery") { ...initial, phase: "predecessor", durableStatus: "Running" }
      else { ...published(initial), phase: "scheduled", version: 4, reservation: true }
    val a = if (mode == "single") { ...emptyHost.a, frozen: { ...proposal(1), suffix: ["next"], suffixVisits: 1 } } else emptyHost.a
    val b = if (mode == "single") { ...emptyHost.b, frozen: { ...proposal(2), suffix: ["next"], suffixVisits: 1 } } else emptyHost.b
    all {host.mode == "", apply({ ...in0, op: "configure", mode: mode }, base,
      { ...emptyHost, a: a, b: b, mode: mode, signed: Set("transfer", "single", "gate").contains(mode) }, noReply)}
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
  action recover(signature: bool, wall: int): bool = {
    val allowed = host.queuedPending and host.validPending and signature and wall < approvalEnd
    all {host.mode == "recovery", apply({ ...in0, op: "recover", signature: signature, wall: wall },
      if (db.reports == 0 and allowed) published(db) else db,
      if (db.reports == 0 and allowed) { ...host, queuedPending: false, sinks: host.sinks + 1 } else host,
      if (db.reports == 1 and signature) { ...response("Observed"), exitCode: 5 }
      else if (db.reports == 0 and allowed) { ...response("Published"), exitCode: 5 }
      else denied("Pending_Refused"))}
  }
  action answer: bool = all {host.mode == "recovery" and db.phase == "suspended/waiting",
    apply({ ...in0, op: "answer" }, { ...db, phase: "scheduled", version: 4, reservation: true },
      host, response("Applied"))}
  action ordinaryStart: bool = all {db.phase == "scheduled" and host.mode != "human",
    apply({ ...in0, op: "ordinary_start" }, db, host, denied("Reservation_Pending"))}
  action prompt(actor: int, signature: bool, approval: bool, change: str, wall: int, elapsed: int, leaseTtl: int, expiry: int): bool = {
    val s = which(host, actor)
    val exact = presented(s.frozen, change) == s.frozen
    val allowed = host.signed and signature and approval and exact and not(host.closed) and
      not(host.uncertain) and db.reservation and timeValid(wall, elapsed, leaseTtl, expiry)
    all {Set("gate", "transfer", "single", "recovery").contains(host.mode) and db.phase == "scheduled" and not(s.approval),
      apply({ ...in0, op: "prompt", actor: actor, signature: signature, approved: approval, binding: change,
        wall: wall, elapsed: elapsed, ttl: leaseTtl, approvalEnd: expiry }, db,
        if (allowed) setSlot(host, actor, { ...s, approval: true, token: true, leaseTtl: leaseTtl, expiresAt: expiry }) else host,
        if (allowed) response("Approved") else denied("Approval"))}
  }
  action close: bool = all {Set("gate", "transfer", "single", "recovery").contains(host.mode) and not(host.closed),
    apply({ ...in0, op: "close" }, db, { ...wipe(host), closed: true }, response("Closed"))}
  action transferAt(actor: int, signature: bool, change: str, wall: int, finalWall: int,
      elapsed: int, leaseTtl: int, expiry: int, cut: str): bool = {
    val s = which(host, actor)
    val writerRefusal = if (host.uncertain) "Inspection_Required"
      else if (wall < issued or wall >= expiry) "Writer_Deadline"
      else if (not(signature and host.signed) or Set("store", "host", "source", "answer", "manifest", "lease").contains(change))
        "Writer_Unverified"
      else if (db.sourceSpent or db.nonceSpent) "Writer_Spent"
      else if (not(db.reservation)) "Reservation" else ""
    val reached = writerRefusal == "" and not(host.closed)
    val consume = reached and s.approval
    val gate = consume and s.token and leaseTtl == s.leaseTtl and expiry == s.expiresAt and
      timeValid(wall, elapsed, s.leaseTtl, s.expiresAt) and presented(s.frozen, change) == s.frozen
    val finalLive = finalWall >= wall and finalWall < s.expiresAt and finalWall < wall + leaseTtl
    val allowed = gate and finalLive
    val consumed = setSlot(host, actor, cleared(s))
    val moved = { ...consumed, restored: restoredSourceValue }
    all {Set("gate", "transfer", "single", "recovery").contains(host.mode) and db.version >= 4,
      apply({ ...in0, op: "transfer", actor: actor, binding: change, signature: signature,
        wall: wall, finalWall: finalWall, elapsed: elapsed, ttl: leaseTtl, approvalEnd: expiry, cut: cut },
        if (allowed and cut != "rollback" and cut != "unknown_empty") transferred(db, actor, s.frozen.prefixVisits) else db,
        if (not(allowed) or cut == "rollback") consumed
        else if (cut == "unknown_empty") { ...wipe(consumed), uncertain: true }
        else if (cut == "unknown") { ...wipe(moved), uncertain: true }
        else moved,
        if (writerRefusal != "") denied(writerRefusal)
        else if (not(gate)) { ...denied("Commit_Gate"), consumed: consume }
        else if (not(finalLive)) { ...denied("Final_Deadline"), decision: "None", consumed: true }
        else if (cut == "rollback") { ...response("Rolled_Back"), decision: "None", consumed: true }
        else if (cut == "unknown" or cut == "unknown_empty")
          { ...response("Unknown"), decision: "None", consumed: true }
        else { ...response("Committed"), decision: "None", consumed: true })}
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
  action deliver(actor: int): bool = {
    val allowed = db.winner == actor and not(host.expired) and not(host.uncertain)
    all {db.registration == "queued",
      apply({ ...in0, op: "deliver", actor: actor, wall: validWall },
        if (allowed) { ...db, registration: "delivered" } else db,
        host, if (allowed) response("Delivered") else denied("Lease_Lost"))}
  }
  action enter(actor: int, compose: bool, stepName: str): bool = {
    val allowed = db.registration == "delivered" and db.winner == actor and compose and stepName == "next"
      and not(host.expired) and not(host.uncertain) and host.entries == 0
    all {db.claim, apply({ ...in0, op: "enter", actor: actor, compose: compose, stepName: stepName, wall: validWall },
      db, if (allowed) { ...host, entries: 1 } else host,
      if (allowed) response("Entered") else denied("Entry"))}
  }
  action save(actor: int, compose: bool, ordinal: int, stepName: str, cut: str): bool = {
    val running = db.registration == "delivered" or db.registration == "publishing"
    val ordered = which(host, actor).frozen.suffix
    val nextOrdinal = db.accepted.length()
    val expected = if (nextOrdinal < ordered.length()) ordered.nth(nextOrdinal) else ""
    val allowed = running and not(host.expired) and not(host.uncertain) and actor == db.winner and
      host.entries == 1 and compose and ordinal == nextOrdinal and stepName == expected and expected != ""
    val first = nextOrdinal == 0
    val rows = db.accepted.append(stepName)
    val short = ordered.length() == 1
    val wrote = allowed and cut != "failed_report"
    val nextValue = if (not(wrote)) db
      else if (first and not(short)) { ...db, registration: "publishing", accepted: rows, cursor: db.cursor + 1 }
      else settled(db, rows)
    all {db.claim, not(short) or first,
      apply({ ...in0, op: "save", actor: actor, compose: compose, ordinal: ordinal, stepName: stepName,
        wall: validWall, cut: cut },
        nextValue,
        if (wrote) { ...host, effect: host.restored + 4,
          sinks: if ((short or not(first)) and cut == "commit") 1 else 0 } else host,
        if (not(allowed)) denied("Cursor") else if (cut == "failed_report") response("Rolled_Back")
        else if (first and not(short)) response("Saved_Running")
        else if (cut == "lost_reply") response("Unknown") else response("Committed"))}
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

  action pick = { nondet m = Set("recovery", "gate", "transfer", "single", "budget", "human").oneOf() configure(m) }
  action nominate(actor: int): bool = prompt(actor, true, true, "current", issued, 0, ttl, approvalEnd)
  action commit(actor: int, cut: str): bool = transfer(actor, true, "current", validWall, 1, ttl, approvalEnd, cut)
  action approvalCases = {
    nondet actor = Set(1, 2).oneOf()
    all {host.mode != "recovery", host.mode != "gate" or actor == 1,
      any {nominate(actor), prompt(actor, true, false, "current", issued, 0, ttl, approvalEnd),
        prompt(actor, false, true, "current", issued, 0, ttl, approvalEnd)}}
  }
  action transferCases = {
    nondet actor = Set(1, 2).oneOf()
    nondet cut = Set("commit", "rollback", "unknown", "unknown_empty").oneOf()
    all {host.mode != "gate" or (actor == 1 and (cut == "commit" or cut == "rollback")),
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
  action step = any {pick, suspend(true, "rollback"), suspend(false, "rollback"), suspend(true, "commit"),
    recover(true, validWall), recover(false, validWall), recover(true, approvalEnd), answer, ordinaryStart,
    approvalCases, transferCases, bindingCases, timeCases, bounds, close, expire, cursorCases,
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

  val safe = and {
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

  run recovery_run = init.then(configure("recovery")).then(suspend(true, "rollback"))
    .expect(db.reports == 0 and host.sinks == 0).then(recover(false, validWall)).expect(reply.disposition == "Refused")
    .then(recover(true, approvalEnd)).expect(reply.disposition == "Refused")
    .then(recover(true, validWall)).expect(not(noRecovery) and host.sinks == 1)
    .then(recover(true, validWall)).expect(reply.disposition == "Observed" and host.sinks == 1)
    .then(answer).then(ordinaryStart).expect(db.version == 4 and db.fence == 2 and reply.refusal == "Reservation_Pending" and safe)
    .then(prompt(1, true, false, "current", issued, 0, ttl, approvalEnd)).expect(not(host.a.token))
    .then(commit(1, "commit")).expect(db.reservation and reply.refusal == "Commit_Gate" and safe)
  run invalid_pending_run = init.then(configure("recovery")).then(suspend(false, "rollback"))
    .then(recover(true, validWall)).expect(db.reports == 0 and reply.disposition == "Refused" and safe)
  run gate_run = init.then(configure("gate")).then(nominate(1))
    .expect(host.a.approval)
    .then(transfer(1, true, "commitment", validWall, 1, ttl, approvalEnd, "commit")).expect(not(noGate) and safe)
    .then(commit(1, "commit")).expect(reply.refusal == "Commit_Gate" and db.reservation and safe)
  run bindings_run = init.then(configure("gate"))
    .then(nominate(1)).then(transfer(1, true, "store", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "host", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "source", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "answer", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "manifest", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "destination", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "issuer", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "instance", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "ticket", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "slot", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "generation", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "commitment", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "nonce", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "lease", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Writer_Unverified" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "suffix", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "prefixVisits", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
    .then(nominate(1)).then(transfer(1, true, "suffixVisits", validWall, 1, ttl, approvalEnd, "commit"))
    .expect(reply.refusal == "Commit_Gate" and db.reservation and not(host.a.token) and safe)
  run commit_time_run = init.then(configure("gate")).then(nominate(1))
    .then(transfer(1, true, "current", issued - 1, 0, ttl, approvalEnd, "commit")).expect(reply.refusal == "Writer_Deadline")
    .then(nominate(1)).then(transfer(1, true, "current", approvalEnd, 0, ttl, approvalEnd, "commit")).expect(reply.refusal == "Writer_Deadline")
    .then(nominate(1)).then(transfer(1, true, "current", issued, -1, ttl, approvalEnd, "commit")).expect(reply.consumed)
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
  run cursor_run = init.then(configure("transfer")).then(nominate(1)).then(commit(1, "commit"))
    .then(deliver(1)).then(enter(1, true, "prefix")).expect(host.entries == 0)
    .then(enter(1, false, "next")).expect(host.entries == 0)
    .then(enter(1, true, "next")).expect(host.entries == 1 and db.cursor == 3)
    .then(save(1, true, 0, "last", "commit")).expect(db.accepted == [])
    .then(save(2, true, 0, "next", "commit")).expect(db.accepted == [])
    .then(save(0, true, 0, "next", "commit")).expect(db.accepted == [])
    .then(save(1, false, 0, "next", "commit")).expect(db.accepted == [])
    .then(save(1, true, 0, "next", "commit")).expect(not(noCursor) and safe)
    .then(save(1, true, 0, "next", "commit")).expect(reply.refusal == "Cursor")
    .then(save(1, true, 1, "last", "failed_report")).expect(db.receipt == 0 and db.claim)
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
  run root_run = init.then(configure("human")).then(humanDecision("machine"))
    .expect(reply.refusal == "Rerun_Required").then(humanDecision("human"))
    .then(humanStart("attempt")).then(humanStart("session")).then(humanStart("evidence")).then(humanStart("toVersion"))
    .then(humanStart("generation")).then(humanStart("fence")).then(humanStart("unreconciled")).then(humanStart("not_latest"))
    .then(humanStart("not_applied")).expect(host.entries == 0 and db.version == 4 and safe)
    .then(humanStart("human")).then(humanStart("human")).expect(host.entries == 1 and db.version == 5 and safe)
    .then(humanFinish).then(reopen).expect(not(noRoot) and safe)
}
