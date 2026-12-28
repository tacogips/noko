// One bounded job, one occurrence, and a one-shot decision. The external
// consumer replays the same inputs through the public domain transitions.
module topic_jobs {
  type Input = { op: str, base: int, grant: int, delivery: int }
  type Row = {
    stage: str, result: str, policy: int, bound: int, schedule: int,
    generation: int, active: bool, memory: int, pinned: int, pinnedGen: int,
    starts: int, feedback: int, choice: str, winner: int, decisions: int
  }

  var input: Input
  var row: Row

  pure def command(op: str, base: int, grant: int, delivery: int): Input =
    { op: op, base: base, grant: grant, delivery: delivery }

  pure val initial: Row = {
    stage: "Invalid", result: "None", policy: 1, bound: 1, schedule: 1,
    generation: 1, active: true, memory: 5, pinned: 0, pinnedGen: 0,
    starts: 0, feedback: 0, choice: "Pending", winner: 0, decisions: 0
  }

  action init = all { input' = command("init", 0, 0, 0), row' = initial }

  pure def refuse(s: Row, reason: str): Row = { ...s, result: reason }
  pure def permitted(s: Row, i: Input): bool =
    s.active and s.policy == s.bound and s.generation == i.grant

  pure def decide(s: Row, i: Input): Row =
    if (i.op == "pause") { ...s, policy: s.policy + 1, active: false, result: "None" }
    else if (i.op == "resume") { ...s, policy: s.policy + 1, active: true, result: "None" }
    else if (i.op == "rebind") {
      if (not(s.active)) refuse(s, "Denied")
      else { ...s, bound: s.policy, generation: s.generation + 1, result: "None",
             stage: if (s.stage == "Queued") "Skipped" else s.stage }
    }
    else if (i.op == "run") {
      if (not(permitted(s, i))) refuse(s, "Denied")
      else if (s.stage != "Invalid") {
        if (i.base == s.pinned) refuse(s, "None") else refuse(s, "Conflict")
      }
      else if (i.base != s.schedule) refuse(s, "Conflict")
      else { ...s, stage: "Queued", result: "None", pinned: s.schedule, pinnedGen: s.generation }
    }
    else if (i.op == "claim") {
      if (s.stage == "Invalid") refuse(s, "Missing")
      else if (s.stage != "Queued") refuse(s, "Conflict")
      else if (not(permitted(s, i)) or s.generation != s.pinnedGen or s.schedule != s.pinned)
        { ...s, stage: "Skipped", result: "None" }
      else { ...s, stage: "Claimed", result: "None" }
    }
    else if (i.op == "start") {
      if (s.stage == "Invalid") refuse(s, "Missing")
      else if (s.stage != "Claimed") refuse(s, "Conflict")
      else if (not(permitted(s, i)) or s.pinned != s.schedule or s.pinnedGen != s.generation) refuse(s, "Denied")
      else { ...s, stage: "Dispatched", result: "None", starts: s.starts + 1 }
    }
    else if (i.op == "finish") {
      if (s.stage == "Invalid") refuse(s, "Missing")
      else if (s.stage != "Dispatched") refuse(s, "Conflict")
      else { ...s, stage: "Finished", result: "None" }
    }
    else if (i.op == "feedback") {
      if (not(permitted(s, i))) refuse(s, "Denied")
      else if (s.stage == "Invalid") refuse(s, "Missing")
      else if (s.stage != "Finished") refuse(s, "Conflict")
      else if (s.feedback != 0) {
        if (i.delivery == s.feedback and i.base == s.pinned) refuse(s, "None") else refuse(s, "Conflict")
      }
      else if (i.base != s.schedule) refuse(s, "Conflict")
      else { ...s, feedback: i.delivery, result: "None" }
    }
    else {
      val choice = if (i.op == "accept") "Accepted" else "Dismissed"
      if (not(permitted(s, i))) refuse(s, "Denied")
      else if (s.feedback == 0) refuse(s, "Missing")
      else if (s.choice != "Pending") {
        if (s.choice == choice and s.winner == i.delivery and s.pinned == i.base) refuse(s, "None")
        else refuse(s, "Conflict")
      }
      else if (s.schedule != i.base or i.base != s.pinned) refuse(s, "Conflict")
      else { ...s, choice: choice, winner: i.delivery, decisions: s.decisions + 1, result: "None",
             schedule: if (choice == "Accepted") s.schedule + 1 else s.schedule }
    }

  action apply(i: Input): bool = all { input' = i, row' = decide(row, i) }

  val safe = row.starts <= 1 and row.decisions <= 1 and row.memory == 5 and
    (row.feedback == 0 or row.stage == "Finished") and
    ((row.schedule == 2) == (row.choice == "Accepted")) and
    (input.op != "start" or row.result != "None" or
      (row.active and row.policy == row.bound and row.generation == row.pinnedGen and
       row.generation == input.grant and row.schedule == row.pinned))

  action step = {
    nondet op = Set("run", "claim", "start", "finish", "pause", "resume", "feedback", "accept", "dismiss").oneOf()
    nondet base = 1.to(2).oneOf()
    nondet grant = 1.to(2).oneOf()
    nondet delivery = 1.to(2).oneOf()
    apply(command(op, base, grant, delivery))
  }

  run accept_run = init
    .then(apply(command("run", 1, 1, 1)))
    .then(apply(command("run", 1, 1, 1)))
    .then(apply(command("claim", 1, 1, 0)))
    .then(apply(command("start", 1, 2, 0))).expect(row.result == "Denied")
    .then(apply(command("start", 1, 1, 0)))
    .then(apply(command("finish", 1, 1, 0)))
    .then(apply(command("feedback", 1, 1, 2)))
    .then(apply(command("accept", 2, 1, 2))).expect(row.result == "Conflict")
    .then(apply(command("accept", 1, 1, 2)))
    .then(apply(command("accept", 1, 1, 2)))
    .then(apply(command("dismiss", 1, 1, 2))).expect(row.result == "Conflict" and safe)

  run dismiss_run = init
    .then(apply(command("run", 1, 1, 1)))
    .then(apply(command("claim", 1, 1, 0)))
    .then(apply(command("start", 1, 1, 0)))
    .then(apply(command("finish", 1, 1, 0)))
    .then(apply(command("feedback", 1, 1, 2)))
    .then(apply(command("dismiss", 1, 1, 2)))
    .then(apply(command("accept", 1, 1, 3))).expect(row.result == "Conflict" and safe)

  run paused_run = init
    .then(apply(command("run", 1, 1, 1)))
    .then(apply(command("pause", 1, 1, 0)))
    .then(apply(command("claim", 1, 1, 0)))
    .then(apply(command("resume", 1, 1, 0)))
    .then(apply(command("rebind", 1, 1, 0)))
    .then(apply(command("run", 1, 1, 1))).expect(row.result == "Denied")
    .then(apply(command("claim", 1, 2, 0))).expect(row.result == "Conflict" and safe)
}
