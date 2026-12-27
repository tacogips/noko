// RunCustody.qnt models the host tickets and authenticated report separately.
// One task under decide and answer: every choice, stale version, wrong fence,
// busy lease, pending reservation, missing evidence, unverified handover, refused
// schema, overflow and replay. SQLite is not modelled. The replay program runs
// the same inputs through the Odin decisions.
module TaskCommand {
  type Gate = { step: str, execution: str, accepted: bool }
  type Evidence = { rows: List[Gate], sound: bool, outcome: bool, verified: bool, openFinding: bool }
  type World = { state: str, version: int, expected: int, fence: int, superseded: int, busy: bool, reserved: bool, evidence: bool, records: Evidence, cancel: bool, handover: bool, schema: bool, writes: int, reason: str }
  type Input = { op: str }

  var w: World
  var inp: Input

  pure val COUNTER_LIMIT = 9223372036854775807

  pure def target(choice: str): str =
    if (choice == "accept") "succeeded" else if (choice == "reject") "failed" else "scheduled"

  pure def verdict(o: World, choice: str): str =
    if (choice == "cancel")
      (if (o.version != o.expected) "Version_Conflict" else if (o.cancel) "Cancellation_Pending" else "None")
    else if (o.state != "needsDecision") "Not_Deciding"
    else if (o.version != o.expected) "Version_Conflict"
    else if (o.superseded != o.fence) "Superseded_Attempt"
    else if (o.busy) "Attempt_Busy"
    else if (o.reserved) "Reservation_Pending"
    else if (o.cancel) "Cancellation_Pending"
    else if (and { choice == "accept", not(o.evidence) }) "Completion_Unmet"
    else if (o.version >= COUNTER_LIMIT) "Version_Overflow"
    else "None"

  pure def answerVerdict(o: World): str =
    if (not(o.handover)) "Handover_Unavailable"
    else if (not(o.schema)) "Answer_Mismatch"
    else if (o.state != "waiting") "Version_Conflict"
    else if (o.version >= COUNTER_LIMIT) "Version_Overflow"
    else "None"

  pure def settle(o: World, choice: str): World = {
    val reason = verdict(o, choice)
    if (reason != "None") { ...o, reason: reason }
    else if (choice == "cancel") { ...o, cancel: true, writes: o.writes + 1, reason: reason }
    else { ...o, state: target(choice), version: o.version + 1, writes: o.writes + 1, reason: reason }
  }

  pure def reply(o: World): World = {
    val reason = answerVerdict(o)
    if (reason != "None") { ...o, reason: reason }
    else { ...o, state: "scheduled", version: o.version + 1, reserved: true, writes: o.writes + 1, reason: reason }
  }

  pure val acceptedGate: Gate = { step: "s", execution: "e", accepted: true }

  pure def clear(facts: Evidence): bool = {
    val latest = facts.rows.nth(facts.rows.length() - 1)
    and { facts.sound, facts.outcome, facts.verified, not(facts.openFinding),
          latest.step == "s", latest.execution == "e", latest.accepted }
  }

  pure def record(o: World, facts: Evidence): World =
    { ...o, records: facts, evidence: clear(facts), reason: "None" }

  pure def decideStep(o: World, i: Input): World =
    if (i.op == "stale") { ...o, expected: if (o.expected > 0) o.expected - 1 else o.expected, reason: "None" }
    else if (i.op == "wrongFence") { ...o, superseded: o.fence - 1, reason: "None" }
    else if (i.op == "busy") { ...o, busy: true, reason: "None" }
    else if (i.op == "reserve") { ...o, reserved: true, reason: "None" }
    else if (i.op == "dropEvidence") record(o, { ...o.records, outcome: false })
    else if (i.op == "appendRejected") record(o, { ...o.records, rows: o.records.rows.append({ ...acceptedGate, accepted: false }) })
    else if (i.op == "appendAccepted") record(o, { ...o.records, rows: o.records.rows.append(acceptedGate) })
    else if (i.op == "wrongGateStep") record(o, {
      ...o.records, sound: false, rows: o.records.rows.append({ ...acceptedGate, step: "other" })
    })
    else if (i.op == "wrongGateExecution") record(o, {
      ...o.records, rows: o.records.rows.append({ ...acceptedGate, execution: "old" })
    })
    else if (i.op == "poisonGate") record(o, { ...o.records, sound: false })
    else if (i.op == "failVerification") record(o, { ...o.records, verified: false })
    else if (i.op == "openFinding") record(o, { ...o.records, openFinding: true })
    else if (i.op == "exhaust") { ...o, version: COUNTER_LIMIT, expected: COUNTER_LIMIT, reason: "None" }
    else if (i.op == "park") { ...o, state: "waiting", reason: "None" }
    else if (i.op == "breakHandover") { ...o, handover: false, reason: "None" }
    else if (i.op == "refuseSchema") { ...o, schema: false, reason: "None" }
    else if (i.op == "answer") reply(o)
    else if (i.op == "startAfterAnswer") {
      ...o, reason: if (o.reserved) "Reservation_Pending" else "Rerun_Required"
    }
    else settle(o, i.op)

  pure val start: World = { state: "needsDecision", version: 3, expected: 3, fence: 2, superseded: 2, busy: false, reserved: false, evidence: true,
    records: { rows: List(acceptedGate), sound: true, outcome: true, verified: true, openFinding: false }, cancel: false, handover: true, schema: true, writes: 0, reason: "None" }

  action init = all { w' = start, inp' = { op: "init" } }

  action perform(name: str): bool = all { w' = decideStep(w, { op: name }), inp' = { op: name } }

  action step = {
    nondet verb = Set("accept", "reject", "rerun", "cancel", "answer", "stale", "wrongFence", "busy", "reserve", "dropEvidence", "exhaust", "park", "breakHandover", "refuseSchema", "appendRejected",
                          "appendAccepted", "wrongGateStep", "wrongGateExecution", "poisonGate",
                          "failVerification", "openFinding").oneOf()
    perform(verb)
  }

  // Parking again lets a decision and an answer alternate, so writes are bounded
  // by the version steps taken and one cancellation.
  val safe = and {
    w.fence == 2,
    (inp.op != "accept" or w.reason != "None") or clear(w.records),
    w.writes >= 0,
    w.version >= COUNTER_LIMIT or w.writes <= w.version - 2,
  }

  run accept_run = init.then(perform("accept")).then(perform("accept")).then(perform("reject"))
  run reject_run = init.then(perform("dropEvidence")).then(perform("reject"))
  run rerun_run = init.then(perform("rerun")).then(perform("rerun"))
  run cancel_run = init.then(perform("cancel")).then(perform("cancel")).then(perform("accept"))
  run stale_run = init.then(perform("stale")).then(perform("accept")).then(perform("cancel"))
  run wrong_fence_run = init.then(perform("wrongFence")).then(perform("accept")).then(perform("rerun"))
  run busy_run = init.then(perform("busy")).then(perform("reject"))
  run reserved_run = init.then(perform("reserve")).then(perform("rerun"))
  run evidence_run = init.then(perform("dropEvidence")).then(perform("accept")).then(perform("reject"))
  run overflow_run = init.then(perform("exhaust")).then(perform("rerun"))
  run answer_run = init.then(perform("park")).then(perform("answer")).then(perform("answer"))
  run answer_has_no_start_authority_run = init.then(perform("park")).then(perform("answer"))
    .then(perform("startAfterAnswer")).expect(w.reserved and w.writes == 1 and w.state == "scheduled"
      and w.fence == 2 and w.reason == "Reservation_Pending")
  run answer_handover_run = init.then(perform("park")).then(perform("breakHandover")).then(perform("answer"))
  run answer_schema_run = init.then(perform("park")).then(perform("refuseSchema")).then(perform("answer"))
  run answer_overflow_run = init.then(perform("exhaust")).then(perform("park")).then(perform("answer"))
  run answer_deciding_run = init.then(perform("answer"))
  run latest_record_run = init.then(perform("appendRejected")).then(perform("accept"))
  run record_recovery_run = init.then(perform("appendRejected")).then(perform("accept"))
    .then(perform("appendAccepted")).then(perform("accept")).then(perform("accept"))
  run corrupt_record_run = init.then(perform("poisonGate")).then(perform("appendAccepted")).then(perform("accept"))
  run wrong_step_run = init.then(perform("wrongGateStep")).then(perform("appendAccepted")).then(perform("accept"))
  run wrong_execution_run = init.then(perform("wrongGateExecution")).then(perform("accept"))
  run failed_verification_run = init.then(perform("failVerification")).then(perform("accept"))
  run open_finding_run = init.then(perform("openFinding")).then(perform("accept"))
}
