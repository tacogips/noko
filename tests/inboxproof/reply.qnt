// One source head and one distinguished receipt. Equality classes stand for
// whole tuples, independently at each read boundary:
// key=(origin,workflow,receipt), binding=(key,witness,session),
// stamp=(source binding,batch,pins,rules,log generation,position,head,
//        generation,attempt,receipt,envelope,channel,message).
module reply {
  type Row = { op: str, args: List[str], result: str, id: int }
  type State = {
    open: bool, blocked: str, armed: bool, witness: str,
    claim: str, session: int, generation: int, owner: int,
    log: str, logId: int, attempt: int, attemptGeneration: int,
    // proof tracks custody of a fenced attempt visible through the live slot.
    // journalSettled reads workflow_attempt_proofs.settled by admittedId.
    // Receipt pruning preserves that journal and clears the live slot fields.
    outcome: str, proof: str, journalSettled: bool, terminalSnapshot: bool, issuePhase: str,
    seen: str, seenChecked: bool, cursor: str, otherReceipt: bool,
    admittedId: int, projections: int, callbacks: int, posts: int,
    promotions: int, rival: str, repaired: bool, issueAuthorized: bool, handoffProven: bool
  }
  var row: Row
  var s: State

  pure val claimLimit = 65536
  pure val stepLimit = 128
  pure val valueLimit = 8000000
  pure val textLimit = 4096
  pure val discordLimit = 2000
  pure val retention = 2592000
  pure val exact = "Exact"
  pure val conflict = "Conflict"
  pure val absent = "Absent"

  // The distinguished receipt cannot be readmitted over its old projection.
  // Its admission identity and effect history survive removal of the slot.
  val pruned = s.claim == absent and s.admittedId != 0
  val knownOutcome = Set("Delivered", "Rejected").contains(s.outcome)

  // Custody, effect and cursor history are checked independently of retained
  // database rows, including after deletion. Counters saturate at two.
  val safe = and {
    // Of the prunable outcomes, only Delivered and Rejected have a POST.
    s.journalSettled iff (knownOutcome or (pruned and s.posts == 1)),
    (s.journalSettled and not(pruned)) implies
      s.claim == "Released" and s.proof == "Settled" and s.attempt != 0,
    pruned implies s.otherReceipt and s.owner == 0 and s.session == 0 and s.generation == 0
      and s.attempt == 0 and s.attemptGeneration == 0 and s.outcome == absent
      and s.proof == absent and not(s.terminalSnapshot)
      and s.log == "Durable" and s.logId == s.admittedId,
    s.outcome == "Uncertain" implies not(s.journalSettled) and s.attempt == s.session and s.attempt != 0,
    s.projections <= 1,
    s.callbacks <= 1,
    s.posts <= s.callbacks,
    s.promotions <= 1,
    s.claim != absent implies s.session == s.admittedId and s.generation == 1,
    s.owner != 0 implies s.open and (s.claim == "Reserved" or s.claim == "Active")
      and s.blocked == "" and s.session == s.owner,
    s.attempt != 0 implies s.attempt == s.session and s.attemptGeneration == 1,
    s.callbacks > 0 implies s.issueAuthorized and s.projections == 1,
    s.log == "Durable" implies s.logId == s.admittedId and s.projections == 1,
    s.claim == "Released" implies s.terminalSnapshot and
      (if (s.outcome == "No_Effect") s.attempt == 0 and s.proof == absent
       else s.attempt == s.session and s.proof == "Settled"),
    (s.outcome == "Delivered" or s.outcome == "Rejected") implies s.posts == 1,
    s.cursor == "Candidate" implies s.promotions == 1 and s.handoffProven
      and s.seen == exact and s.log == "Durable" and not(s.armed),
    (s.armed and s.claim == absent and s.log != absent) implies s.owner == 0
  }

  pure def bump(n: int): int = if (n < 2) n + 1 else 2
  pure def status(outcome: str): str =
    if (Set("Delivered", "Rejected", "No_Effect", "Uncertain").contains(outcome)) "Ok"
    else if (outcome == "Unknown") "Uncertain"
    else if (outcome == "Quota") "Full"
    else if (outcome == "Denied") "Stopped"
    else if (outcome == "Busy") "Busy"
    else "Log_Failed"

  action init = all {
    row' = { op: "init", args: List(), result: "", id: 0 },
    s' = {
      open: true, blocked: "", armed: false, witness: absent,
      claim: absent, session: 0, generation: 0, owner: 0, log: absent, logId: 0,
      attempt: 0, attemptGeneration: 0, outcome: absent, proof: absent, journalSettled: false,
      terminalSnapshot: false, issuePhase: absent, seen: absent, seenChecked: false, cursor: "Prior",
      otherReceipt: false, admittedId: 0, projections: 0, callbacks: 0, posts: 0,
      promotions: 0, rival: "", repaired: false, issueAuthorized: false, handoffProven: false
    }
  }

  action record(op: str, args: List[str], result: str, id: int, image: State): bool = all {
    row' = { op: op, args: args, result: result, id: id },
    s' = image
  }

  val ready = s.open and s.blocked == ""
  val armedHead = s.armed and s.cursor == "Prior"
  val projected = s.log == "Durable" and s.logId == s.session and s.session != 0
  // This predicate is for the current receipt slot. A retained journal bit
  // cannot satisfy it after prune, even when the exact log still exists.
  val terminal = s.claim == "Released" and s.terminalSnapshot
    and (if (s.outcome == "No_Effect") s.attempt == 0 and s.proof == absent
         else s.attempt == s.session and s.proof == "Settled")

  action arm = all {
    ready and not(s.armed) and s.cursor == "Prior",
    record("arm", List(), "Ok", 0, { ...s, armed: true })
  }

  action witness(bytes: str): bool = all {
    ready and armedHead and s.witness == absent,
    record("witness", List(bytes), if (bytes == exact) "Ok" else "Uncertain", 0,
      { ...s, witness: bytes })
  }

  // Modes Old/New represent an ambiguous return with the corresponding
  // durable image. Neither gives the returning caller custody.
  action reserve(who: str, evidence: str, write: str): bool = {
    val actor = if (who == "A") 1 else 2
    val canAdmit = evidence == exact and s.witness == exact
      and s.claim == absent and s.log == absent
    val committed = canAdmit and (write == "Commit" or write == "New")
    val custody = committed and write == "Commit"
    val unknown = canAdmit and (write == "Old" or write == "New")
    val prior = evidence == exact and s.claim != absent and s.witness == exact
    val result =
      if (evidence == "Stale") status("Denied")
      else if (s.witness != exact) "Unrecorded"
      else if (s.claim != absent) { if (prior) "Duplicate" else conflict }
      else if (s.log != absent or evidence != exact) "Unrecorded"
      else if (write == "Quota") status("Quota")
      else if (write == "Busy") status("Busy")
      else if (unknown) status("Unknown")
      else "Committed"
    all {
      ready and armedHead and s.witness != absent,
      canAdmit or write == "Commit",
      record("reserve", List(who, evidence, write), result,
        if (prior) s.session else if (custody) actor else 0,
        if (committed) {
          ...s, claim: "Reserved", session: actor, generation: 1,
          owner: if (custody) actor else 0, admittedId: actor,
          blocked: if (unknown) "Admission" else ""
        } else if (unknown) { ...s, blocked: "Admission" }
        else if (prior and s.owner != 0 and s.owner != actor and s.rival == "") {
          ...s, rival: "Duplicate"
        } else s)
    }
  }

  action lookup(evidence: str): bool = {
    val found = evidence == exact and s.claim != absent and s.witness == exact
    all {
      s.open and armedHead and s.blocked == "Admission",
      record("lookup", List(evidence),
        if (found) "Duplicate" else if (s.log != absent or evidence != exact) "Unrecorded" else "No_Effect",
        if (found) s.session else 0, { ...s, blocked: if (evidence == exact) "" else s.blocked })
    }
  }

  // Append and directory sync are separate. Revalidation never appends an
  // already complete exact record, including bytes surviving a crash.
  action project(write: str): bool = {
    val fresh = s.log == absent
    val durable = write == "Sync" or write == "SyncUnknown"
    val log = if (durable) "Durable" else if (write == "Append") "Unsynced" else "Torn"
    all {
      ready and armedHead and s.witness == exact and s.claim != absent,
      if (fresh) Set("Append", "Torn", "Sync", "SyncUnknown").contains(write)
      else if (s.log == "Unsynced") durable
      else write == "Reuse",
      record("project", List(write),
        if (s.log == "Torn") "Log_Failed"
        else if (write == "Torn") "Torn"
        else if (write == "SyncUnknown" or write == "Append") "Uncertain"
        else "Ok", s.session,
        if (write == "Reuse") s else {
          ...s, log: log, logId: s.session,
          repaired: durable and s.owner == 0,
          projections: if (durable) bump(s.projections) else s.projections,
          blocked: if (write == "SyncUnknown") "Storage" else "",
          owner: if (write == "SyncUnknown") 0 else s.owner
        })
    }
  }

  action activate(evidence: str, write: str): bool = {
    val allowed = evidence == exact and projected
    val unknown = write != "Commit"
    all {
      ready and armedHead and s.claim == "Reserved" and s.owner != 0,
      allowed or not(unknown),
      record("activate", List(evidence, write),
        if (not(allowed)) status("Denied") else if (unknown) status("Unknown") else "Committed",
        s.session,
        if (allowed) {
          ...s, claim: if (write == "Old") s.claim else "Active",
          owner: if (unknown) 0 else s.owner, blocked: if (unknown) "Storage" else ""
        } else s)
    }
  }

  // Classes put one dimension outside its real bound at a time.
  pure def fencePreflight(input: str): bool = {
    val steps = if (input == "StepsOver") stepLimit else stepLimit - 1
    val bytes = if (input == "TextOver") textLimit + 1 else textLimit
    val chars = if (input == "DiscordOver") discordLimit + 1 else discordLimit
    steps < stepLimit and bytes <= textLimit and chars <= discordLimit and input != "Stale"
  }

  action fence(input: str, write: str): bool = {
    // A parser or preflight refusal precedes the journal transaction, even
    // on a repeat. Input value size is checked inside that transaction.
    val preflight = fencePreflight(input) and projected
    val value = if (input == "ValueOver") valueLimit + 1 else valueLimit
    val allowed = preflight and s.attempt == 0 and value <= valueLimit
    val changed = allowed and write != "Old"
    val unknown = allowed and write != "Commit"
    all {
      ready and armedHead and s.claim == "Active" and s.owner != 0,
      allowed or write == "Commit",
      record("fence", List(input, write),
        if (not(preflight)) status("Denied")
        else if (not(allowed)) conflict else if (unknown) status("Unknown") else "Committed",
        s.session,
        if (allowed) {
          ...s, attempt: if (changed) s.session else 0,
          attemptGeneration: if (changed) 1 else 0,
          outcome: if (changed) "Uncertain" else absent,
          proof: if (changed) "Unsettled" else absent,
          issuePhase: if (unknown) absent else "Fenced",
          blocked: if (unknown) "Storage" else "", owner: if (unknown) 0 else s.owner
        } else s)
    }
  }

  action issue(authority: str): bool = {
    val current = authority == "Current"
    all {
      ready and s.issuePhase == "Fenced",
      record("issue", List(authority), if (current) "Entered" else "Cancelled", s.session, {
        ...s, issuePhase: if (current) "Entered" else "Silent",
        callbacks: if (current) bump(s.callbacks) else s.callbacks,
        issueAuthorized: if (current) s.owner == s.session and s.owner != 0
          and s.claim == "Active" and projected and s.attempt == s.session
          and s.attemptGeneration == 1 and s.outcome == "Uncertain" and s.proof == "Unsettled"
          else s.issueAuthorized
      })
    }
  }

  action transport(authority: str): bool = {
    val written = authority == "Current"
    all {
      ready and s.issuePhase == "Entered",
      record("transport", List(authority), if (written) "Posted" else "Cancelled", s.session, {
        ...s, issuePhase: if (written) "Posted" else "Silent",
        posts: if (written) bump(s.posts) else s.posts
      })
    }
  }

  pure def released(image: State, outcome: str): State = {
    ...image, owner: 0, claim: "Released", outcome: outcome, terminalSnapshot: true,
    issuePhase: absent, proof: if (image.attempt == 0) absent else "Settled",
    journalSettled: image.attempt != 0 and (outcome == "Delivered" or outcome == "Rejected")
  }

  action settle(completion: str, ticket: str, write: str): bool = {
    val known = s.issuePhase == "Posted" and ticket == exact
    val outcome = if (known and completion == "Confirmed") "Delivered"
      else if (known and completion == "Refused") "Rejected" else "Uncertain"
    val image = if (write == "Old") s else released(s, outcome)
    all {
      ready and Set("Posted", "Silent").contains(s.issuePhase),
      s.issuePhase == "Posted" or (completion == "Lost" and ticket == exact),
      record("settle", List(completion, ticket, write),
        if (write == "Commit") status(outcome) else status("Unknown"), s.session,
        { ...image, owner: 0, issuePhase: absent,
          blocked: if (write == "Commit") "" else "Storage" })
    }
  }

  action abandon(evidence: str, write: str): bool = {
    val allowed = evidence == exact and projected and s.attempt == 0
    val image = if (allowed and write != "Old") released(s, "No_Effect") else s
    all {
      ready and armedHead and s.owner != 0,
      allowed or write == "Commit",
      record("abandon", List(evidence, write),
        if (not(allowed)) status("Denied")
        else if (write == "Commit") status("No_Effect") else status("Unknown"),
        s.session, if (allowed and write != "Commit") {
          ...image, owner: 0, blocked: "Storage"
        } else image)
    }
  }

  action recover(evidence: str, write: str): bool = {
    val allowed = s.owner == 0 and s.claim != absent and projected
      and s.witness == exact and evidence == exact
    val finishing = allowed and not(terminal)
    val outcome = if (terminal) s.outcome else if (s.attempt == 0) "No_Effect" else "Uncertain"
    all {
      ready and armedHead and s.witness != absent,
      finishing or write == "Commit",
      record("recover", List(evidence, write),
        if (evidence != exact or s.witness != exact) "Unrecorded"
        else if (not(projected) or s.claim == absent) {
          if (s.log != absent) "Unrecorded" else if (s.claim == absent) "No_Effect" else "Log_Failed"
        } else if (s.owner != 0) status("Busy")
        else if (write != "Commit") status("Unknown") else status(outcome),
        if (allowed) s.session else 0,
        if (finishing) {
          val image = if (write == "Old") s else released(s, outcome)
          { ...image, blocked: if (write == "Commit") "" else "Storage" }
        } else if (projected and evidence == exact and s.owner != 0 and s.rival == "Duplicate") {
          ...s, rival: "Busy"
        } else s)
    }
  }

  action crash(bytes: str): bool = {
    val lost = bytes == "LoseUnsynced"
    all {
      s.open,
      not(lost) or s.log == "Unsynced",
      record("crash", List(bytes), "Closed", 0, {
        ...s, open: false, owner: 0, issuePhase: absent,
        log: if (lost) absent else s.log, logId: if (lost) 0 else s.logId, seenChecked: false
      })
    }
  }

  action reopen = all {
    not(s.open),
    record("reopen", List(),
      if (s.blocked == "Admission") "LookupRequired"
      else if (s.witness == conflict or s.log == "Torn") "Log_Failed"
      else if (armedHead and s.claim == absent and s.log != absent) "Unrecorded"
      else if (terminal) s.outcome
      else if (s.attempt != 0) "Uncertain"
      else if (s.claim != absent) s.claim
      else "Idle", s.session,
      { ...s, open: true, blocked: if (s.blocked == "Admission") s.blocked else "" })
  }

  action seen(evidence: str, write: str): bool = {
    val allowed = terminal and projected and s.witness == exact and evidence == exact
    val published = allowed and write != "Old"
    all {
      ready and armedHead and s.log == "Durable",
      allowed or write == "Commit",
      record("seen", List(evidence, write),
        if (not(allowed) or s.seen == conflict) "Unrecorded"
        else if (write != "Commit") status("Unknown")
        else if (s.seen == exact) "Reused" else "Published", s.session,
        if (s.seen == conflict or not(allowed)) s else {
          ...s, seen: if (published) exact else s.seen, seenChecked: published,
          blocked: if (write == "Commit") "" else "Storage"
        })
    }
  }

  action save(evidence: str, write: str): bool = {
    // Exact includes a validated seen chain for this armed head. Separate
    // Marker and Remaining cases deny the final source_commit_allowed gate.
    val proven = terminal and projected and s.witness == exact and s.seen == exact
      and s.seenChecked
    val advance = proven and evidence == exact and write != "Old"
    all {
      ready and armedHead and s.seen != absent,
      (proven and evidence == exact) or write == "Commit",
      record("save", List(evidence, write),
        if (not(proven) or evidence != exact) "Unrecorded"
        else if (write == "Commit") "Ok" else status("Unknown"), s.session,
        {
          ...s, cursor: if (advance) "Candidate" else s.cursor,
          armed: not(advance), promotions: if (advance) bump(s.promotions) else s.promotions,
          handoffProven: if (advance) proven else s.handoffProven,
          blocked: if (write == "Commit") "" else "Storage"
        })
    }
  }

  // The neighboring admission is a different receipt in the same origin.
  // Age is relative to delivered_at for Delivered, terminal_at otherwise.
  action prune(ageClass: str, room: str, write: str): bool = {
    val age = if (ageClass == "Below") retention - 1
      else if (ageClass == "Equal") retention else retention + 1
    val eligible = terminal and s.generation == 1 and age >= retention
      and Set("Delivered", "Rejected", "No_Effect").contains(s.outcome)
      and (s.journalSettled or (s.outcome == "No_Effect" and s.attempt == 0))
    val count = if (room == "Full") claimLimit else claimLimit - 1
    val admitted = count - (if (eligible) 1 else 0) < claimLimit
    val committed = admitted and write != "Old"
    all {
      ready and not(s.otherReceipt) and s.claim != absent and s.owner == 0,
      admitted or write == "Commit",
      record("prune", List(ageClass, room, write),
        if (not(admitted)) status("Quota") else if (write == "Commit") "Committed" else status("Unknown"),
        0,
        if (committed and eligible) {
          ...s, otherReceipt: true, claim: absent, session: 0, generation: 0,
          attempt: 0, attemptGeneration: 0, outcome: absent, proof: absent, terminalSnapshot: false,
          blocked: if (write == "Commit") "" else "Storage"
        } else {
          ...s, otherReceipt: committed,
          blocked: if (write == "Commit") "" else "Storage"
        })
    }
  }

  // Select each argument only in its own operation branch. Actor numbers
  // represent interchangeable handle identities, not admission priority.
  action step = any {
    arm,
    {
      nondet bytes = Set(exact, conflict).oneOf()
      witness(bytes)
    },
    {
      nondet actor = Set("A", "B").oneOf()
      nondet evidence = Set(exact, conflict, "Stale").oneOf()
      nondet write = Set("Commit", "Old", "New", "Quota", "Busy").oneOf()
      reserve(actor, evidence, write)
    },
    {
      nondet evidence = Set(exact, conflict).oneOf()
      lookup(evidence)
    },
    {
      nondet write = Set("Append", "Torn", "Sync", "SyncUnknown", "Reuse").oneOf()
      project(write)
    },
    {
      nondet evidence = Set(exact, conflict, "Stale").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      activate(evidence, write)
    },
    {
      nondet input = Set("Valid", "StepsOver", "ValueOver", "TextOver", "DiscordOver", "Stale").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      fence(input, write)
    },
    {
      nondet authority = Set("Current", "Cancelled").oneOf()
      issue(authority)
    },
    {
      nondet authority = Set("Current", "Cancelled").oneOf()
      transport(authority)
    },
    {
      nondet completion = Set("Confirmed", "Refused", "Lost").oneOf()
      nondet ticket = Set(exact, conflict).oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      settle(completion, ticket, write)
    },
    {
      nondet evidence = Set(exact, conflict).oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      recover(evidence, write)
    },
    {
      nondet evidence = Set(exact, conflict).oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      abandon(evidence, write)
    },
    {
      nondet bytes = Set("Keep", "LoseUnsynced").oneOf()
      crash(bytes)
    },
    reopen,
    {
      nondet evidence = Set(exact, conflict).oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      seen(evidence, write)
    },
    {
      nondet evidence = Set(exact, conflict, "Marker", "Remaining").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      save(evidence, write)
    },
    {
      nondet age = Set("Below", "Equal", "Above").oneOf()
      nondet room = Set("Room", "Full").oneOf()
      nondet write = Set("Commit", "Old", "New").oneOf()
      prune(age, room, write)
    }
  }

  val noWinner = not(row.op == "reopen" and row.result == "Delivered" and s.rival == "Busy" and s.posts == 1)
  val noRepair = not(row.op == "reopen" and row.result == "No_Effect"
    and s.repaired and s.projections == 1 and s.posts == 0)
  val noSilentFence = not(row.op == "reopen" and row.result == "Uncertain"
    and terminal and s.attempt != 0 and s.posts == 0)
  val noLost = not(row.op == "prune" and row.args == List("Equal", "Room", "Commit")
    and row.result == "Committed" and terminal and s.outcome == "Uncertain" and s.posts == 1)
  val noSeenGap = not(row.op == "reopen" and armedHead and s.seen == exact
    and not(s.seenChecked) and s.promotions == 0)
  val noPrunedHead = not(row.op == "reopen" and row.result == "Unrecorded"
    and s.otherReceipt and s.log == "Durable" and s.posts == 1 and armedHead)

  // Name completed prefixes to keep each then/expect tree shallow in the
  // Rust evaluator input. Extend each prefix on the left to keep every
  // transition and assertion at its original point in the history.
  action testWitnessed = init.then(arm).then(witness(exact))
  action testReserved = testWitnessed.then(reserve("A", exact, "Commit"))
  action testProjected = testReserved.then(project("Sync"))
  action testActive = testProjected.then(activate(exact, "Commit"))
  action testFenced = testActive.then(fence("Valid", "Commit"))
  action testPosted = testFenced.then(issue("Current")).then(transport("Current"))
  action testDelivered = testPosted.then(settle("Confirmed", exact, "Commit"))

  action raceProjected = testWitnessed
    .then(reserve("B", exact, "Busy")).expect(row.result == "Busy" and s.session == 0)
    .then(reserve("A", exact, "Commit"))
    .then(reserve("B", exact, "Commit")).expect(row.result == "Duplicate" and row.id == 1 and s.owner == 1)
    .then(reserve("B", conflict, "Commit")).expect(row.result == conflict and row.id == 0)
    .then(project("Sync"))

  run race_run = raceProjected
    .then(recover(exact, "Commit")).expect(row.result == "Busy")
    .then(project("Reuse")).expect(row.result == "Ok")
    .then(activate(exact, "Commit")).then(fence("Valid", "Commit"))
    .then(issue("Current")).then(transport("Current"))
    .then(settle("Confirmed", exact, "Commit")).expect(row.result == "Ok" and s.outcome == "Delivered")
    .then(crash("Keep")).then(reopen)
    .expect(safe and not(noWinner) and s.callbacks == 1 and s.owner == 0)

  action repairLocated = testWitnessed
    .then(reserve("A", exact, "Old")).expect(row.result == "Uncertain" and s.claim == absent)
    .then(lookup(exact)).expect(row.result == "No_Effect")
    .then(reserve("B", exact, "New")).expect(row.result == "Uncertain" and s.owner == 0)
    .then(crash("Keep")).then(reopen).expect(row.result == "LookupRequired")
    .then(lookup(exact)).expect(row.result == "Duplicate" and row.id == 2)

  run repair_run = repairLocated
    .then(project("Append")).then(crash("Keep")).then(reopen)
    .then(project("Sync")).then(project("Reuse"))
    .then(recover(exact, "Commit")).expect(row.result == "Ok" and s.outcome == "No_Effect")
    .then(crash("Keep")).then(reopen)
    .expect(safe and not(noRepair) and s.callbacks == 0)

  run cancel_run = testFenced
    .then(issue("Current")).then(transport("Cancelled")).expect(s.callbacks == 1 and s.posts == 0)
    .then(crash("Keep")).then(reopen)
    .then(recover(exact, "Commit")).expect(row.result == "Ok" and s.outcome == "Uncertain" and not(s.journalSettled))
    .then(crash("Keep")).then(reopen)
    .expect(safe and not(noSilentFence) and s.callbacks == 1 and s.posts == 0)

  action lostRecovered = testPosted
    .then(settle("Lost", exact, "Old")).expect(row.result == "Uncertain" and s.proof == "Unsettled")
    .then(crash("Keep")).then(reopen).expect(row.result == "Uncertain" and s.posts == 1)
    .then(recover(exact, "Commit")).expect(row.result == "Ok" and s.outcome == "Uncertain" and not(s.journalSettled))

  run lost_run = lostRecovered
    .then(crash("Keep")).then(reopen)
    .then(prune("Equal", "Room", "Commit"))
    .expect(safe and not(noLost) and s.session == 1 and s.attempt == 1
      and s.proof == "Settled" and not(s.journalSettled) and s.otherReceipt and s.posts == 1)

  action prefixReopened = testPosted.then(settle("Refused", exact, "Commit"))
    .then(seen(exact, "Commit")).expect(row.result == "Published" and s.cursor == "Prior" and s.journalSettled)
    .then(crash("Keep")).then(reopen).expect(not(noSeenGap))

  run prefix_run = prefixReopened
    .then(seen(conflict, "Commit")).expect(row.result == "Unrecorded" and not(s.seenChecked))
    .then(seen(exact, "Commit")).expect(row.result == "Reused")
    .then(save("Marker", "Commit")).expect(s.cursor == "Prior")
    .then(save("Remaining", "Commit")).expect(s.cursor == "Prior")
    .then(save(exact, "Commit"))
    .expect(safe and s.cursor == "Candidate" and s.promotions == 1 and s.outcome == "Rejected")

  run prune_run = testDelivered
    .then(prune("Below", "Full", "Commit"))
    .expect(row.result == "Full" and terminal and s.journalSettled and not(s.otherReceipt))
    .then(prune("Equal", "Full", "Commit"))
    .expect(safe and row.result == "Committed" and pruned and s.journalSettled and not(terminal))
    .then(crash("Keep")).then(reopen)
    .expect(safe and not(noPrunedHead) and s.journalSettled and not(terminal))
    .then(reserve("B", exact, "Commit"))
    .expect(safe and row.result == "Unrecorded" and row.id == 0 and pruned and s.journalSettled
      and s.cursor == "Prior" and s.promotions == 0 and s.posts == 1 and s.projections == 1)

  // A model-only control leaves the six exported named traces unchanged.
  run no_effect_retention_test = testProjected.then(abandon(exact, "Commit"))
    .expect(safe and terminal and s.outcome == "No_Effect" and not(s.journalSettled))
    .then(prune("Equal", "Full", "Commit"))
    .expect(safe and row.result == "Committed" and pruned and not(terminal) and not(s.journalSettled))
    .then(crash("Keep")).then(reopen)
    .expect(safe and row.result == "Unrecorded" and not(s.journalSettled))

  // These controls run separately, without ITF export. Keep the six _run
  // witnesses and no_effect_retention_test above intact.
  pure def activeImage(phase: str, callbacks: int, posts: int): State = {
    open: true, blocked: "", armed: true, witness: exact,
    claim: "Active", session: 1, generation: 1, owner: 1,
    log: "Durable", logId: 1, attempt: if (phase == absent) 0 else 1,
    attemptGeneration: if (phase == absent) 0 else 1,
    outcome: if (phase == absent) absent else "Uncertain",
    proof: if (phase == absent) absent else "Unsettled",
    journalSettled: false, terminalSnapshot: false, issuePhase: phase,
    seen: absent, seenChecked: false, cursor: "Prior", otherReceipt: false,
    admittedId: 1, projections: 1, callbacks: callbacks, posts: posts,
    promotions: 0, rival: "", repaired: false, issueAuthorized: callbacks != 0, handoffProven: false
  }

  val unfenced = s == activeImage(absent, 0, 0)
  val parkedFence = s == activeImage("Fenced", 0, 0)

  action precedenceFenced = testActive
    .then(fence("StepsOver", "Commit")).expect(row.result == "Stopped" and row.id == 1 and unfenced)
    .then(fence("Stale", "Commit")).expect(row.result == "Stopped" and row.id == 1 and unfenced)
    .then(fence("TextOver", "Commit")).expect(row.result == "Stopped" and row.id == 1 and unfenced)
    .then(fence("DiscordOver", "Commit")).expect(row.result == "Stopped" and row.id == 1 and unfenced)
    .then(fence("ValueOver", "Commit")).expect(row.result == conflict and row.id == 1 and unfenced)
    .then(fence("Valid", "Commit")).expect(row.result == "Committed" and row.id == 1 and parkedFence)

  run fence_precedence_test = precedenceFenced
    .then(fence("StepsOver", "Commit")).expect(row.result == "Stopped" and row.id == 1 and parkedFence)
    .then(fence("Stale", "Commit")).expect(row.result == "Stopped" and row.id == 1 and parkedFence)
    .then(fence("TextOver", "Commit")).expect(row.result == "Stopped" and row.id == 1 and parkedFence)
    .then(fence("DiscordOver", "Commit")).expect(row.result == "Stopped" and row.id == 1 and parkedFence)
    .then(fence("ValueOver", "Commit")).expect(row.result == conflict and row.id == 1 and parkedFence)
    .then(fence("Valid", "Commit")).expect(safe and row.result == conflict and row.id == 1 and parkedFence)

  run abandon_posted_test = testFenced
    .then(abandon(exact, "Commit")).expect(row.result == "Stopped" and row.id == 1 and parkedFence)
    .then(issue("Current"))
    .then(abandon(exact, "Commit"))
    .expect(row.result == "Stopped" and row.id == 1 and s == activeImage("Entered", 1, 0))
    .then(transport("Current"))
    .then(abandon(exact, "Commit"))
    .expect(row.result == "Stopped" and row.id == 1 and s == activeImage("Posted", 1, 1))
    .then(settle("Confirmed", exact, "Commit"))
    .expect(safe and row.result == "Ok" and terminal and s.outcome == "Delivered"
      and s.owner == 0 and s.journalSettled and s.callbacks == 1 and s.posts == 1)

  run abandon_silent_test = testFenced.then(issue("Current")).then(transport("Cancelled"))
    .then(abandon(exact, "Commit"))
    .expect(row.result == "Stopped" and row.id == 1 and s == activeImage("Silent", 1, 0))
    .then(settle("Lost", exact, "Commit"))
    .expect(safe and row.result == "Ok" and terminal and s.outcome == "Uncertain"
      and s.owner == 0 and not(s.journalSettled) and s.callbacks == 1 and s.posts == 0)

  run abandon_pre_fence_test = testActive
    .then(abandon(conflict, "Commit")).expect(row.result == "Stopped" and row.id == 1 and unfenced)
    .then(abandon(exact, "Commit"))
    .expect(safe and row.result == "Ok" and row.id == 1 and terminal and s.outcome == "No_Effect"
      and s.attempt == 0 and s.proof == absent and not(s.journalSettled) and s.owner == 0)

  val tornReceipt = s.claim == "Reserved" and s.session == 1 and s.log == "Torn"
    and s.logId == 1 and s.projections == 0 and s.attempt == 0 and not(s.journalSettled)
    and s.armed and s.cursor == "Prior" and s.callbacks == 0 and s.posts == 0

  run torn_committed_admission_test = testReserved
    .then(project("Torn")).expect(row.result == "Torn" and row.id == 1 and tornReceipt and s.owner == 1 and ready)
    .then(project("Reuse")).expect(row.result == "Log_Failed" and tornReceipt and s.owner == 1)
    .then(activate(exact, "Commit")).expect(row.result == "Stopped" and tornReceipt and s.owner == 1)
    .then(abandon(exact, "Commit")).expect(row.result == "Stopped" and tornReceipt and s.owner == 1)
    .then(crash("Keep")).then(reopen).expect(row.result == "Log_Failed" and tornReceipt and s.owner == 0)
    .then(project("Reuse")).expect(safe and row.result == "Log_Failed" and tornReceipt and s.owner == 0)

  // The inputs and zero-based row indices mirror archived reply/sim/0.
  // Row 20 has the amended result. Retain the original ITF separately.
  action archivedFirstConflict = init.then(arm).then(crash("Keep")).then(reopen)
    .then(witness(exact)).then(crash("Keep")).then(reopen)
    .then(reserve("A", conflict, "Commit")).expect(row.result == "Unrecorded" and row.id == 0)

  action archivedSecondConflict = archivedFirstConflict
    .then(crash("Keep")).then(reopen).then(crash("Keep")).then(reopen)
    .then(reserve("A", conflict, "Commit")).expect(row.result == "Unrecorded" and row.id == 0)

  action archivedLocated = archivedSecondConflict
    .then(crash("Keep")).then(reopen)
    .then(reserve("A", exact, "New"))
    .expect(row.result == "Uncertain" and row.id == 0 and s.blocked == "Admission" and s.owner == 0)
    .then(lookup(exact)).expect(row.result == "Duplicate" and row.id == 1 and s.owner == 0)

  action archivedTorn = archivedLocated
    .then(recover(conflict, "Commit")).expect(row.result == "Unrecorded")
    .then(crash("Keep")).then(reopen).expect(row.result == "Reserved" and s.owner == 0)
    .then(project("Torn")).expect(row.result == "Torn" and row.id == 1 and tornReceipt and s.owner == 0 and ready)

  action archivedNeighborAdmitted = archivedTorn
    .then(recover(exact, "Commit")).expect(row.result == "Unrecorded" and tornReceipt)
    .then(reserve("A", "Stale", "Commit")).expect(row.result == "Stopped")
    .then(reserve("A", conflict, "Commit")).expect(row.result == conflict)
    .then(prune("Equal", "Room", "Commit")).expect(row.result == "Committed" and tornReceipt and s.otherReceipt)

  action archivedDuplicate = archivedNeighborAdmitted
    .then(recover(conflict, "Commit")).then(recover(conflict, "Commit"))
    .then(project("Reuse")).expect(row.result == "Log_Failed")
    .then(reserve("A", exact, "Commit")).expect(row.result == "Duplicate" and row.id == 1 and s.owner == 0)

  action archivedReuseFailures = archivedDuplicate
    .then(project("Reuse")).expect(row.result == "Log_Failed")
    .then(project("Reuse")).expect(row.result == "Log_Failed")
    .then(recover(exact, "Commit"))
    .then(project("Reuse")).expect(row.result == "Log_Failed")
    .then(recover(conflict, "Commit"))
    .then(project("Reuse")).expect(row.result == "Log_Failed")

  action archivedSecondFailedReopen = archivedReuseFailures
    .then(recover(exact, "Commit")).then(recover(exact, "Commit")).then(recover(conflict, "Commit"))
    .then(crash("Keep")).then(reopen).expect(row.result == "Log_Failed")
    .then(recover(exact, "Commit")).then(reserve("A", "Stale", "Commit"))
    .then(crash("Keep")).then(reopen).expect(row.result == "Log_Failed")

  action archivedFourthFailedReopen = archivedSecondFailedReopen
    .then(project("Reuse")).then(recover(exact, "Commit"))
    .then(crash("Keep")).then(reopen).expect(row.result == "Log_Failed")
    .then(project("Reuse")).then(recover(exact, "Commit"))
    .then(crash("Keep")).then(reopen).expect(row.result == "Log_Failed")

  run torn_archived_inputs_test = archivedFourthFailedReopen
    .then(reserve("A", conflict, "Commit")).then(recover(conflict, "Commit"))
    .then(crash("Keep")).then(reopen).expect(row.result == "Log_Failed")
    .then(reserve("B", conflict, "Commit"))
    .then(crash("Keep")).then(reopen).expect(row.result == "Log_Failed")
    .then(reserve("B", "Stale", "Commit")).then(reserve("B", conflict, "Commit"))
    .expect(safe and row.result == conflict and tornReceipt and s.owner == 0 and s.otherReceipt)

  run archived_torn_boundary_test = archivedLocated
    .expect(row == { op: "lookup", args: List(exact), result: "Duplicate", id: 1 }
      and s.claim == "Reserved" and s.owner == 0 and s.log == absent and ready)
    .then(recover(conflict, "Commit")).then(crash("Keep")).then(reopen)
    .then(project("Torn"))
    .expect(safe and row == { op: "project", args: List("Torn"), result: "Torn", id: 1 }
      and tornReceipt and s.owner == 0 and ready and not(s.otherReceipt))

  run fenced_refusal_boundary_test = precedenceFenced
    .then(fence("StepsOver", "Commit"))
    .expect(row == { op: "fence", args: List("StepsOver", "Commit"), result: "Stopped", id: 1 }
      and parkedFence)
    .then(fence("Valid", "Commit"))
    .expect(safe and row == { op: "fence", args: List("Valid", "Commit"), result: conflict, id: 1 }
      and parkedFence)

  run reserve_old_image_test = testWitnessed.then(reserve("A", exact, "Old"))
    .expect(row.result == "Uncertain" and row.id == 0 and s.blocked == "Admission"
      and s.claim == absent and s.session == 0 and s.admittedId == 0 and s.owner == 0 and s.log == absent)
    .then(crash("Keep")).then(reopen).expect(row.result == "LookupRequired")
    .then(lookup(exact)).expect(row.result == "No_Effect" and row.id == 0 and s.owner == 0)
    .then(reserve("B", exact, "Commit"))
    .expect(safe and row.result == "Committed" and row.id == 2 and s.owner == 2 and s.admittedId == 2)

  run reserve_new_image_test = testWitnessed.then(reserve("A", exact, "New"))
    .expect(row.result == "Uncertain" and row.id == 0 and s.blocked == "Admission"
      and s.claim == "Reserved" and s.session == 1 and s.admittedId == 1 and s.owner == 0 and s.log == absent)
    .then(crash("Keep")).then(reopen).expect(row.result == "LookupRequired")
    .then(lookup(exact))
    .expect(safe and row.result == "Duplicate" and row.id == 1 and s.claim == "Reserved"
      and s.owner == 0 and s.attempt == 0 and s.callbacks == 0 and s.posts == 0)

  run project_resync_test = testReserved.then(project("Append"))
    .expect(row.result == "Uncertain" and row.id == 1 and ready
      and s.log == "Unsynced" and s.logId == 1 and s.projections == 0 and s.owner == 1)
    .then(crash("Keep")).then(reopen).expect(row.result == "Reserved" and s.log == "Unsynced")
    .then(project("SyncUnknown"))
    .expect(row.result == "Uncertain" and row.id == 1 and s.blocked == "Storage"
      and projected and s.projections == 1 and s.owner == 0)
    .then(crash("Keep")).then(reopen).then(project("Reuse"))
    .expect(safe and row.result == "Ok" and row.id == 1 and projected and s.repaired and s.projections == 1)

  run project_lost_append_test = testReserved.then(project("Append"))
    .then(crash("LoseUnsynced")).then(reopen)
    .expect(row.result == "Reserved" and s.log == absent and s.logId == 0 and s.projections == 0)
    .then(project("Sync"))
    .expect(safe and row.result == "Ok" and row.id == 1 and projected and s.repaired and s.projections == 1)

  val failedWrite = safe and row.result == "Uncertain" and s.blocked == "Storage" and s.owner == 0
  val noAttempt = s.attempt == 0 and s.attemptGeneration == 0 and s.proof == absent
    and not(s.journalSettled) and s.callbacks == 0 and s.posts == 0
  val noIssuedAttempt = s.attempt == 1 and s.attemptGeneration == 1 and s.outcome == "Uncertain"
    and s.proof == "Unsettled" and not(s.journalSettled) and s.callbacks == 0 and s.posts == 0
  val releasedNoEffect = terminal and s.outcome == "No_Effect" and noAttempt
  val releasedUncertain = terminal and s.outcome == "Uncertain" and s.proof == "Settled" and not(s.journalSettled)

  run activate_old_image_test = testProjected.then(activate(exact, "Old"))
    .expect(failedWrite and row.id == 1 and s.claim == "Reserved" and projected and noAttempt)
    .then(crash("Keep")).then(reopen)
    .expect(safe and row.result == "Reserved" and s.owner == 0 and noAttempt)

  run activate_new_image_test = testProjected.then(activate(exact, "New"))
    .expect(failedWrite and row.id == 1 and s.claim == "Active" and projected and noAttempt)
    .then(crash("Keep")).then(reopen)
    .expect(safe and row.result == "Active" and s.owner == 0 and noAttempt)

  run fence_old_image_test = testActive.then(fence("Valid", "Old"))
    .expect(failedWrite and row.id == 1 and s.claim == "Active" and s.issuePhase == absent and noAttempt)
    .then(crash("Keep")).then(reopen).then(recover(exact, "Commit"))
    .expect(safe and row.result == "Ok" and releasedNoEffect)

  run fence_new_image_test = testActive.then(fence("Valid", "New"))
    .expect(failedWrite and row.id == 1 and s.claim == "Active" and s.issuePhase == absent and noIssuedAttempt)
    .then(crash("Keep")).then(reopen).then(recover(exact, "Commit"))
    .expect(safe and row.result == "Ok" and releasedUncertain and s.callbacks == 0 and s.posts == 0)

  run settle_old_image_test = testPosted.then(settle("Confirmed", exact, "Old"))
    .expect(failedWrite and row.id == 1 and s.claim == "Active" and s.issuePhase == absent
      and s.outcome == "Uncertain" and s.proof == "Unsettled" and not(s.journalSettled) and s.posts == 1)
    .then(crash("Keep")).then(reopen).then(recover(exact, "Commit"))
    .expect(safe and row.result == "Ok" and releasedUncertain and s.callbacks == 1 and s.posts == 1)

  run settle_new_image_test = testPosted.then(settle("Confirmed", exact, "New"))
    .expect(failedWrite and row.id == 1 and terminal and s.outcome == "Delivered" and s.journalSettled and s.posts == 1)
    .then(crash("Keep")).then(reopen).expect(row.result == "Delivered")
    .then(recover(exact, "Commit"))
    .expect(safe and row.result == "Ok" and terminal and s.outcome == "Delivered"
      and s.journalSettled and s.callbacks == 1 and s.posts == 1)

  run recover_old_image_test = testFenced.then(crash("Keep")).then(reopen).then(recover(exact, "Old"))
    .expect(failedWrite and row.id == 1 and s.claim == "Active" and not(s.terminalSnapshot) and noIssuedAttempt)
    .then(crash("Keep")).then(reopen).then(recover(exact, "Commit"))
    .expect(safe and row.result == "Ok" and releasedUncertain and s.callbacks == 0 and s.posts == 0)

  run recover_new_image_test = testFenced.then(crash("Keep")).then(reopen).then(recover(exact, "New"))
    .expect(failedWrite and row.id == 1 and releasedUncertain and s.callbacks == 0 and s.posts == 0)
    .then(crash("Keep")).then(reopen).then(recover(exact, "Commit"))
    .expect(safe and row.result == "Ok" and releasedUncertain and s.callbacks == 0 and s.posts == 0)

  run abandon_old_image_test = testProjected.then(abandon(exact, "Old"))
    .expect(failedWrite and row.id == 1 and s.claim == "Reserved" and not(s.terminalSnapshot) and noAttempt)
    .then(crash("Keep")).then(reopen).then(recover(exact, "Commit"))
    .expect(safe and row.result == "Ok" and releasedNoEffect)

  run abandon_new_image_test = testProjected.then(abandon(exact, "New"))
    .expect(failedWrite and row.id == 1 and releasedNoEffect)
    .then(crash("Keep")).then(reopen).expect(row.result == "No_Effect")
    .then(recover(exact, "Commit"))
    .expect(safe and row.result == "Ok" and releasedNoEffect)

  run prune_old_image_test = testDelivered.then(prune("Equal", "Full", "Old"))
    .expect(failedWrite and row.id == 0 and terminal and s.outcome == "Delivered"
      and s.attempt == 1 and s.journalSettled and not(s.otherReceipt))
    .then(crash("Keep")).then(reopen).expect(row.result == "Delivered")
    .then(prune("Equal", "Full", "Commit"))
    .expect(safe and row.result == "Committed" and pruned and not(terminal) and s.journalSettled)

  run prune_new_image_test = testDelivered.then(seen(exact, "Commit")).then(prune("Equal", "Full", "New"))
    .expect(failedWrite and row.id == 0 and pruned and not(terminal) and s.journalSettled and s.otherReceipt)
    .then(crash("Keep")).then(reopen).expect(row.result == "Unrecorded")
    .then(seen(exact, "Commit")).expect(row.result == "Unrecorded" and s.seen == exact and not(s.seenChecked))
    .then(save(exact, "Commit")).expect(row.result == "Unrecorded" and s.cursor == "Prior" and s.promotions == 0)
    .then(reserve("B", exact, "Commit"))
    .expect(safe and row.result == "Unrecorded" and row.id == 0 and pruned and s.journalSettled
      and s.projections == 1 and s.posts == 1)

  run seen_old_image_test = testDelivered.then(seen(exact, "Old"))
    .expect(failedWrite and row.id == 1 and terminal and s.seen == absent and not(s.seenChecked) and s.cursor == "Prior")
    .then(crash("Keep")).then(reopen).then(seen(exact, "Commit"))
    .expect(safe and row.result == "Published" and s.seen == exact and s.seenChecked and s.cursor == "Prior")

  run seen_new_image_test = testDelivered.then(seen(exact, "New"))
    .expect(failedWrite and row.id == 1 and terminal and s.seen == exact and s.cursor == "Prior")
    .then(crash("Keep")).then(reopen).then(save(exact, "Commit"))
    .expect(row.result == "Unrecorded" and s.seen == exact and not(s.seenChecked) and s.cursor == "Prior")
    .then(seen(exact, "Commit"))
    .expect(safe and row.result == "Reused" and s.seen == exact and s.seenChecked and s.cursor == "Prior")

  run save_old_image_test = testDelivered.then(seen(exact, "Commit")).then(save(exact, "Old"))
    .expect(failedWrite and row.id == 1 and armedHead and s.promotions == 0 and not(s.handoffProven))
    .then(crash("Keep")).then(reopen).then(seen(exact, "Commit")).then(save(exact, "Commit"))
    .expect(safe and row.result == "Ok" and s.cursor == "Candidate" and s.promotions == 1 and s.handoffProven)

  run save_new_image_test = testDelivered.then(seen(exact, "Commit")).then(save(exact, "New"))
    .expect(failedWrite and row.id == 1 and s.cursor == "Candidate" and s.promotions == 1 and s.handoffProven)
    .then(crash("Keep")).then(reopen)
    .expect(safe and row.result == "Delivered" and s.cursor == "Candidate" and not(s.armed)
      and s.promotions == 1 and s.handoffProven)
}
