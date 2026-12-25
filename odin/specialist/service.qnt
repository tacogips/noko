// The change mark of the continuous serve never loses a job
// (docs/migration/noko-specialist-serve.md, invariant 4). Time is not modelled:
// the retry timer would hide a lost job.
module specialist_service {
  type State = {
    change: int,
    queued: Set[int],
    ran: Set[int],
    started: bool,
    passing: bool,
    seen: int,
    cursor: int,
    outcome: str,
    op: str,
    job: int
  }

  pure val JOBS: Set[int] = Set(1, 2, 3)

  var s: State

  pure def initial: State = {
    change: 0, queued: Set(), ran: Set(), started: false, passing: false,
    seen: 0, cursor: 0, outcome: "ok", op: "init", job: 0
  }

  // The smallest queued job above the cursor, or 0.
  pure def nextJob(x: State): int =
    val above = x.queued.filter(j => j > x.cursor)
    above.fold(0, (best, j) => if (best == 0 or j < best) j else best)

  pure def submitted(x: State, j: int): State =
    { ...x, op: "submit", job: j, outcome: "ok", queued: x.queued.union(Set(j)), change: x.change + 1 }

  // A pass step: the look behind the cursor.
  pure def looked(x: State): State =
    val base = { ...x, op: "tick", job: 0 }
    val j = nextJob(x)
    if (j == 0) { ...base, outcome: "end", passing: false }
    else { ...base, outcome: "run", job: j, cursor: j,
      queued: x.queued.exclude(Set(j)), ran: x.ran.union(Set(j)) }

  // Exactly one iteration of the service loop.
  pure def ticked(x: State): State =
    val base = { ...x, op: "tick", job: 0 }
    if (x.passing) looked(x)
    else if (not(x.started) or x.change != x.seen)
      { ...base, outcome: "begin", started: true, passing: true, seen: x.change, cursor: 0 }
    else { ...base, outcome: "wait" }

  action init = s' = initial

  action submitJob(j: int): bool = all {
    not(s.queued.contains(j)),
    not(s.ran.contains(j)),
    s' = submitted(s, j)
  }

  action tick = s' = ticked(s)

  action step = {
    nondet j = JOBS.oneOf()
    any { submitJob(j), tick }
  }

  val inv = and {
    (s.started and not(s.passing) and s.seen == s.change) implies s.queued == Set(),
    (s.passing and s.seen == s.change) implies s.queued.forall(j => j > s.cursor)
  }

  // Job 1 arrives behind the cursor, so only the mark brings it back.
  run late_run =
    init.then(submitJob(2)).then(tick).then(tick).then(submitJob(1)).then(tick).then(tick)
      .then(tick).then(tick).then(tick)
}
