// Matrix intake and delivery of `specialist serve`: the position of one sync
// stream and one send (docs/migration/noko-matrix.md, invariants 1, 2, 7, 8).
// The state keeps the inputs of the action that produced it, so a replay uses
// inputs alone.
module specialist_matrix {
  type Send = {
    state: str, generation: int, attempt: int, old: int, stale: bool, crashed: bool,
    posted: Set[int], first: bool, latched: bool, expired: bool
  }
  type Fetch = { open: bool, old: int, new: int }
  type State = {
    events: int,
    position: int,
    start: int,
    fetched: Fetch,
    runs: int -> int,
    send: Send,
    unknown: bool,
    late: bool,
    op: str,
    arg: str,
    posts: bool,
    outcome: str
  }

  pure val EVENTS: Set[int] = Set(1, 2, 3)
  pure val MAX_GENERATION: int = 3
  pure val TXN: int = 1
  pure val WINDOW_S: int = 1200
  pure val OUTCOMES: Set[str] = Set("Sent", "Retry", "Halt", "Refused", "Unknown")

  var s: State

  pure def initial: State = {
    events: 0, position: -1, start: -1, fetched: { open: false, old: -1, new: -1 },
    runs: EVENTS.mapBy(_ => 0),
    send: { state: "pending", generation: 0, attempt: 0, old: 0, stale: false, crashed: false,
            posted: Set(), first: false, latched: false, expired: false },
    unknown: false, late: false, op: "init", arg: "", posts: false, outcome: "ok"
  }

  pure def prepared(x: State, op: str, arg: str, posts: bool): State =
    { ...x, op: op, arg: arg, posts: posts, outcome: "ok" }

  // matrix_page_admit: a stored position exists now exactly when it did at the
  // request, and it is the same one.
  pure def pageAdmit(hasNow: bool, hadThen: bool, equal: bool): bool =
    hasNow == hadThen and (not(hasNow) or equal)

  // Runs every event in (from, to] that has no job yet.
  pure def ranUpTo(runs: int -> int, from: int, upTo: int): int -> int =
    EVENTS.fold(runs, (acc, e) =>
      if (e > from and e <= upTo and acc.get(e) == 0) acc.set(e, 1) else acc)

  pure def arrived(x: State): State =
    { ...prepared(x, "arrive", "", false), events: x.events + 1 }

  pure def fetchedPage(x: State): State =
    { ...prepared(x, "fetch", "", false),
      fetched: { open: true, old: x.position, new: x.events } }

  // The first page stores the position only. Old messages start no job.
  pure def applied(x: State, from: int, upTo: int): State =
    if (from < 0) { ...x, start: upTo, position: upTo }
    else { ...x, runs: ranUpTo(x.runs, from, upTo), position: upTo }

  pure def accepted(x: State): State =
    val f = x.fetched
    val base = { ...prepared(x, "accept", "", false), fetched: { open: false, old: -1, new: -1 } }
    if (pageAdmit(x.position >= 0, f.old >= 0, x.position == f.old))
      { ...applied(base, f.old, f.new), outcome: "accepted" }
    else { ...base, outcome: "conflict" }

  // Another process fetches and accepts in one step.
  pure def rivalAccepted(x: State): State =
    { ...applied(prepared(x, "rival_accept", "", false), x.position, x.events), outcome: "accepted" }

  // The page in flight is lost. An attempt in flight never settles; it may or
  // may not have posted.
  pure def crashedNow(x: State, posts: bool): State =
    val base = { ...prepared(x, "crash", "", posts), fetched: { open: false, old: -1, new: -1 } }
    if (x.send.state == "delivering")
      { ...base, send: { ...x.send, stale: true, crashed: true,
                          posted: if (posts) x.send.posted.union(Set(TXN)) else x.send.posted } }
    else base

  pure def mayBegin(x: State): bool =
    (x.send.state == "pending" or x.send.state == "retry" or
      (x.send.state == "delivering" and x.send.stale)) and
    x.send.generation < MAX_GENERATION

  // matrix_send_admit, then the first-sent row. A stale attempt that is
  // superseded here never settled, so its result is unknown from now on.
  pure def begun(x: State): State =
    val base = prepared(x, "begin", "", false)
    val send = x.send
    val superseded = send.state == "delivering"
    val age = if (send.expired) WINDOW_S else 0
    if (send.first and age >= WINDOW_S)
      { ...base, outcome: "expired", send: { ...send, state: "uncertain", first: false,
          latched: false, expired: false, stale: false, crashed: false, attempt: 0, old: 0 } }
    else
      { ...base, outcome: "started", unknown: x.unknown or superseded,
        send: { ...send, state: "delivering", generation: send.generation + 1,
          attempt: send.generation + 1,
          old: if (superseded and not(send.crashed)) send.attempt else 0,
          stale: false, crashed: false,
          first: true, latched: send.first,
          expired: if (send.first) send.expired else false } }

  // matrix_send_next.
  pure def nextState(outcome: str, age: int, wasUnknown: bool): { state: str, keep: bool } =
    if (outcome == "Sent") { state: "delivered", keep: false }
    else if (outcome == "Refused") { state: "permanent", keep: false }
    else if (outcome != "Unknown" and not(wasUnknown)) { state: "retry", keep: false }
    else if (age < WINDOW_S) { state: "retry", keep: true }
    else { state: "uncertain", keep: false }

  // The attempt of the current generation reports.
  pure def settled(x: State, outcome: str, posts: bool): State =
    val base = prepared(x, "settle", outcome, posts)
    val send = x.send
    val age = if (send.expired) WINDOW_S else 0
    val after = nextState(outcome, age, send.latched)
    { ...base, outcome: after.state, unknown: x.unknown or outcome == "Unknown",
      send: { ...send, state: after.state, stale: false, crashed: false,
        posted: if (posts) send.posted.union(Set(TXN)) else send.posted,
        first: after.keep,
        latched: if (after.keep) send.latched else false,
        expired: if (after.keep) send.expired else false } }

  // A superseded attempt reports late. matrix_settle_admit refuses it, and only
  // its effect at the server remains.
  pure def settledLate(x: State, outcome: str, posts: bool): State =
    val base = prepared(x, "late_settle", outcome, posts)
    { ...base, outcome: "fenced",
      send: { ...x.send, old: 0,
        posted: if (posts) x.send.posted.union(Set(TXN)) else x.send.posted } }

  pure def staled(x: State, posts: bool): State =
    { ...prepared(x, "stale", "", posts),
      send: { ...x.send, stale: true,
        posted: if (posts) x.send.posted.union(Set(TXN)) else x.send.posted } }

  // Twenty minutes pass.
  pure def expiredNow(x: State): State =
    { ...prepared(x, "expire", "", false),
      late: x.late or x.unknown,
      send: { ...x.send, expired: x.send.expired or x.send.first } }

  // A posted attempt must have posted, an unknown one may have.
  pure def postsAllowed(outcome: str, posts: bool): bool =
    if (outcome == "Sent") posts
    else if (outcome == "Unknown") true
    else not(posts)

  action init = s' = initial

  action arrive = all { s.events < 3, s' = arrived(s) }
  action fetch = all { not(s.fetched.open), s' = fetchedPage(s) }
  action accept = all { s.fetched.open, s' = accepted(s) }
  action rivalAccept = all { s' = rivalAccepted(s) }
  action crash(posts: bool): bool = all {
    posts implies s.send.state == "delivering",
    s' = crashedNow(s, posts)
  }
  action begin = all { mayBegin(s), s' = begun(s) }
  action settle(outcome: str, posts: bool): bool = all {
    s.send.state == "delivering",
    not(s.send.crashed),
    postsAllowed(outcome, posts),
    s' = settled(s, outcome, posts)
  }
  action lateSettle(outcome: str, posts: bool): bool = all {
    s.send.old > 0,
    postsAllowed(outcome, posts),
    s' = settledLate(s, outcome, posts)
  }
  action stale(posts: bool): bool = all {
    s.send.state == "delivering",
    not(s.send.stale),
    s' = staled(s, posts)
  }
  action expire = s' = expiredNow(s)

  action step = {
    nondet outcome = OUTCOMES.oneOf()
    nondet posts = Set(true, false).oneOf()
    any {
      arrive, fetch, accept, rivalAccept, crash(posts), begin,
      settle(outcome, posts), lateSettle(outcome, posts), stale(posts), expire
    }
  }

  val inv = and {
    EVENTS.forall(e => s.runs.get(e) <= 1),
    EVENTS.forall(e =>
      (s.start >= 0 and e > s.start and e <= s.position) iff (s.runs.get(e) == 1)),
    s.send.posted.size() <= 1,
    s.op == "late_settle" implies s.outcome == "fenced",
    (s.op == "begin" and s.outcome == "started") implies not(s.unknown and s.late)
  }

  run accept_run =
    init.then(fetch).then(accept).then(arrive).then(fetch).then(accept)
  run rival_run =
    init.then(fetch).then(accept).then(arrive).then(fetch).then(arrive)
      .then(rivalAccept).then(accept)
  run crash_run =
    init.then(begin).then(crash(true)).then(begin).then(settle("Sent", true))
  run unknown_then_sent_run =
    init.then(begin).then(settle("Unknown", true)).then(begin).then(settle("Sent", true))
  run late_settle_run =
    init.then(begin).then(stale(false)).then(begin).then(lateSettle("Sent", true))
  run expired_run =
    init.then(begin).then(settle("Unknown", false)).then(expire).then(begin)
  run unknown_retry_expired_run =
    init.then(begin).then(settle("Unknown", false)).then(begin).then(settle("Retry", false))
      .then(expire).then(begin)
  run crash_retry_expired_run =
    init.then(begin).then(stale(false)).then(begin).then(settle("Retry", false))
      .then(expire).then(begin)
  run known_retry_run =
    init.then(begin).then(settle("Retry", false)).then(expire).then(begin)
}
