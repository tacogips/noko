// RC3 monitored usage settlement. Two attempts of one ticket, one replacement.
// The attempt phases are none, started, stopping, fenced and done. Usage is
// pending, unreported or reported. Every state carries the expected observables of the
// production decision so the Odin replay compares them at init and each step.
module monitor_usage {
  pure val MAXU64 = 18446744073709551615
  pure val A = 250000000
  pure val B = 500000000
  pure val BIG = 10000000000000000000
  pure val CODES = Set("missing", "zero", "a", "b", "big", "beat", "bad")

  type Attempt = { phase: str, usage: str, units: int, published: bool }
  type Totals = {
    launched: int, pending: int, unreported: int, reported: int, zero: int,
    units: int, complete: bool, allowance: int
  }

  pure val FRESH: Attempt = { phase: "none", usage: "pending", units: 0, published: false }

  pure def count(x: bool): int = if (x) 1 else 0
  pure def live(a: Attempt): bool = a.phase != "none"
  pure def has(a: Attempt, u: str): bool = live(a) and a.usage == u

  pure def totals(x: Attempt, y: Attempt): Totals = {
    val n = count(live(x)) + count(live(y))
    val r = count(has(x, "reported")) + count(has(y, "reported"))
    {
      launched: n,
      pending: count(has(x, "pending")) + count(has(y, "pending")),
      unreported: count(has(x, "unreported")) + count(has(y, "unreported")),
      reported: r,
      zero: count(has(x, "reported") and x.units == 0) + count(has(y, "reported") and y.units == 0),
      units: (if (has(x, "reported")) x.units else 0) + (if (has(y, "reported")) y.units else 0),
      complete: n > 0 and r == n,
      allowance: count(live(y))
    }
  }

  pure def unitsOf(code: str): int =
    if (code == "a") A else if (code == "b") B else if (code == "big") BIG else 0

  var a1: Attempt
  var a2: Attempt
  var revision: int
  var tot: Totals
  var inp: { op: str, k: int, code: str }
  var status: str

  action emit(x: Attempt, y: Attempt, r: int, op: str, k: int, code: str, s: str): bool = all {
    a1' = x,
    a2' = y,
    revision' = r,
    tot' = totals(x, y),
    inp' = { op: op, k: k, code: code },
    status' = s,
  }

  action init = all {
    a1' = FRESH,
    a2' = FRESH,
    revision' = 1,
    tot' = totals(FRESH, FRESH),
    inp' = { op: "init", k: 0, code: "" },
    status' = "applied",
  }

  def at(k: int): Attempt = if (k == 1) a1 else a2

  action observeAttempt(k: int, v: Attempt, r: int, op: str, code: str, s: str): bool =
    emit(if (k == 1) v else a1, if (k == 2) v else a2, r, op, k, code, s)

  // Claim and observed Start of one attempt.
  action launch(k: int): bool = all {
    at(k).phase == "none",
    k == 1 or a1.phase == "fenced",
    observeAttempt(k, at(k).with("phase", "started"), revision + 2, "launch", "", "applied"),
  }

  action fence(k: int): bool = all {
    at(k).phase == "started",
    observeAttempt(k, at(k).with("phase", "stopping"), revision + 1, "fence", "", "applied"),
  }

  action confirm(k: int): bool = all {
    at(k).phase == "stopping",
    observeAttempt(k, at(k).with("phase", "fenced"), revision + 1, "confirm", "", "applied"),
  }

  // A fenced attempt never publishes. Its late result is only recorded.
  action finish(k: int): bool = any {
    all {
      at(k).phase == "started",
      observeAttempt(k, at(k).with("phase", "done").with("published", true), revision + 1, "finish", "", "applied"),
    },
    all {
      Set("stopping", "fenced").contains(at(k).phase),
      observeAttempt(k, at(k), revision + 1, "finish", "", "late"),
    },
  }

  action settle(k: int, code: str): bool = {
    val v = at(k)
    val present = code != "missing"
    val units = unitsOf(code)
    val want = if (present) "reported" else "unreported"
    if (code == "beat") observeAttempt(k, v, revision, "settle", code, "pending")
    else if (code == "bad") observeAttempt(k, v, revision, "settle", code, "bad_cost")
    else if (not(live(v))) observeAttempt(k, v, revision, "settle", code, "stale")
    else if (v.usage == "pending")
      if (present and tot.units + units > MAXU64) observeAttempt(k, v, revision, "settle", code, "invalid")
      else observeAttempt(k, v.with("usage", want).with("units", units), revision + 1, "settle", code, "applied")
    else if (v.usage == want and v.units == units) observeAttempt(k, v, revision, "settle", code, "idle")
    else observeAttempt(k, v, revision, "settle", code, "conflict")
  }

  // Retransmission of the original applied request.
  action resend(k: int): bool = all {
    at(k).usage != "pending",
    observeAttempt(k, at(k), revision, "resend", "", "duplicate"),
  }

  action reopen = emit(a1, a2, revision, "reopen", 0, "", "reopened")

  action step = any {
    nondet k = Set(1, 2).oneOf()
    any { launch(k), fence(k), confirm(k), finish(k), resend(k) },
    nondet k = Set(1, 2).oneOf()
    nondet code = CODES.oneOf()
    settle(k, code),
    reopen,
  }

  val safe = and {
    tot.units <= MAXU64,
    tot.launched == tot.pending + tot.unreported + tot.reported,
    tot.zero <= tot.reported,
    a1.phase != "fenced" or not(a1.published),
  }

  // Deterministic witnesses.
  run reverse_run = init.then(launch(1)).then(fence(1)).then(confirm(1)).then(launch(2))
    .then(settle(2, "b")).then(reopen).then(settle(1, "a")).then(reopen)
    .then(resend(2)).then(resend(1)).then(resend(2)).then(resend(1))
    .then(settle(2, "b")).then(settle(1, "a")).then(settle(1, "b")).then(settle(2, "missing"))

  run forward_run = init.then(launch(1)).then(settle(1, "a")).then(finish(1)).then(reopen)
    .then(settle(2, "b"))

  run missing_run = init.then(launch(1)).then(settle(1, "missing")).then(settle(1, "zero"))
    .then(settle(1, "missing")).then(reopen)

  run zero_run = init.then(launch(1)).then(settle(1, "zero")).then(settle(1, "missing"))
    .then(settle(1, "zero"))

  run overflow_run = init.then(launch(1)).then(fence(1)).then(confirm(1)).then(launch(2))
    .then(settle(1, "big")).then(settle(2, "big")).then(reopen).then(settle(2, "zero"))

  run heartbeat_run = init.then(launch(1)).then(settle(1, "beat")).then(settle(1, "bad"))
    .then(settle(2, "a")).then(settle(1, "a"))

  run late_run = init.then(launch(1)).then(fence(1)).then(finish(1)).then(confirm(1))
    .then(settle(1, "a")).then(finish(1)).then(launch(2)).then(finish(2)).then(settle(2, "b"))

  run crash_run = init.then(launch(1)).then(settle(1, "a")).then(reopen).then(settle(1, "a"))
    .then(resend(1)).then(finish(1))
}
