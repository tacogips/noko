// One Plan_Apply intent (1), two exclusive successor candidates (2 and 3).
// Invariant: an authenticated claim can enter wire once. Neither review nor
// restart can enter it, and a pending, anchored or committed Unsent receipt
// excludes wire entry. Only a published child of the exact claim and
// settled independent audit can resolve Unknown; only verifiedNoEffect opens
// its successor slot. The broker head alone never constitutes a result.
module meta_reconcile {
  type Input = { op: str, intent: int, actor: int, variant: str, status: str, audit: int,
    issued: int, expires: int, now: int, frameBytes: int, auditBytes: int }
  type Report = { intent: int, phase: int, category: str, confirmed: int,
                  durable: bool, resolution: str, exit: int }
  type State = {
    consumed: bool, actionSlot: bool, claim: bool, exported: bool, running: bool,
    sends: int, wireObserved: bool, settled: bool, receipt: str, resolution: str,
    journalEvent: str, journalCut: int, journalBroken: bool,
    claimAnchor: bool, receiptAnchor: str, resolutionAnchor: str, anchorAudit: int,
    resolutionAudit: int, exactClaim: bool, exactPeer: bool,
    installed: str, installedAudit: int, conflict: bool, expired: bool,
    revoked: bool, reviewer: int, proposal: str, proposalAudit: int,
    proposalClaim: bool, proposalPeer: bool, lookups: int, decisionStatus: str, successors: Set[int],
    retryApprovals: Set[int], report: Report
  }
  var cur: State
  var inp: Input
  var sendsBefore: int
  var resolutionBefore: str
  var changedHead: bool

  pure val none = "none"
  pure val emptyReport = { intent: 0, phase: 0, category: "", confirmed: 0,
    durable: false, resolution: none, exit: -1 }
  pure val base: State = {
    consumed: false, actionSlot: false, claim: false, exported: false, running: false,
    sends: 0, wireObserved: false, settled: false, receipt: none, resolution: none,
    journalEvent: none, journalCut: 0, journalBroken: false,
    claimAnchor: false, receiptAnchor: none, resolutionAnchor: none, anchorAudit: 0,
    resolutionAudit: 0, exactClaim: false, exactPeer: false,
    installed: none, installedAudit: 0, conflict: false, expired: false,
    revoked: false, reviewer: 0, proposal: none, proposalAudit: 0,
    proposalClaim: false, proposalPeer: false, lookups: 0, decisionStatus: "invalid", successors: Set(),
    retryApprovals: Set(), report: emptyReport
  }
  pure def req(op: str): Input =
    { op: op, intent: 1, actor: 1, variant: "exact", status: "effect", audit: 1,
      issued: 100, expires: 200, now: 101, frameBytes: 256, auditBytes: 64 }
  pure def fault(op: str, conditionName: str): Input = {
    val a = { ...req(op), variant: conditionName }
    if (conditionName == "issuedZero") { ...a, issued: 0 }
    else if (conditionName == "issuedNow") { ...a, now: 100 }
    else if (conditionName == "future") { ...a, now: 99 }
    else if (conditionName == "expiresNow") { ...a, now: 200 }
    else if (conditionName == "lifetime300") { ...a, expires: 400 }
    else if (conditionName == "lifetime301") { ...a, expires: 401 }
    else if (conditionName == "frame0") { ...a, frameBytes: 0 }
    else if (conditionName == "frame8192") { ...a, frameBytes: 8192 }
    else if (conditionName == "frame8193") { ...a, frameBytes: 8193 }
    else if (conditionName == "auditMissing") { ...a, auditBytes: 0 }
    else if (conditionName == "auditLimit") { ...a, auditBytes: 1048576 }
    else if (conditionName == "auditOversize") { ...a, auditBytes: 1048577 }
    else a
  }
  pure def decision(op: str, status: str, audit: int): Input =
    { ...req(op), status: status, audit: audit }
  pure def finalProof(status: str): bool = status.in(Set("effect", "noEffect"))
  pure def reviewReport(category: str, phase: int, durable: bool, resolution: str, code: int): Report =
    { intent: 1, phase: phase, category: category,
      confirmed: if (category == "Complete") 1 else 0,
      durable: durable, resolution: resolution, exit: code }
  pure def unknown(s: State): Report =
    reviewReport("Unknown", if (s.actionSlot) 1 else 0, s.receipt == "Unknown" and
      s.receiptAnchor == "Unknown" and not(s.journalBroken), none, 4)
  pure def visible(s: State): Report =
    if (s.journalBroken or s.journalCut != 0 or s.receiptAnchor != s.receipt)
      reviewReport("Unknown", if (s.actionSlot) 1 else 0, false, none, 4)
    else if (s.resolution == "effect") reviewReport("Complete", 1, true, "verifiedEffect", 0)
    else if (s.resolution == "noEffect") reviewReport("Unsent", 1, true, "verifiedNoEffect", 0)
    else if (s.receipt == "Complete") reviewReport("Complete", 1, true, none, 0)
    else if (s.receipt.in(Set("Rejected", "Unsent"))) reviewReport(s.receipt, 1, true, none, 1)
    else if (s.receipt.in(Set("Pending", "Partial"))) reviewReport(s.receipt, 1, true, none, 4)
    else if (not(s.consumed)) reviewReport("Unsent", 0, false, none, 1)
    else unknown(s)

  // The written pending proposal remains inert before the first CAS. Once
  // named by the broker only this proposal can complete the four writes.
  // journalCut 1/2/3/4 are pending synced/CAS/record installed/local head.
  pure def beginAnchor(s: State, event: str): State =
    { ...s, journalEvent: event, journalCut: 1 }
  pure def anchorStep(s: State, a: Input): State =
    if (s.journalCut == 0 or s.journalBroken) s
    else if (a.variant != "exact")
      { ...s, journalBroken: true }
    else if (s.journalCut < 4) { ...s, journalCut: s.journalCut + 1 }
    else {
      val clean = { ...s, journalEvent: none, journalCut: 0 }
      if (s.journalEvent == "claim") { ...clean, claimAnchor: true }
      else if (finalProof(s.journalEvent))
        { ...clean, resolutionAnchor: s.journalEvent, anchorAudit: s.proposalAudit }
      else { ...clean, receiptAnchor: s.journalEvent }
    }
  pure def crash(s: State): State = {
    ...s, running: false, reviewer: 0, report: emptyReport,
    settled: s.claim or s.settled,
    journalEvent: if (s.journalCut == 1) none else s.journalEvent,
    journalCut: if (s.journalCut == 1) 0 else s.journalCut
  }

  pure def journalReady(s: State): bool = s.journalCut == 0 and not(s.journalBroken)
  pure def canEnterWire(s: State): bool =
    s.running and s.claimAnchor and s.exported and s.sends == 0 and not(s.revoked) and
    journalReady(s) and s.receiptAnchor == none
  pure def canCommitReceipt(s: State): bool =
    s.running and s.receiptAnchor != none and not(s.revoked) and journalReady(s)

  pure def eligible(s: State): bool =
    s.consumed and s.actionSlot and s.claim and s.claimAnchor and s.exported and
    s.receiptAnchor == s.receipt and s.receipt.in(Set(none, "Unknown")) and
    s.resolution == none and journalReady(s)

  // Variants isolate one changed byte field or validation fact from the exact
  // frame; the audit and attempt IDs are opaque nonzero digest representatives.
  pure val badClaim = Set("domain", "family", "operation", "owner", "generation", "intent",
    "ordinal", "launch", "plan", "wire", "tag", "endian", "length", "echo")
  pure val badPeer = Set("writerUid", "brokerUid")
  pure val badInstall = Set("key", "writerInstall", "signature", "auditSwap", "trailing")
  pure val badReply = Set("falseOk", "extra", "duplicate", "trailing", "auditZero",
    "evidenceZero", "evidenceMismatch")
  pure val badBinding = Set("fileRoot", "fileGrant", "reconcileGrant", "applyGrant", "readerGrant",
    "sameAlias", "roleIdentity", "accountOnly", "accountPrefix", "siblingEdge", "coordinate",
    "association", "file", "originalGeneration", "http", "deadline", "brokerPin",
    "revokeWriter", "revokeReader", "revokeFile")
  pure val badChild = Set("missingClaim", "consumption", "action", "preview", "parent",
    "ordinal", "launch", "wire", "invalidReceipt", "invalidResolution", "gap", "cycle", "unmatched")

  pure def frameOK(a: Input): bool = 1 <= a.frameBytes and a.frameBytes <= 8192
  pure def signedTimeOK(a: Input): bool =
    0 < a.issued and a.issued <= a.now and a.now < a.expires and a.expires - a.issued <= 300

  pure def install(s: State, a: Input): State =
    if (not(s.settled and s.exported) or not(finalProof(a.status)) or not(frameOK(a)) or
        not(signedTimeOK(a)) or not(a.audit.in(Set(1, 2))) or
        a.auditBytes < 1 or a.auditBytes > 1048576 or
        a.variant.in(badInstall.union(badClaim).union(badPeer))) s
    else if (s.installed == none) { ...s, installed: a.status, installedAudit: a.audit }
    else if (s.installed == a.status and s.installedAudit == a.audit) s
    else { ...s, conflict: true }

  pure def lookup(s: State, a: Input, mutation: str): str =
    if (not(frameOK(a)) or a.variant.in(badReply) or (a.variant.in(badPeer) and mutation != "peer") or
        (a.variant.in(badClaim) and mutation != "claim")) "invalid"
    else if (s.conflict or s.expired or a.variant == "noAuthority") "unavailable"
    else if (s.installed == none or a.variant == "absent") "pending"
    else s.installed

  pure def review(s: State, a: Input, mutation: str): State =
    if (a.intent != 1 or s.revoked or a.variant.in(badBinding) or a.variant == "bareVerdict")
      { ...s, report: emptyReport }
    else if (s.reviewer != 0) s
    else if (a.variant.in(badChild))
      { ...s, report: reviewReport("Unknown", 1, false, none, 4) }
    else if (not(eligible(s))) { ...s, report: visible(s) }
    else {
      val exactClaim = not(a.variant.in(badClaim))
      val exactPeer = not(a.variant.in(badPeer))
      val status = lookup(s, a, mutation)
      val looked = { ...s, lookups: if (s.lookups < 3) s.lookups + 1 else s.lookups,
        decisionStatus: status }
      if (not(finalProof(status)))
        { ...looked, report: unknown(s) }
      else { ...looked, reviewer: a.actor, proposal: s.installed, proposalAudit: s.installedAudit,
        proposalClaim: exactClaim, proposalPeer: exactPeer, report: emptyReport }
    }

  pure def publish(s: State, a: Input): State =
    if (s.reviewer == 0 or a.actor != s.reviewer) s
    else if (s.revoked or a.variant.in(badBinding))
      { ...s, reviewer: 0, report: emptyReport }
    else if (not(eligible(s)) or s.expired or s.conflict or a.variant.in(badChild))
      { ...s, reviewer: 0, report: unknown(s) }
    else if (s.resolutionAnchor == none) beginAnchor(s, s.proposal)
    else if (s.resolutionAnchor != s.proposal or s.anchorAudit != s.proposalAudit or a.variant == "sync")
      { ...s, reviewer: 0, report: unknown(s) }
    else { ...s, reviewer: 0, resolution: s.proposal, resolutionAudit: s.proposalAudit,
      exactClaim: s.proposalClaim, exactPeer: s.proposalPeer,
      report: if (a.variant == "close") unknown(s) else emptyReport }

  pure def advance(s: State, a: Input, mutation: str): State =
    if (a.op == "apply" and a.intent == 1 and not(s.consumed or s.revoked) and
        a.variant.in(Set("exact", "age900", "saved")))
      { ...s, consumed: true, running: true, report: emptyReport }
    else if (a.op == "action" and s.running and not(s.actionSlot or s.revoked)) { ...s, actionSlot: true }
    else if (a.op == "claim" and s.running and s.actionSlot and not(s.claim or s.revoked) and journalReady(s))
      beginAnchor({ ...s, claim: true }, "claim")
    else if (a.op == "advance_anchor") anchorStep(s, a)
    else if (a.op == "restart") crash(s)
    else if (a.op == "export" and s.running and s.claimAnchor and not(s.revoked) and
        journalReady(s) and a.variant == "exact")
      { ...s, exported: true }
    else if (a.op == "wire" and canEnterWire(s))
      { ...s, sends: 1, wireObserved: true }
    else if (a.op == "prepare_receipt" and s.running and s.claimAnchor and s.exported and
        not(s.revoked) and journalReady(s) and s.receiptAnchor == none and
        a.status.in(Set("Complete", "Rejected", "Unknown", "Unsent")) and
        (if (a.status == "Unsent") s.sends == 0 else s.wireObserved))
      beginAnchor(s, a.status)
    else if (a.op == "receipt" and canCommitReceipt(s))
      { ...s, receipt: s.receiptAnchor, running: false, settled: true }
    else if (a.op == "install") install(s, a)
    else if (a.op == "lookup") { ...s, decisionStatus: lookup(s, a, mutation) }
    else if (a.op == "review" and not(s.running)) review(s, a, mutation)
    else if (a.op == "publish_resolution") publish(s, a)
    else if (a.op == "reopen" and not(s.revoked) and a.variant == "exact" and a.intent == 1)
      { ...s, report: visible(s) }
    else if (a.op == "expire") { ...s, expired: true }
    else if (a.op == "revoke") { ...s, revoked: true, report: emptyReport }
    else if (a.op == "approve_retry" and a.intent.in(Set(2, 3)) and a.variant == "exact")
      { ...s, retryApprovals: s.retryApprovals.union(Set(a.intent)) }
    else if (a.op == "apply_retry" and a.intent.in(s.retryApprovals) and a.variant == "exact" and
        not(s.revoked or s.journalBroken) and s.resolution == "noEffect" and s.successors == Set())
      { ...s, successors: Set(a.intent) }
    else s

  action init = all { cur' = base, inp' = req("init"), sendsBefore' = 0,
    resolutionBefore' = none, changedHead' = false }
  action act(a: Input, mutation: str): bool = {
    val updatedState = advance(cur, a, mutation)
    all { cur' = updatedState, inp' = a, sendsBefore' = cur.sends, resolutionBefore' = cur.resolution,
      changedHead' = (updatedState.journalCut != cur.journalCut or updatedState.claimAnchor != cur.claimAnchor or
        updatedState.receiptAnchor != cur.receiptAnchor or updatedState.resolutionAnchor != cur.resolutionAnchor) }
  }
  action go(op: str): bool = act(req(op), none)

  // Bias simulation toward the next real boundary while retaining adversarial
  // choices and orderings. No list access, map lookup, division or partial match.
  def planned = if (cur.journalCut != 0) req("advance_anchor")
    else if (not(cur.consumed)) req("apply")
    else if (cur.running and cur.revoked) req("restart")
    else if (cur.running and not(cur.actionSlot)) req("action")
    else if (cur.running and not(cur.claim)) req("claim")
    else if (cur.running and not(cur.exported)) req("export")
    else if (canCommitReceipt(cur)) req("receipt")
    else if (canEnterWire(cur)) req("wire")
    else if (cur.running) req("restart")
    else if (cur.installed == none) req("install")
    else if (cur.resolution != none) req("reopen")
    else if (cur.reviewer != 0) req("publish_resolution")
    else req("review")
  action choose(mutation: str): bool = {
    nondet k = 0.to(27).oneOf()
    val other = if (k == 8) req("restart")
      else if (k == 9) decision("install", "noEffect", 2)
      else if (k == 10) req("expire")
      else if (k == 11) req("revoke")
      else if (k == 12) { ...req("approve_retry"), intent: 2 }
      else if (k == 13) { ...req("approve_retry"), intent: 3 }
      else if (k == 14) { ...req("apply_retry"), intent: 2 }
      else if (k == 15) { ...req("apply_retry"), intent: 3 }
      else if (k == 16) { ...req("review"), actor: 2 }
      else if (k == 17) { ...req("publish_resolution"), actor: 2 }
      else if (k == 18) decision("prepare_receipt", "Unsent", 1)
      else if (k == 19) decision("prepare_receipt", "Complete", 1)
      else if (k == 20) decision("prepare_receipt", "Rejected", 1)
      else if (k == 21) decision("prepare_receipt", "Unknown", 1)
      else if (k == 22) req("receipt")
      else if (k == 23) fault("advance_anchor", "staleHead")
      else if (k == 24) fault("review", "echo")
      else if (k == 25) fault("review", "brokerUid")
      else if (k == 26) req("lookup")
      else req("reopen")
    // Pick the removed validation on its first opportunity so the counterexample
    // demonstrates durable publication rather than only a bad lookup.
    val mutated = if (mutation == "claim") fault("review", "echo") else fault("review", "brokerUid")
    val choice = if (k < 8 and mutation != none and planned.op == "review") mutated
      else if (k < 8) planned else other
    act(choice, mutation)
  }
  action step = choose(none)
  action stepWithoutClaimMatch = choose("claim")
  action stepWithoutPeerCheck = choose("peer")

  val defined = cur.journalCut.in(0.to(4)) and cur.sends.in(0.to(1)) and
    cur.reviewer.in(0.to(2)) and cur.lookups.in(0.to(3)) and
    cur.successors.subseteq(Set(2, 3)) and cur.retryApprovals.subseteq(Set(2, 3)) and
    (cur.journalCut == 0 iff cur.journalEvent == none)
  val noUnmatchedClaim = cur.resolution != none implies cur.exactClaim
  val noUnpinnedPeer = cur.resolution != none implies cur.exactPeer
  val safe = and {
    defined, noUnmatchedClaim, noUnpinnedPeer,
    cur.exported implies cur.claimAnchor,
    cur.wireObserved iff cur.sends == 1,
    cur.sends == 1 implies (cur.claim and cur.claimAnchor and cur.exported and cur.actionSlot and cur.consumed),
    (cur.journalEvent == "Unsent" or cur.receiptAnchor == "Unsent" or cur.receipt == "Unsent") implies
      cur.sends == 0,
    cur.sends != sendsBefore implies (journalReady(cur) and cur.receiptAnchor == none),
    inp.op != "wire" implies cur.sends == sendsBefore,
    inp.op.in(Set("review", "lookup")) implies not(changedHead),
    resolutionBefore != none implies cur.resolution == resolutionBefore,
    cur.resolution != none implies
      (cur.resolution == cur.resolutionAnchor and cur.resolution == cur.installed and
       cur.resolutionAudit == cur.anchorAudit and cur.resolutionAudit == cur.installedAudit and
       cur.resolutionAudit != 0 and cur.settled and cur.receipt.in(Set(none, "Unknown"))),
    cur.successors.size() <= 1,
    cur.successors != Set() implies cur.resolution == "noEffect",
    cur.report.resolution != none implies cur.resolution != none,
    cur.report.confirmed == 1 iff cur.report.category == "Complete"
  }

  run claimed = init.then(go("apply")).then(go("action")).then(go("claim"))
  run anchored = claimed.then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("advance_anchor"))
  run exported = anchored.then(go("export"))
  run lost = exported.then(go("wire")).then(go("restart"))
  run signed = lost.then(go("install"))
  run proposed = signed.then(go("review")).then(go("publish_resolution"))
  run finalAnchor = proposed.then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("advance_anchor"))
  run noEffect = lost.then(act(decision("install", "noEffect", 2), none))
    .then(go("review")).then(go("publish_resolution"))
    .then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("publish_resolution")).then(go("reopen"))

  run claim_pending_sync_run = claimed.then(go("restart")).then(go("review"))
    .expect(safe and cur.sends == 0 and not(cur.claimAnchor) and cur.lookups == 0)
  run pending_claim_blocks_dispatch_run = claimed.then(go("advance_anchor"))
    .then(go("claim")).then(go("export")).then(go("wire"))
    .then(act(decision("prepare_receipt", "Unsent", 1), none)).then(go("receipt"))
    .expect(safe and cur.journalEvent == "claim" and cur.journalCut == 2 and
      not(cur.claimAnchor or cur.exported) and cur.sends == 0 and cur.receiptAnchor == none and cur.receipt == none)
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("export")).then(go("wire"))
    .expect(safe and cur.claimAnchor and cur.exported and cur.sends == 1)
  run revoked_before_claim_run = init.then(go("apply")).then(go("action"))
    .then(go("revoke")).then(go("claim")).then(go("export")).then(go("wire"))
    .expect(safe and not(cur.claim or cur.claimAnchor or cur.exported) and cur.journalCut == 0 and cur.sends == 0)
  run claim_cas_run = claimed.then(go("advance_anchor")).then(go("restart"))
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("review")).expect(safe and cur.claimAnchor and cur.sends == 0 and cur.lookups == 0)
  run claim_record_install_run = claimed.then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("restart")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("wire")).expect(safe and cur.claimAnchor and cur.sends == 0)
  run claim_local_head_run = claimed.then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("restart")).then(go("advance_anchor"))
    .then(go("wire")).expect(safe and cur.claimAnchor and cur.sends == 0)
  run divergent_head_run = claimed.then(go("advance_anchor"))
    .then(act(fault("advance_anchor", "staleHead"), none)).then(go("restart"))
    .then(go("review")).expect(safe and cur.journalBroken and cur.report.category == "Unknown")
  run export_failure_run = anchored.then(act(fault("export", "sync"), none))
    .then(go("wire")).then(go("restart")).then(go("review"))
    .expect(safe and cur.sends == 0 and cur.lookups == 0)
  run exported_before_wire_run = exported.then(go("restart")).then(go("apply")).then(go("wire"))
    .expect(safe and cur.exported and cur.sends == 0)
  run unclaimed_run = init.then(go("review"))
    .expect(safe and cur.report == reviewReport("Unsent", 0, false, none, 1) and cur.lookups == 0)
  run consume_cut_run = init.then(go("apply")).then(go("restart")).then(go("review"))
    .expect(safe and cur.report == reviewReport("Unknown", 0, false, none, 4) and cur.lookups == 0)
  run action_cut_run = init.then(go("apply")).then(go("action")).then(go("restart")).then(go("review"))
    .expect(safe and cur.report == reviewReport("Unknown", 1, false, none, 4) and cur.lookups == 0)
  run age_run = init.then(act(fault("apply", "future"), none))
    .then(act(fault("apply", "age901"), none)).expect(not(cur.consumed))
    .then(act(fault("apply", "age900"), none)).expect(safe and cur.consumed)
  run pending_unavailable_run = lost.then(go("review"))
    .expect(cur.decisionStatus == "pending" and cur.report == reviewReport("Unknown", 1, false, none, 4))
    .then(act(fault("review", "noAuthority"), none))
    .expect(safe and cur.decisionStatus == "unavailable" and cur.resolution == none)
  run broker_conflict_run = signed.then(go("install")).expect(not(cur.conflict))
    .then(act(decision("install", "noEffect", 2), none)).then(go("review"))
    .expect(safe and cur.conflict and cur.decisionStatus == "unavailable" and cur.resolution == none)
  run broker_expiry_run = signed.then(go("expire")).then(go("review"))
    .expect(safe and cur.decisionStatus == "unavailable" and cur.resolution == none)
  run review_race_run = proposed.then(act({ ...req("review"), actor: 2 }, none))
    .expect(cur.reviewer == 1 and cur.lookups == 1)
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("publish_resolution")).then(go("reopen"))
    .expect(cur.report == reviewReport("Complete", 1, true, "verifiedEffect", 0))
    .then(act({ ...req("review"), actor: 2 }, none)).then(go("expire")).then(go("review"))
    .expect(safe and cur.report == reviewReport("Complete", 1, true, "verifiedEffect", 0) and
      cur.lookups == 1 and cur.sends == 1)
  run resolution_pending_sync_run = proposed.then(go("restart")).then(go("review"))
    .then(go("publish_resolution")).expect(safe and cur.journalCut == 1 and cur.resolution == none)
  run resolution_cas_run = proposed.then(go("advance_anchor")).then(go("restart"))
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("review")).then(go("publish_resolution")).then(go("reopen"))
    .expect(safe and cur.report.resolution == "verifiedEffect" and cur.sends == 1)
  run resolution_record_install_run = proposed.then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("restart")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("review")).then(go("publish_resolution")).then(go("reopen"))
    .expect(safe and cur.report.resolution == "verifiedEffect" and cur.sends == 1)
  run resolution_local_head_run = proposed.then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("restart")).then(go("advance_anchor"))
    .then(go("review")).then(go("publish_resolution")).then(go("reopen"))
    .expect(safe and cur.report.resolution == "verifiedEffect" and cur.sends == 1)
  run resolution_anchor_cut_run = finalAnchor.then(go("restart")).then(go("reopen"))
    .expect(cur.report.category == "Unknown" and cur.resolution == none)
    .then(go("review")).then(go("publish_resolution")).then(go("reopen"))
    .expect(safe and cur.report.resolution == "verifiedEffect" and cur.sends == 1)
  run resolution_conflict_cut_run = finalAnchor.then(go("restart"))
    .then(act(decision("install", "effect", 2), none)).then(go("review"))
    .expect(safe and cur.report.category == "Unknown" and cur.resolution == none)
  run resolution_revocation_run = finalAnchor.then(go("revoke")).then(go("publish_resolution"))
    .expect(safe and cur.resolution == none and cur.report == emptyReport)
  run resolution_readback_run = finalAnchor.then(act(fault("publish_resolution", "close"), none))
    .expect(cur.report.category == "Unknown" and cur.resolution == "effect")
    .then(go("restart")).then(go("reopen")).expect(safe and cur.report.resolution == "verifiedEffect")

  run no_effect_successor_race_run = noEffect
    .expect(cur.report == reviewReport("Unsent", 1, true, "verifiedNoEffect", 0))
    .then(act({ ...req("approve_retry"), intent: 2 }, none))
    .then(act({ ...req("approve_retry"), intent: 3 }, none))
    .then(act({ ...req("apply_retry"), intent: 3, variant: "unlinked" }, none))
    .expect(cur.successors == Set())
    .then(act({ ...req("apply_retry"), intent: 2 }, none))
    .then(act({ ...req("apply_retry"), intent: 3 }, none))
    .expect(safe and cur.successors == Set(2) and cur.sends == 1)

  run receipt_unsent_pending = exported.then(act(decision("prepare_receipt", "Unsent", 1), none))
  run receipt_unsent_anchor = receipt_unsent_pending
    .then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("advance_anchor"))
  run pending_unsent_blocks_wire_run = receipt_unsent_pending.then(go("wire"))
    .expect(safe and cur.journalEvent == "Unsent" and cur.journalCut == 1 and cur.sends == 0)
    .then(go("advance_anchor")).then(go("wire")).then(go("receipt"))
    .then(act(decision("prepare_receipt", "Unsent", 1), none))
    .expect(safe and cur.journalEvent == "Unsent" and cur.journalCut == 2 and cur.sends == 0 and cur.receipt == none)
    .then(go("advance_anchor")).then(go("wire"))
    .expect(safe and cur.journalCut == 3 and cur.sends == 0)
    .then(go("advance_anchor")).then(go("wire"))
    .expect(safe and cur.journalCut == 4 and cur.sends == 0 and cur.receiptAnchor == none)
    .then(act(planned, none))
    .expect(safe and inp.op == "advance_anchor" and cur.journalCut == 0 and cur.receiptAnchor == "Unsent")
  run anchored_unsent_blocks_wire_run = receipt_unsent_anchor.then(go("wire"))
    .expect(safe and cur.running and cur.receiptAnchor == "Unsent" and cur.receipt == none and cur.sends == 0)
    .then(act(planned, none))
    .expect(safe and inp.op == "receipt" and cur.receipt == "Unsent" and not(cur.running))
    .then(go("wire")).then(go("review"))
    .expect(safe and cur.receipt == "Unsent" and cur.sends == 0 and not(cur.wireObserved) and cur.lookups == 0 and
      cur.report == reviewReport("Unsent", 1, true, none, 1))
  run wire_blocks_unsent_run = exported.then(go("wire"))
    .then(act(decision("prepare_receipt", "Unsent", 1), none)).then(go("advance_anchor")).then(go("receipt"))
    .expect(safe and cur.sends == 1 and cur.wireObserved and cur.journalCut == 0 and
      cur.receiptAnchor == none and cur.receipt == none)
  run revoked_before_receipt_run = exported.then(go("wire")).then(go("revoke"))
    .then(act(decision("prepare_receipt", "Complete", 1), none)).then(go("advance_anchor")).then(go("receipt"))
    .expect(safe and cur.sends == 1 and cur.journalCut == 0 and cur.receiptAnchor == none and cur.receipt == none)
  run direct_unsent_run = receipt_unsent_anchor.then(go("receipt")).then(go("review"))
    .expect(cur.report == reviewReport("Unsent", 1, true, none, 1) and cur.lookups == 0)
    .then(act({ ...req("approve_retry"), intent: 2 }, none))
    .then(act({ ...req("apply_retry"), intent: 2 }, none)).expect(safe and cur.successors == Set())
  run receipt_anchor_only_run = receipt_unsent_anchor.then(go("restart")).then(go("review"))
    .expect(safe and cur.report.category == "Unknown" and not(cur.report.durable) and cur.lookups == 0)
  run direct_complete_run = exported.then(go("wire"))
    .then(act(decision("prepare_receipt", "Complete", 1), none))
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("receipt")).then(go("review"))
    .expect(safe and cur.report == reviewReport("Complete", 1, true, none, 0) and cur.resolution == none)
  run direct_rejected_run = exported.then(go("wire"))
    .then(act(decision("prepare_receipt", "Rejected", 1), none))
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("receipt")).then(go("review"))
    .expect(safe and cur.report == reviewReport("Rejected", 1, true, none, 1) and cur.resolution == none)
  run direct_unknown_run = exported.then(go("wire"))
    .then(act(decision("prepare_receipt", "Unknown", 1), none))
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("receipt")).then(go("review"))
    .expect(safe and cur.report == reviewReport("Unknown", 1, true, none, 4) and cur.resolution == none)

  run attempt_substitutions_run = signed
    .then(act(fault("review", "echo"), none)).expect(cur.decisionStatus == "invalid")
    .then(act(fault("review", "launch"), none)).expect(cur.decisionStatus == "invalid")
    .then(act(fault("review", "wire"), none)).expect(cur.decisionStatus == "invalid")
    .then(act(fault("review", "tag"), none)).expect(cur.decisionStatus == "invalid")
    .then(act(fault("review", "endian"), none)).expect(cur.decisionStatus == "invalid")
    .then(act(fault("review", "length"), none)).expect(safe and cur.decisionStatus == "invalid")
  run checked_target_run = signed
    .then(act(fault("review", "accountOnly"), none)).expect(cur.lookups == 0)
    .then(act(fault("review", "accountPrefix"), none)).expect(cur.lookups == 0)
    .then(act(fault("review", "siblingEdge"), none)).expect(cur.lookups == 0)
    .then(act(fault("review", "coordinate"), none)).expect(cur.lookups == 0)
    .then(act(fault("review", "fileRoot"), none)).expect(cur.lookups == 0)
    .then(go("review")).expect(safe and cur.lookups == 1 and cur.reviewer == 1)
  run signer_and_frame_run = lost
    .then(act(fault("install", "writerInstall"), none)).expect(cur.installed == none)
    .then(act(fault("install", "signature"), none)).expect(cur.installed == none)
    .then(act(fault("install", "auditSwap"), none)).expect(cur.installed == none)
    .then(act(fault("install", "lifetime301"), none)).expect(cur.installed == none)
    .then(act(fault("install", "expiresNow"), none)).expect(cur.installed == none)
    .then(act(fault("install", "lifetime300"), none)).expect(cur.installed == "effect")
    .then(act(fault("lookup", "frame0"), none)).expect(cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "frame8193"), none)).expect(cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "writerUid"), none)).expect(cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "brokerUid"), none)).expect(cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "frame8192"), none)).expect(safe and cur.decisionStatus == "effect")

  run all_attempt_fields_run = signed
    .then(act(fault("review", "domain"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "family"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "operation"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "owner"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "generation"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "intent"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "ordinal"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "launch"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "plan"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "wire"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "tag"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "endian"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "length"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("review", "echo"), none)).expect(safe and cur.decisionStatus == "invalid")

  run all_required_bindings_run = signed
    .then(act(fault("review", "fileRoot"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "fileGrant"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "reconcileGrant"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "applyGrant"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "readerGrant"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "sameAlias"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "roleIdentity"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "accountOnly"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "accountPrefix"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "siblingEdge"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "coordinate"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "association"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "file"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "originalGeneration"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "http"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "deadline"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "brokerPin"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "revokeWriter"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "revokeReader"), none)).expect(safe and cur.lookups == 0)
    .then(act(fault("review", "revokeFile"), none)).expect(safe and cur.lookups == 0)

  run all_reopened_children_run = signed
    .then(act(fault("review", "missingClaim"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "consumption"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "action"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "preview"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "parent"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "ordinal"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "launch"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "wire"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "invalidReceipt"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "invalidResolution"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "gap"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "cycle"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")
    .then(act(fault("review", "unmatched"), none)).expect(safe and cur.lookups == 0 and cur.report.category == "Unknown")

  run all_malformed_replies_run = signed
    .then(act(fault("lookup", "falseOk"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "extra"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "duplicate"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "trailing"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "auditZero"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "evidenceZero"), none)).expect(safe and cur.decisionStatus == "invalid")
    .then(act(fault("lookup", "evidenceMismatch"), none)).expect(safe and cur.decisionStatus == "invalid")

  run audit_limits_run = lost
    .then(act(fault("install", "auditMissing"), none)).expect(cur.installed == none)
    .then(act(fault("install", "auditOversize"), none)).expect(cur.installed == none)
    .then(act(fault("install", "auditLimit"), none)).expect(safe and cur.installed == "effect")
  run inspection_rebind_run = signed
    .then(act(fault("review", "bareVerdict"), none)).expect(cur.lookups == 0)
    .then(go("review")).then(act(fault("publish_resolution", "revokeReader"), none))
    .expect(cur.report == emptyReport and cur.resolutionAnchor == none)
    .then(go("review")).then(act(fault("publish_resolution", "revokeWriter"), none))
    .expect(cur.report == emptyReport and cur.resolutionAnchor == none)
    .then(go("review")).then(act(fault("publish_resolution", "revokeFile"), none))
    .expect(safe and cur.report == emptyReport and cur.resolutionAnchor == none)

  run original_claim_race_run = init.then(go("apply"))
    .then(act({ ...req("apply"), actor: 2 }, none))
    .then(go("action")).then(go("claim"))
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("export")).then(go("wire"))
    .then(act({ ...req("wire"), actor: 2 }, none)).then(go("restart")).then(go("apply"))
    .expect(safe and cur.sends == 1 and not(cur.running))
  run resolution_after_publish_revoked_run = finalAnchor.then(go("publish_resolution"))
    .then(go("revoke")).then(go("reopen"))
    .expect(safe and cur.report == emptyReport and cur.resolution == "effect" and cur.sends == 1)
  run expired_anchored_proposal_run = finalAnchor.then(go("restart")).then(go("expire")).then(go("review"))
    .expect(safe and cur.report.category == "Unknown" and cur.resolution == none and cur.resolutionAnchor == "effect")
  run expired_approval_inspection_run = lost.then(act(fault("review", "age901"), none))
    .expect(safe and cur.decisionStatus == "pending" and cur.lookups == 1)
  run saved_claim_coordinate_run = init.then(act(fault("apply", "saved"), none))
    .then(go("action")).then(go("claim")).then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("export")).then(go("wire"))
    .then(go("restart")).then(go("install"))
    .then(act(fault("review", "launch"), none)).expect(cur.decisionStatus == "invalid")
    .then(go("review")).expect(safe and cur.decisionStatus == "effect" and cur.sends == 1)

  run receiptPending = exported.then(go("wire"))
    .then(act(decision("prepare_receipt", "Complete", 1), none))
  run receipt_pending_sync_run = receiptPending.then(go("restart")).then(go("review"))
    .expect(safe and cur.receiptAnchor == none and cur.report.category == "Unknown" and cur.sends == 1)
  run receipt_cas_run = receiptPending.then(go("advance_anchor")).then(go("restart"))
    .then(go("advance_anchor")).then(go("advance_anchor")).then(go("advance_anchor")).then(go("review"))
    .expect(safe and cur.receiptAnchor == "Complete" and cur.report.category == "Unknown" and cur.lookups == 0)
  run receipt_record_install_run = receiptPending.then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("restart")).then(go("advance_anchor")).then(go("advance_anchor")).then(go("review"))
    .expect(safe and cur.receiptAnchor == "Complete" and cur.report.category == "Unknown" and cur.lookups == 0)
  run receipt_local_head_run = receiptPending.then(go("advance_anchor")).then(go("advance_anchor"))
    .then(go("advance_anchor")).then(go("restart")).then(go("advance_anchor")).then(go("review"))
    .expect(safe and cur.receiptAnchor == "Complete" and cur.report.category == "Unknown" and cur.lookups == 0)
}
