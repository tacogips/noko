// Session activity and local delivery: the launch grant, the filtered cursor
// page, the activity class and manager write admission of one run. Run 7 is
// granted. The failed rows in order are 4, 3, 1 of the runs 5, 4, 3, 2, 1.
// Every state keeps the input of the action that produced it, so a replay
// drives the production decisions from inputs alone.
module delivery {
  type Input = {
    op: str, channel: str, manager: int, key: int, body: int, src: int, rev: int,
    refuse: bool, stop: bool, value: int, limit: int
  }

  type Pub = { kind: str, manager: int, key: int, body: int, src: int, rev: int, status: str, spent: bool }

  type State = {
    code: str, replayed: bool, admitted: bool, rows: List[int], activity: str,
    claim: int, head: int, terminal: bool, pubs: List[Pub]
  }

  var inp: Input
  var st: State

  pure val FAILED_ORDER: List[int] = [4, 3, 1]

  pure def blank(o: str): Input = {
    op: o, channel: "command", manager: 0, key: 0, body: 0, src: 0, rev: 0,
    refuse: false, stop: false, value: 0, limit: 0
  }

  pure val initial: State = {
    code: "", replayed: false, admitted: false, rows: [], activity: "",
    claim: 0, head: 1, terminal: false, pubs: []
  }

  pure def cleared(s: State): State =
    s.with("code", "").with("replayed", false).with("admitted", false).with("rows", []).with("activity", "")

  pure def positionOf(c: int): int = if (c == 4) 1 else if (c == 3) 2 else if (c == 1) 3 else 0

  pure def stopAt(start: int, count: int): int = if (start + count < 3) start + count else 3

  pure def pageState(s: State, cursor: int, count: int): State =
    if (cursor != 0 and positionOf(cursor) == 0) cleared(s).with("code", "MISSING")
    else cleared(s).with("rows", FAILED_ORDER.slice(positionOf(cursor), stopAt(positionOf(cursor), count)))

  pure def classOf(age: int): str =
    if (age <= 30000) "active" else if (age <= 180000) "quiet" else "stalled-suspect"

  pure def findHit(s: State, i: Input): int =
    s.pubs.indices().fold(-1, (found, k) =>
      if (s.claim == i.manager and s.pubs[k].kind == i.op and s.pubs[k].key == i.key) k else found)

  pure def sameRequest(p: Pub, i: Input): bool =
    p.manager == i.manager and p.body == i.body and p.src == i.src and p.rev == i.rev

  pure def sourceState(s: State, src: int): str =
    if (src < 1 or src > s.pubs.length()) "absent"
    else if (s.pubs[src - 1].status != "failed") s.pubs[src - 1].status
    else if (s.pubs[src - 1].spent) "failed_spent"
    else "failed_open"

  pure def refusal(s: State, i: Input, found: int): str =
    if (s.claim != 0 and s.claim != i.manager) "MANAGER_SESSION_MISMATCH"
    else if (s.claim == 0 and i.op != "send") "MANAGER_SESSION_MISMATCH"
    else if (s.terminal and i.op != "send") "SESSION_TERMINAL"
    else if (found >= 0 and s.terminal and i.channel == "graphql") "SESSION_TERMINAL"
    else if (found >= 0 and not(sameRequest(s.pubs[found], i))) "IDEMPOTENCY_CONFLICT"
    else if (found >= 0) ""
    else if (s.terminal) "SESSION_TERMINAL"
    else if (i.rev != s.head) "IDEMPOTENCY_CONFLICT"
    else if (i.op == "replay" and sourceState(s, i.src) == "absent") "SESSION_NOT_FOUND"
    else if (i.op == "replay" and sourceState(s, i.src) != "delivered") "IDEMPOTENCY_CONFLICT"
    else if (i.op == "retry" and sourceState(s, i.src) != "failed_open") "SESSION_NOT_FOUND"
    else ""

  pure def published(s: State, i: Input): List[Pub] = {
    val added = s.pubs.append({
      kind: i.op, manager: i.manager, key: i.key, body: i.body, src: i.src, rev: i.rev,
      status: "pending", spent: false
    })
    if (i.op == "retry") added.replaceAt(i.src - 1, added[i.src - 1].with("spent", true)) else added
  }

  pure def delivered(s: State, i: Input, book: List[Pub], at: int): str =
    if (book[at].status == "pending" and not(i.stop) and book[at].rev == s.head and not(s.terminal))
      (if (i.refuse) "failed" else "delivered")
    else book[at].status

  pure def accepted(s: State, i: Input, found: int): State = {
    val book = if (found >= 0) s.pubs else published(s, i)
    val at = if (found >= 0) found else s.pubs.length()
    val status = delivered(s, i, book, at)
    cleared(s)
      .with("pubs", book.replaceAt(at, book[at].with("status", status)))
      .with("claim", i.manager)
      .with("replayed", found >= 0)
      .with("code", if (status == "failed") "CONTINUATION_FAILED" else "")
  }

  pure def written(s: State, i: Input): State = {
    val found = findHit(s, i)
    val why = refusal(s, i, found)
    if (why != "") cleared(s).with("code", why) else accepted(s, i, found)
  }

  action emit(i: Input, s: State): bool = all {
    inp' = i,
    st' = s,
  }

  action init = emit(blank("init"), initial)

  action askGrant(requested: int): bool =
    emit(blank("grant").with("value", requested),
      cleared(st).with("admitted", requested == 7).with("code", if (requested == 7) "" else "FORBIDDEN"))

  action askPage(cursor: int, count: int): bool =
    emit(blank("page").with("value", cursor).with("limit", count), pageState(st, cursor, count))

  action askAge(age: int): bool =
    emit(blank("age").with("value", age), cleared(st).with("activity", classOf(age)))

  action write(i: Input): bool = emit(i, written(st, i))

  action doSend(channel: str, manager: int, key: int, body: int, rev: int, refuse: bool, stop: bool): bool =
    write(blank("send").with("channel", channel).with("manager", manager).with("key", key).with("body", body)
      .with("rev", rev).with("refuse", refuse).with("stop", stop))

  action doReplay(channel: str, key: int, src: int, refuse: bool): bool =
    write(blank("replay").with("channel", channel).with("manager", 1).with("key", key).with("src", src)
      .with("rev", 1).with("refuse", refuse))

  action doRetry(channel: str, key: int, src: int, refuse: bool): bool =
    write(blank("retry").with("channel", channel).with("manager", 1).with("key", key).with("src", src)
      .with("rev", 1).with("refuse", refuse))

  action finishRun = emit(blank("finish"), cleared(st).with("terminal", true))

  action advanceHead = emit(blank("advance"), cleared(st).with("head", st.head + 1))

  action step = any {
    nondet requested = Set(6, 7, 8).oneOf()
    askGrant(requested),
    nondet cursor = Set(0, 1, 2, 3, 4, 5).oneOf()
    nondet count = Set(0, 1, 2, 3).oneOf()
    askPage(cursor, count),
    nondet age = Set(0, 30000, 30001, 180000, 180001, 9223372036854775807).oneOf()
    askAge(age),
    all {
      st.pubs.length() < 6,
      nondet channel = Set("command", "graphql").oneOf()
      nondet manager = Set(1, 2).oneOf()
      nondet key = Set(1, 2, 3).oneOf()
      nondet body = Set(1, 2).oneOf()
      nondet rev = Set(1, 2).oneOf()
      nondet refuse = Set(false, true).oneOf()
      nondet stop = Set(false, true).oneOf()
      doSend(channel, manager, key, body, rev, refuse, stop),
    },
    all {
      st.pubs.length() < 6,
      nondet channel = Set("command", "graphql").oneOf()
      nondet key = Set(1, 2, 3).oneOf()
      nondet src = Set(1, 2, 3).oneOf()
      nondet refuse = Set(false, true).oneOf()
      doReplay(channel, key, src, refuse),
    },
    all {
      st.pubs.length() < 6,
      nondet channel = Set("command", "graphql").oneOf()
      nondet key = Set(1, 2, 3).oneOf()
      nondet src = Set(1, 2, 3).oneOf()
      nondet refuse = Set(false, true).oneOf()
      doRetry(channel, key, src, refuse),
    },
    all {
      st.head < 3,
      advanceHead,
    },
    finishRun,
  }

  val safe = and {
    st.admitted implies inp.value == 7,
    inp.op == "page" implies (st.rows.length() <= inp.limit and
      st.rows.indices().forall(k => st.rows[k] != inp.value)),
    st.pubs.indices().forall(a => st.pubs.indices().forall(b =>
      (a != b and st.pubs[a].kind == "retry" and st.pubs[b].kind == "retry") implies st.pubs[a].src != st.pubs[b].src)),
    (st.terminal and inp.channel == "graphql" and Set("send", "replay", "retry").contains(inp.op))
      implies (st.code != "" and not(st.replayed)),
  }

  run deniedGrantTest = init.then(askGrant(8)).then(askGrant(7))
  run exclusiveCursorTest = init.then(askPage(4, 2))
  run filteredLimitTest = init.then(askPage(0, 2))
  run missingCursorTest = init.then(askPage(5, 2))
  run ageBoundaryTest = init.then(askAge(30000)).then(askAge(30001)).then(askAge(180000)).then(askAge(180001))
  run terminalRepeatTest = init
    .then(doSend("graphql", 1, 1, 1, 1, false, false))
    .then(finishRun)
    .then(doSend("graphql", 1, 1, 1, 1, false, false))
    .then(doSend("command", 1, 1, 1, 1, false, false))
  run crashReopenTest = init
    .then(doSend("command", 1, 1, 1, 1, false, true))
    .then(doSend("command", 1, 1, 1, 1, false, false))
    .then(doSend("command", 1, 1, 2, 1, false, false))
  run doubleRetryTest = init
    .then(doSend("command", 1, 1, 1, 1, true, false))
    .then(doRetry("command", 2, 1, false))
    .then(doRetry("command", 3, 1, false))
  run staleRevisionTest = init.then(advanceHead).then(doSend("command", 1, 1, 1, 1, false, false))
  run foreignManagerTest = init
    .then(doSend("command", 1, 1, 1, 1, false, false))
    .then(doSend("command", 2, 1, 1, 1, false, false))
    .then(doReplay("graphql", 2, 1, false))
}
