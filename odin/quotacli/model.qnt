// Independent model of one `noko ai quota` invocation: select, reject,
// receive, settle and publish. It never reads the implementation.
// odin/quotacli/replay drives the production pair check, publish_allowed and
// reset_state from init with each trace input and compares the state.
//
// Phases: Start -> Selected | Refused. Selected -> Published | Failed.
// Refused, Published and Failed are terminal. One invocation acquires at most
// once, publishes at most once and never launches a model.
module model {
  type St = {
    phase: str, acquisitions: int, publications: int, launches: int,
    disposition: str, freshness: str, reset: str
  }
  type Inp = {
    route: str, source: str, code: str, ticket_ok: bool, agree: bool,
    clean: bool, key_ok: bool, fresh: str, windows: int, credits: bool,
    reset_present: bool, reset: int, received: int
  }

  var op: str
  var inp: Inp
  var s: St

  pure val noInp: Inp = {
    route: "", source: "", code: "", ticket_ok: false, agree: false,
    clean: false, key_ok: false, fresh: "", windows: 0, credits: false,
    reset_present: false, reset: 0, received: 0
  }
  pure val start: St = {
    phase: "Start", acquisitions: 0, publications: 0, launches: 0,
    disposition: "none", freshness: "none", reset: "none"
  }

  pure def pairOk(r: str, so: str): bool =
    or {
      r == "claude" and so == "oauth",
      r == "codex" and (so == "wham" or so == "session"),
      r == "gemini" and so == "status",
      r == "antigravity" and so == "status",
      r == "muse" and so == "allowance",
      r == "kiro" and so == "text"
    }

  pure def allowed(i: Inp): bool = and {
    i.ticket_ok, i.agree, i.code == "Ok", i.clean, i.key_ok,
    i.fresh == "Fresh" or i.fresh == "Stale",
    i.windows <= 2, i.windows > 0 or i.credits
  }

  // A known reset expires exactly at or before receipt.
  pure def resetOf(i: Inp): str =
    if (not(i.reset_present)) "absent"
    else if (i.reset <= i.received) "expired" else "pending"

  action record(name: str, i: Inp, after: St): bool = all {
    op' = name, inp' = i, s' = after
  }

  action init = record("init", noInp, start)

  action pick(r: str, so: str): bool = all {
    s.phase == "Start",
    record("select", { ...noInp, route: r, source: so },
      { ...s, phase: if (pairOk(r, so)) "Selected" else "Refused",
        disposition: if (pairOk(r, so)) "none" else "rejected" })
  }

  // Stdin failure, timeout or clock failure before acquisition.
  action readFail: bool = all {
    s.phase == "Selected",
    record("read_fail", noInp, { ...s, phase: "Failed", disposition: "rejected" })
  }

  action settle(i: Inp): bool = all {
    s.phase == "Selected",
    record("settle", i,
      if (allowed(i)) { ...s, phase: "Published", acquisitions: 1, publications: 1,
        disposition: "published", freshness: i.fresh, reset: resetOf(i) }
      else { ...s, phase: "Failed", acquisitions: 1, disposition: "rejected" })
  }

  // An ended invocation keeps one step that changes nothing. Without it Quint
  // would try every combination of inputs before it ends a run.
  action idle = all {
    s.phase != "Start", s.phase != "Selected",
    record("idle", noInp, s)
  }

  // Each action chooses only the values that it uses.
  action pickAny = {
    nondet r = oneOf(Set("claude", "codex", "gemini", "antigravity", "muse", "kiro"))
    nondet so = oneOf(Set("oauth", "wham", "session", "status", "allowance", "text"))
    pick(r, so)
  }

  action settleAny = {
    nondet r = oneOf(Set("claude", "codex", "gemini", "antigravity", "muse", "kiro"))
    nondet so = oneOf(Set("oauth", "wham", "session", "status", "allowance", "text"))
    nondet code = oneOf(Set("Ok", "Malformed", "Missing", "Oversize"))
    nondet t = oneOf(Set(true, false))
    nondet a = oneOf(Set(true, false))
    nondet c = oneOf(Set(true, false))
    nondet k = oneOf(Set(true, false))
    nondet f = oneOf(Set("Fresh", "Stale", "Invalid"))
    nondet w = oneOf(Set(0, 1, 2, 3))
    nondet cr = oneOf(Set(true, false))
    nondet rp = oneOf(Set(true, false))
    nondet rs = oneOf(Set(0, 4, 5, 6))
    settle({ route: r, source: so, code: code, ticket_ok: t, agree: a, clean: c, key_ok: k,
             fresh: f, windows: w, credits: cr, reset_present: rp, reset: rs, received: 5 })
  }

  action step =
    if (s.phase == "Start") pickAny
    else if (s.phase == "Selected") any { readFail, settleAny }
    else idle

  def safe = and {
    s.launches == 0,
    s.acquisitions <= 1, s.publications <= 1, s.publications <= s.acquisitions,
    (s.phase == "Published") == (s.publications == 1),
    (s.phase == "Published") == (s.disposition == "published"),
    s.phase != "Published" or (s.freshness == "Fresh" or s.freshness == "Stale"),
    s.phase == "Published" or (s.freshness == "none" and s.reset == "none"),
    s.phase != "Failed" or s.disposition == "rejected",
    s.phase != "Refused" or (s.acquisitions == 0 and s.publications == 0)
  }

  // Reachability probes: each must be violated by a real trace.
  def neverPublished = s.phase != "Published"
  def neverFailed = s.phase != "Failed"
  def neverRefused = s.phase != "Refused"

  pure val good: Inp = {
    route: "claude", source: "oauth", code: "Ok", ticket_ok: true, agree: true,
    clean: true, key_ok: true, fresh: "Fresh", windows: 1, credits: false,
    reset_present: false, reset: 0, received: 5
  }

  // Directed drives for the reachability probes. Each is a real model transition.
  action drivePublished = any { pick("claude", "oauth"), settle(good) }
  action driveFailed = any { pick("claude", "oauth"), readFail }
  action driveRefused = pick("claude", "text")

  run fresh_absent_run = init.then(pick("claude", "oauth")).then(settle(good))
    .expect(s.phase == "Published" and s.freshness == "Fresh" and s.reset == "absent" and safe)
  run stale_run = init.then(pick("codex", "session")).then(settle({ ...good, fresh: "Stale" }))
    .expect(s.phase == "Published" and s.freshness == "Stale" and safe)
  run equal_reset_run = init.then(pick("muse", "allowance"))
    .then(settle({ ...good, reset_present: true, reset: 5 }))
    .expect(s.reset == "expired" and safe)
  run future_reset_run = init.then(pick("kiro", "text"))
    .then(settle({ ...good, reset_present: true, reset: 6 }))
    .expect(s.reset == "pending" and safe)
  run past_reset_run = init.then(pick("gemini", "status"))
    .then(settle({ ...good, reset_present: true, reset: 0 }))
    .expect(s.reset == "expired" and safe)
  run credits_only_run = init.then(pick("codex", "wham"))
    .then(settle({ ...good, windows: 0, credits: true }))
    .expect(s.phase == "Published" and safe)
  run mismatch_run = init.then(pick("claude", "oauth")).then(settle({ ...good, key_ok: false }))
    .expect(s.phase == "Failed" and s.publications == 0 and s.acquisitions == 1 and safe)
  run ticket_run = init.then(pick("claude", "oauth")).then(settle({ ...good, ticket_ok: false }))
    .expect(s.phase == "Failed" and s.publications == 0 and safe)
  run failure_run = init.then(pick("claude", "oauth")).then(settle({ ...good, code: "Malformed" }))
    .expect(s.phase == "Failed" and s.freshness == "none" and safe)
  run overflow_run = init.then(pick("antigravity", "status")).then(settle({ ...good, code: "Oversize" }))
    .expect(s.phase == "Failed" and s.publications == 0 and safe)
  run empty_run = init.then(pick("claude", "oauth")).then(settle({ ...good, windows: 0 }))
    .expect(s.phase == "Failed" and safe)
  run io_run = init.then(pick("kiro", "text")).then(readFail)
    .expect(s.phase == "Failed" and s.acquisitions == 0 and safe)
  run refused_run = init.then(pick("claude", "text"))
    .expect(s.phase == "Refused" and s.acquisitions == 0 and safe)
}
