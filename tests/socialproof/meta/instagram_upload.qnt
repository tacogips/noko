// Attempts 1..4 share one original resource. 1 is the initial upload, 2 and
// 3 can race as its tails, and 4 witnesses a tail of the winner. Intent, the
// authenticated predecessor intent and the independent peer byte count are
// separate fields. A settled prefix permits exactly one forward tail and
// never substitutes for a full durable receipt or a committed host result.
module instagram_upload {
  type Input = { op: str, intent: int, prior: int, offset: int, count: int, variant: str,
    issued: int, expires: int, now: int, proofBytes: int }
  type Attempt = {
    prior: int, start: int, proofOffset: int, metadata: bool,
    stage: int, running: bool, claimFile: bool, sent: bool,
    held: int, stopped: bool, outstanding: bool, receipt: str,
    proof: int, retained: int, matchesPrior: bool
  }
  type State = { length: int, attempts: int -> Attempt, expired: Set[int], revoked: bool,
    published: bool, hostCommitted: bool, recoveredHost: bool, result: str }
  var cur: State
  var inp: Input
  var sendsBefore: int

  pure val ids = Set(1, 2, 3, 4)
  pure val limit = 4294967296
  pure val blank: Attempt = { prior: 0, start: 0, proofOffset: 0, metadata: false,
    stage: 0, running: false, claimFile: false, sent: false, held: 0, stopped: false,
    outstanding: false, receipt: "none", proof: 0, retained: 0, matchesPrior: true }
  pure def input(op: str, intent: int): Input =
    { op: op, intent: intent, prior: 0, offset: 0, count: 0, variant: "exact",
      issued: 100, expires: 200, now: 101, proofBytes: 256 }
  pure def tailInput(op: str, intent: int, prior: int, offset: int): Input =
    { ...input(op, intent), prior: prior, offset: offset }
  pure def evidence(a: Input, conditionName: str): Input = {
    val selected = { ...a, variant: conditionName }
    if (conditionName == "issuedZero") { ...selected, issued: 0 }
    else if (conditionName == "issuedNow") { ...selected, now: 100 }
    else if (conditionName == "future") { ...selected, now: 99 }
    else if (conditionName == "expiresNow") { ...selected, now: 200 }
    else if (conditionName == "lifetime300") { ...selected, expires: 400 }
    else if (conditionName == "lifetime301") { ...selected, expires: 401 }
    else if (conditionName == "oversizeProof") { ...selected, proofBytes: 1025 }
    else if (conditionName == "proofLimit") { ...selected, proofBytes: 1024 }
    else selected
  }
  pure def fixture(op: str, intent: int, conditionName: str): Input =
    evidence(input(op, intent), conditionName)
  pure def bytes(op: str, intent: int, count: int): Input =
    { ...input(op, intent), count: count }
  pure def bootState(sourceBytes: int): State =
    { length: sourceBytes, attempts: Map(1 -> blank, 2 -> blank, 3 -> blank, 4 -> blank),
      expired: Set(), revoked: false, published: false, hostCommitted: false,
      recoveredHost: false, result: "" }
  pure def priorRow(s: State, i: int): Attempt =
    if (i.in(ids)) s.attempts.get(i) else blank

  pure def save(s: State, i: int, row: Attempt, result: str): State =
    { ...s, attempts: s.attempts.set(i, row), result: result }
  pure def countSends(s: State): int =
    ids.fold(0, (count, i) => count + (if (s.attempts.get(i).sent) 1 else 0))
  pure def exactRegion(s: State, offset: int): bool =
    0 <= offset and offset < s.length and s.length <= limit

  // The control elides only the sealed predecessor coordinate comparison.
  // These changes can all be supplied using syntactically valid CLI inputs.
  pure val differentPrior = Set("session", "filePath", "fileLength", "fileDigest", "inode",
    "container", "target", "recipient", "writerAlias", "uploadAlias", "login",
    "readerAlias", "primaryK", "auxiliaryK", "primaryGeneration", "combinedGeneration",
    "priorIntent", "correlation", "metadataDigest", "claimDigest")
  pure def signedBounds(a: Input): bool =
    0 < a.issued and a.issued <= a.now and a.now < a.expires and
      a.expires - a.issued <= 300 and 0 < a.proofBytes and a.proofBytes <= 1024

  pure val badEvidence = Set("missingMetadata", "metadataMac", "missingClaimFile", "claimMac",
    "missingProof", "signature", "key", "auditZero", "auditMismatch", "wrongStatus",
    "missingConsumption", "missingAction", "badParent", "badLaunch", "badWire",
    "invalidReceipt", "conflictingResolution", "missingUploadGrant", "fileGrant",
    "feature", "rebind", "conflictingProof")

  pure def prefixOK(s: State, a: Input, priorId: int, offset: int, mutation: str): bool =
    if (not(priorId.in(ids)) or s.revoked or priorId.in(s.expired) or a.variant.in(badEvidence) or not(signedBounds(a))) false
    else {
      val p = s.attempts.get(priorId)
      p.metadata and p.claimFile and p.stage == 5 and p.stopped and
      not(p.outstanding) and p.receipt.in(Set("none", "Unknown")) and
      p.proof != 0 and p.proof == p.held and p.start < offset and
      p.proof == offset and exactRegion(s, offset) and
      (p.retained == 0 or p.retained == p.proof) and
      (mutation == "predecessor" or not(a.variant.in(differentPrior)))
    }

  pure def preview(s: State, a: Input, row: Attempt, mutation: str): State =
    if (s.revoked or row.stage != 0 or not(exactRegion(s, a.offset)) or a.variant == "sidecarSync")
      { ...s, result: "Refused" }
    else if (a.intent == 1 and a.prior == 0 and a.offset == 0 and a.variant == "exact")
      save(s, a.intent, { ...row, metadata: true, stage: 1 }, "Approved")
    else if (a.prior < a.intent and prefixOK(s, a, a.prior, a.offset, mutation))
      save(s, a.intent, { ...row, prior: a.prior, start: a.offset, proofOffset: a.offset,
        matchesPrior: not(a.variant.in(differentPrior)), metadata: true, stage: 1 }, "Approved")
    else { ...s, result: "Refused" }

  pure def apply(s: State, a: Input, row: Attempt, mutation: str): State =
    if (row.stage != 1 or not(row.metadata) or s.revoked or a.variant == "metadataSwap" or
        a.variant == "approvalExpired" or row.start != a.offset or row.prior != a.prior)
      { ...s, result: "Refused" }
    else if (row.prior == 0 and a.variant == "exact")
      save(s, a.intent, { ...row, stage: 2, running: true }, "Consumed")
    else if (prefixOK(s, a, row.prior, row.start, mutation)) {
      val old = s.attempts.get(row.prior)
      val retained = s.attempts.set(row.prior, { ...old, retained: old.proof })
      save({ ...s, attempts: retained }, a.intent,
        { ...row, stage: 2, running: true, matchesPrior: row.matchesPrior and
          not(a.variant.in(differentPrior)) }, "Consumed")
    } else { ...s, result: "Refused" }

  pure def admit(s: State, a: Input, row: Attempt, mutation: str): bool =
    not(s.revoked) and (if (row.prior == 0) a.variant == "exact"
      else prefixOK(s, a, row.prior, row.start, mutation))

  pure def slotFree(s: State, row: Attempt): bool =
    ids.forall(i => {
      val other = s.attempts.get(i)
      other.stage < 3 or other.prior != row.prior
    })

  pure def status(row: Attempt): str =
    if (row.receipt != "none") row.receipt
    else if (row.stage < 2) "Unsent"
    else "Unknown"

  // stage: 0 absent, 1 preview and metadata, 2 consumed, 3 exclusive slot,
  // 4 phase claim file, 5 verified anchor. Post-claim sidecar is separate.
  pure def forAttempt(s: State, a: Input, mutation: str): State = {
    val row = s.attempts.get(a.intent)
    if (a.op == "preview") preview(s, a, row, mutation)
    else if (a.op == "apply") apply(s, a, row, mutation)
    else if (a.op == "action" and row.stage == 2 and row.running and slotFree(s, row) and
        admit(s, a, row, mutation))
      save(s, a.intent, { ...row, stage: 3 }, "Action")
    else if (a.op == "claim" and row.stage == 3 and row.running and admit(s, a, row, mutation))
      save(s, a.intent, { ...row, stage: 4 }, "Claim")
    else if (a.op == "anchor" and row.stage == 4 and row.running and a.variant == "exact")
      save(s, a.intent, { ...row, stage: 5 }, "Anchored")
    else if (a.op == "post_claim" and row.stage == 5 and row.running and
        a.variant != "sidecarSync" and admit(s, a, row, mutation))
      save(s, a.intent, { ...row, claimFile: true }, "ClaimExported")
    else if (a.op == "wire" and row.claimFile and row.running and not(row.sent) and admit(s, a, row, mutation))
      save(s, a.intent, { ...row, sent: true, held: row.start, outstanding: true,
        matchesPrior: row.matchesPrior and not(a.variant.in(differentPrior)) }, "Wire")
    else if (a.op == "peer_bytes" and row.sent and row.outstanding and a.count >= row.held and a.count <= s.length)
      save(s, a.intent, { ...row, held: a.count }, "PeerBytes")
    else if (a.op == "peer_stop" and row.outstanding and a.variant == "settled")
      save(s, a.intent, { ...row, stopped: true, outstanding: false }, "PeerStopped")
    else if (a.op == "restart")
      save(s, a.intent, { ...row, running: false }, status(row))
    else if (a.op == "receipt" and row.sent and row.running and row.stopped and
        row.receipt == "none" and admit(s, a, row, mutation)) {
      val category = if (row.held == s.length and a.variant == "exact") "Complete" else "Unknown"
      save(s, a.intent, { ...row, receipt: category, running: false }, category)
    }
    else if (a.op == "sign" and row.claimFile and row.sent and row.stopped and not(row.outstanding) and
        not(row.running) and row.receipt.in(Set("none", "Unknown")) and
        row.proof == 0 and a.count == row.held and
        a.variant.in(Set("exact", "issuedNow", "lifetime300")) and signedBounds(a))
      save(s, a.intent, { ...row, proof: a.count }, "Signed")
    else if (a.op == "publish" and row.receipt == "Complete" and not(s.revoked) and a.variant == "exact")
      { ...s, published: true, result: "Published" }
    else if (a.op == "identity_reopen" and row.stage >= 2 and row.prior != 0 and
        row.metadata and row.matchesPrior and not(s.revoked) and
        priorRow(s, row.prior).retained == row.proofOffset and a.variant == "exact")
      { ...s, recoveredHost: s.hostCommitted, result: "IdentityOnly" }
    else if (a.op == "host_commit" and row.receipt == "Complete" and a.variant == "exact")
      { ...s, hostCommitted: true, result: "HostCommitted" }
    else if (a.op == "status") { ...s, result: status(row) }
    else { ...s, result: "Refused" }
  }

  pure def advance(s: State, a: Input, mutation: str): State =
    if (a.op == "expire" and a.intent.in(ids)) { ...s, expired: s.expired.union(Set(a.intent)) }
    else if (a.op == "revoke") { ...s, revoked: true }
    else if (a.intent.in(ids)) forAttempt(s, a, mutation)
    else { ...s, result: "Refused" }

  action boot(sourceBytes: int): bool = all {
    cur' = bootState(sourceBytes), inp' = bytes("init", 0, sourceBytes), sendsBefore' = 0
  }
  action init = boot(8)
  action act(a: Input, mutation: str): bool = {
    val after = advance(cur, a, mutation)
    all { cur' = after, inp' = a, sendsBefore' = countSends(cur) }
  }
  action go(op: str, i: int): bool = act(input(op, i), "none")
  action moveBytes(op: str, i: int, n: int): bool = act(bytes(op, i, n), "none")
  action useTail(op: str, i: int, p: int, offset: int): bool = act(tailInput(op, i, p, offset), "none")

  pure def nextBoundary(s: State, i: int): Input = {
    val row = s.attempts.get(i)
    if (row.stage == 0) (
      if (i == 1) input("preview", i)
      else if (i < 4) tailInput("preview", i, 1, 3)
      else if (s.attempts.get(2).sent) tailInput("preview", i, 2, 5)
      else tailInput("preview", i, 3, 5))
    else if (row.stage == 1) tailInput("apply", i, row.prior, row.start)
    else if (row.stage == 2) input("action", i)
    else if (row.stage == 3) input("claim", i)
    else if (row.stage == 4) input("anchor", i)
    else if (not(row.claimFile)) input("post_claim", i)
    else if (not(row.sent)) input("wire", i)
    else if (row.outstanding and row.held == row.start) bytes("peer_bytes", i, if (i == 1) 3 else 5)
    else if (row.outstanding) fixture("peer_stop", i, "settled")
    else if (row.running) input("restart", i)
    else if (row.proof == 0) bytes("sign", i, row.held)
    else input("status", i)
  }

  action choose(mutation: str): bool = {
    nondet choice = 0.to(19).oneOf()
    val first = cur.attempts.get(1)
    val second = cur.attempts.get(2)
    val focus = if (first.proof == 0) 1 else if (not(second.sent)) 2 else 4
    val updatedState = if (choice < 9) nextBoundary(cur, focus)
      else if (choice < 12) nextBoundary(cur, 3)
      else if (choice == 12) { ...tailInput("preview", 2, 1, 3), variant: "session" }
      else if (choice == 13) input("expire", 1)
      else if (choice == 14) input("revoke", 0)
      else if (choice == 15) input("restart", 1)
      else if (choice == 16) input("publish", 1)
      else if (choice == 17) bytes("peer_bytes", 1, 8)
      else if (choice == 18) input("receipt", 1)
      else input("status", focus)
    act(updatedState, mutation)
  }
  action step = choose("none")
  action stepWithoutPredecessorBinding = choose("predecessor")

  val defined = cur.attempts.keys() == ids and cur.expired.subseteq(ids) and cur.length > 0 and ids.forall(i => {
    val row = cur.attempts.get(i)
    row.stage.in(0.to(5)) and (row.prior == 0 or (row.prior.in(ids) and row.prior < i))
      and 0 <= row.held and row.held <= cur.length
  })
  val noUnboundPredecessor = ids.forall(i => {
    val row = cur.attempts.get(i)
    (row.stage != 0 and row.prior != 0) implies row.matchesPrior
  })
  val safe = and {
    defined, noUnboundPredecessor,
    inp.op != "wire" implies countSends(cur) == sendsBefore,
    inp.op == "wire" implies countSends(cur) <= sendsBefore + 1,
    ids.forall(i => {
      val row = cur.attempts.get(i)
      val contained = if (row.prior == 0) row.start == 0
        else {
          val old = priorRow(cur, row.prior)
          old.start < row.start and row.start == row.proofOffset and row.start == old.proof and
          old.stopped and not(old.outstanding) and old.receipt.in(Set("none", "Unknown")) and
          (row.stage < 2 or old.retained == row.proofOffset)
        }
      and {
        row.stage != 0 implies (row.metadata and contained and exactRegion(cur, row.start)),
        row.sent implies (row.stage == 5 and row.claimFile and row.start <= row.held),
        row.proof != 0 implies (row.sent and row.stopped and not(row.outstanding) and row.proof == row.held),
        row.receipt == "Complete" implies (row.sent and row.stopped and row.held == cur.length),
        row.stage >= 3 implies ids.forall(j =>
          j == i or cur.attempts.get(j).stage < 3 or cur.attempts.get(j).prior != row.prior)
      }
    }),
    cur.published implies ids.exists(i => cur.attempts.get(i).receipt == "Complete"),
    cur.recoveredHost implies cur.hostCommitted
  }

  run originalPreview = init.then(go("preview", 1))
  run consumed = originalPreview.then(go("apply", 1))
  run slotted = consumed.then(go("action", 1))
  run claimed = slotted.then(go("claim", 1))
  run anchored = claimed.then(go("anchor", 1))
  run exported = anchored.then(go("post_claim", 1))
  run wired = exported.then(go("wire", 1))
  run partial = wired.then(moveBytes("peer_bytes", 1, 3))
  run closedPrefix = partial.then(act(fixture("peer_stop", 1, "settled"), "none")).then(go("restart", 1))
  run settledPrefix = closedPrefix.then(moveBytes("sign", 1, 3))
  run previews = settledPrefix.then(useTail("preview", 2, 1, 3)).then(useTail("preview", 3, 1, 3))
  run bothConsumed = previews.then(useTail("apply", 2, 1, 3)).then(useTail("apply", 3, 1, 3))
  run tailSlotted = bothConsumed.then(go("action", 2))
  run tailExported = tailSlotted.then(go("claim", 2)).then(go("anchor", 2)).then(go("post_claim", 2))
  run tailWire = tailExported.then(go("wire", 2))
  run completed = tailWire.then(moveBytes("peer_bytes", 2, 8))
    .then(act(fixture("peer_stop", 2, "settled"), "none")).then(go("receipt", 2))

  run preview_cut_run = originalPreview.then(go("restart", 1)).then(go("status", 1))
    .expect(safe and cur.result == "Unsent" and countSends(cur) == 0)
  run consumed_cut_run = consumed.then(go("restart", 1)).then(go("action", 1))
    .then(go("apply", 1)).then(go("status", 1))
    .expect(safe and cur.result == "Unknown" and countSends(cur) == 0)
  run action_cut_run = slotted.then(go("restart", 1)).then(go("claim", 1)).then(go("status", 1))
    .expect(safe and cur.result == "Unknown" and countSends(cur) == 0)
  run claim_cut_run = claimed.then(go("restart", 1)).then(go("anchor", 1)).then(go("post_claim", 1))
    .then(go("wire", 1)).expect(safe and cur.result == "Refused" and countSends(cur) == 0)
  run post_claim_sidecar_run = anchored.then(act(fixture("post_claim", 1, "sidecarSync"), "none"))
    .then(go("restart", 1)).then(go("wire", 1)).then(useTail("preview", 2, 1, 3))
    .expect(safe and cur.result == "Refused" and not(cur.attempts.get(1).claimFile) and countSends(cur) == 0)
  run exported_cut_run = exported.then(go("restart", 1)).then(go("wire", 1))
    .expect(safe and cur.attempts.get(1).claimFile and countSends(cur) == 0)
  run outstanding_tail_run = partial.then(go("restart", 1)).then(moveBytes("sign", 1, 3))
    .expect(cur.result == "Refused").then(useTail("preview", 2, 1, 3))
    .expect(safe and cur.result == "Refused" and cur.attempts.get(1).outstanding)
  run independent_observation_run = closedPrefix.then(moveBytes("sign", 1, 2))
    .expect(cur.result == "Refused").then(moveBytes("sign", 1, 4))
    .expect(cur.result == "Refused").then(moveBytes("sign", 1, 3)).expect(cur.result == "Signed")
    .then(go("status", 1)).expect(safe and cur.result == "Unknown" and countSends(cur) == 1)
  run prefix_and_race_run = bothConsumed
    .expect(cur.attempts.get(1).retained == 3 and countSends(cur) == 1)
    .then(go("action", 2)).then(go("action", 3)).expect(cur.result == "Refused")
    .then(go("claim", 2)).then(go("anchor", 2)).then(go("post_claim", 2)).then(go("wire", 2))
    .then(go("wire", 3)).then(go("publish", 1))
    .expect(safe and not(cur.published) and countSends(cur) == 2 and
      cur.attempts.get(2).start == 3 and cur.length - cur.attempts.get(2).start == 5)
  run reverse_race_run = bothConsumed.then(go("action", 3)).then(go("action", 2))
    .then(go("claim", 3)).then(go("anchor", 3)).then(go("post_claim", 3)).then(go("wire", 3))
    .expect(safe and cur.attempts.get(3).sent and not(cur.attempts.get(2).sent))
  run second_interruption_run = tailWire.then(moveBytes("peer_bytes", 2, 5))
    .then(act(fixture("peer_stop", 2, "settled"), "none")).then(go("restart", 2))
    .then(useTail("preview", 4, 2, 5)).expect(cur.result == "Refused")
    .then(moveBytes("sign", 2, 5)).then(useTail("preview", 4, 2, 5))
    .then(useTail("apply", 4, 2, 5)).then(go("action", 4)).then(go("claim", 4))
    .then(go("anchor", 4)).then(go("post_claim", 4)).then(go("wire", 4))
    .expect(safe and cur.attempts.get(4).start == 5 and countSends(cur) == 3)
  run proof_expiry_run = previews.then(go("expire", 1)).then(useTail("apply", 2, 1, 3))
    .expect(safe and cur.result == "Refused" and cur.attempts.get(2).stage == 1)
  run before_wire_expiry_run = tailExported.then(go("expire", 1)).then(go("wire", 2))
    .expect(cur.result == "Refused" and countSends(cur) == 1)
    .then(go("restart", 2)).then(go("identity_reopen", 2))
    .expect(safe and cur.result == "IdentityOnly" and not(cur.recoveredHost))
  run revoke_after_preview_run = previews.then(go("revoke", 0)).then(useTail("apply", 2, 1, 3))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
  run revoke_before_wire_run = tailExported.then(go("revoke", 0)).then(go("wire", 2))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
  run receipt_only_publish_run = completed.then(go("publish", 1)).expect(not(cur.published))
    .then(go("publish", 2)).then(go("expire", 1)).then(go("status", 2))
    .expect(safe and cur.result == "Complete" and cur.published)
  run consumed_saved_recovery_run = completed.then(go("expire", 1)).then(go("identity_reopen", 2))
    .expect(not(cur.recoveredHost) and cur.result == "IdentityOnly")
    .then(go("host_commit", 2)).then(go("identity_reopen", 2)).then(go("wire", 2))
    .expect(safe and cur.recoveredHost and countSends(cur) == 2)
  run lost_full_reply_run = wired.then(moveBytes("peer_bytes", 1, 8))
    .then(act(fixture("peer_stop", 1, "settled"), "none")).then(go("restart", 1))
    .then(moveBytes("sign", 1, 8)).then(useTail("preview", 2, 1, 8)).expect(cur.result == "Refused")
    .then(useTail("preview", 2, 1, 9)).expect(cur.result == "Refused")
    .then(go("publish", 1)).then(go("status", 1))
    .expect(safe and cur.result == "Unknown" and not(cur.published))
  run offset_boundaries_run = settledPrefix.then(useTail("preview", 2, 1, 0)).expect(cur.result == "Refused")
    .then(useTail("preview", 2, 1, 2)).expect(cur.result == "Refused")
    .then(useTail("preview", 2, 1, 4)).expect(cur.result == "Refused")
    .then(useTail("preview", 2, 1, 3)).expect(safe and cur.result == "Approved")
  run old_complete_run = wired.then(moveBytes("peer_bytes", 1, 8))
    .then(act(fixture("peer_stop", 1, "settled"), "none")).then(go("receipt", 1))
    .then(go("expire", 1)).then(go("status", 1)).expect(cur.result == "Complete")
    .then(go("publish", 1)).expect(safe and cur.published and cur.attempts.get(1).proof == 0)
  action largeWire(sourceBytes: int): bool =
    boot(sourceBytes).then(go("preview", 1)).then(go("apply", 1)).then(go("action", 1))
      .then(go("claim", 1)).then(go("anchor", 1)).then(go("post_claim", 1)).then(go("wire", 1))
  run byte_limits_run = largeWire(65536).then(moveBytes("peer_bytes", 1, 65536))
    .then(act(fixture("peer_stop", 1, "settled"), "none")).then(go("receipt", 1))
    .expect(safe and cur.result == "Complete" and countSends(cur) == 1)
  run byte_limits_next_run = largeWire(65537).then(moveBytes("peer_bytes", 1, 65536))
    .then(moveBytes("peer_bytes", 1, 65537)).then(act(fixture("peer_stop", 1, "settled"), "none"))
    .then(go("receipt", 1)).expect(safe and cur.result == "Complete" and countSends(cur) == 1)
  run ceiling_run = boot(limit).then(go("preview", 1)).expect(safe and cur.result == "Approved")
  run ceiling_plus_one_run = boot(limit + 1).then(go("preview", 1)).expect(safe and cur.result == "Refused")

  run coordinate_substitutions_run = settledPrefix
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "session" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "filePath" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "fileLength" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "fileDigest" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "inode" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "container" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "target" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "recipient" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "writerAlias" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "uploadAlias" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "login" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "readerAlias" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "primaryK" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "auxiliaryK" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "primaryGeneration" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "combinedGeneration" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "priorIntent" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "correlation" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "metadataDigest" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "claimDigest" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)

  run proof_substitutions_run = settledPrefix
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "missingMetadata" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "metadataMac" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "missingClaimFile" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "claimMac" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "missingProof" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "signature" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "key" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "auditZero" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "auditMismatch" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "wrongStatus" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act(evidence(tailInput("preview", 2, 1, 3), "issuedZero"), "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act(evidence(tailInput("preview", 2, 1, 3), "future"), "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act(evidence(tailInput("preview", 2, 1, 3), "expiresNow"), "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act(evidence(tailInput("preview", 2, 1, 3), "lifetime301"), "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act(evidence(tailInput("preview", 2, 1, 3), "oversizeProof"), "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "missingConsumption" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "missingAction" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "badParent" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "badLaunch" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "badWire" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "invalidReceipt" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "conflictingResolution" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "missingUploadGrant" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "fileGrant" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "feature" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "rebind" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
    .then(act({ ...tailInput("preview", 2, 1, 3), variant: "conflictingProof" }, "none"))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)

  run signed_boundaries_run = settledPrefix
    .then(act(evidence(tailInput("preview", 2, 1, 3), "proofLimit"), "none"))
    .expect(cur.result == "Approved")
    .then(act(evidence(tailInput("preview", 3, 1, 3), "lifetime300"), "none"))
    .expect(safe and cur.result == "Approved")
  run first_action_stays_closed_run = tailSlotted.then(go("restart", 2))
    .then(go("action", 3)).expect(cur.result == "Refused")
    .then(useTail("preview", 4, 0, 0))
    .expect(safe and cur.result == "Refused" and countSends(cur) == 1)
  run unknown_receipt_prefix_run = partial.then(act(fixture("peer_stop", 1, "settled"), "none"))
    .then(go("receipt", 1)).expect(cur.result == "Unknown")
    .then(moveBytes("sign", 1, 3)).then(useTail("preview", 2, 1, 3))
    .expect(safe and cur.result == "Approved" and cur.attempts.get(1).receipt == "Unknown")
  run metadata_publication_run = init.then(act(fixture("preview", 1, "sidecarSync"), "none"))
    .expect(cur.result == "Refused" and not(cur.attempts.get(1).metadata))
    .then(go("preview", 1)).then(act(fixture("apply", 1, "metadataSwap"), "none"))
    .expect(safe and cur.result == "Refused" and cur.attempts.get(1).stage == 1)
}
