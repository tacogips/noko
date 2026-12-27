module collect {
  // 0 ready, 1 complete, 2 failed, 3 stopped.
  // Ledger dispositions: 0 pending, 1 lost, 2 redirect, 3 retry,
  // 4 commit, 5 failed, 6 stopped.
  type Entry = {ticket: int, page: int, target: int, attempt: int, result: int, credit: int}
  type State = {phase: int, revision: int, order: List[int], depths: List[int], pages: int,
                items: List[int], ledger: List[Entry], target: int, charged: int, decoded: int,
                sends: int, dispatched: int, open: bool}
  type Input = {op: str, ticket: int, shape: int}
  type Outcome = {value: State, decision: str}
  var cur: State
  var prev: State
  var input: Input
  var decision: str

  pure val initial: State = {phase: 0, revision: 0, order: List(0), depths: List(0), pages: 0,
    items: List(), ledger: List(), target: 0, charged: 0, decoded: 0, sends: 0, dispatched: 0, open: true}
  pure def has(xs: List[int], a: int): bool = xs.foldl(false, (found, id) => found or id == a)
  pure def addFresh(xs: List[int], a: int): List[int] = if (has(xs, a)) xs else xs.append(a)
  pure def bookmarks(page: int): List[int] =
    if (page == 0) List(1, 2) else if (page == 1) List(2, 3) else if (page == 2) List() else List(1)
  pure def successors(page: int, shape: int): List[int] =
    if (shape == 1) List(1, 2, 3)
    else if (page == 0) List(1, 2, 1)
    else if (page == 1) List(0, 3)
    else if (page == 2) List()
    else List(1)
  pure def body(shape: int): int = if (shape == 2) 65536 else 49152
  pure def pending(s: State): bool =
    if (s.ledger.length() == 0) false else s.ledger[s.ledger.length() - 1].result == 0
  pure def attempts(s: State): int =
    s.ledger.foldl(0, (n, e) => n + (if (e.page == s.pages and e.target == s.target) 1 else 0))
  pure def live(s: State, ticket: int): bool = s.phase == 0 and s.revision == ticket and pending(s)
  pure def exhausted(s: State): bool =
    s.ledger.length() >= 16 or s.charged >= 196608 or attempts(s) >= 2
  pure def output(s: State, result: str): Outcome = {value: s, decision: result}
  pure def done(s: State): Outcome = output(s, "Ok")
  pure def dispose(s: State, result: int, refunds: bool): State = {
    val at = s.ledger.length() - 1
    val last = s.ledger[at]
    { ...s, revision: s.revision + 1, ledger: s.ledger.replaceAt(at, { ...last, result: result }),
      charged: s.charged - (if (refunds) last.credit else 0) }
  }
  pure def reserve(s: State): Outcome =
    if (s.phase == 3) output(s, "Stopped")
    else if (s.phase != 0 or pending(s)) output(s, "Conflict")
    else if (exhausted(s)) output(s, "Exhausted")
    else {
      val credit = if (s.charged + 65536 <= 196608) 65536 else 196608 - s.charged
      val ticket = s.revision + 1
      val entry = {ticket: ticket, page: s.pages, target: s.target, attempt: attempts(s) + 1, result: 0, credit: credit}
      done({ ...s, charged: s.charged + credit, revision: ticket, ledger: s.ledger.append(entry) })
    }
  pure def commit(s: State, shape: int): Outcome = {
    val page = s.order[s.pages]
    val depth = s.depths[s.pages]
    val updated = successors(page, shape)
    val staged = updated.foldl({order: s.order, depths: s.depths}, (acc, id) =>
      if (has(acc.order, id)) acc else {order: acc.order.append(id), depths: acc.depths.append(depth + 1)})
    val order = staged.order
    val items = bookmarks(page).foldl(s.items, (acc, id) => addFresh(acc, id))
    val cost = body(shape)
    if (order.length() > 4 or order.length() - s.pages - 1 > 2 or
        (order.length() > s.order.length() and depth >= 2) or
        cost > s.ledger[s.ledger.length() - 1].credit) output(s, "Exhausted")
    else {
      val nextState = dispose(s, 4, true)
      done({ ...nextState, order: order, depths: staged.depths, pages: s.pages + 1, items: items,
        target: 0, charged: nextState.charged + cost, decoded: s.decoded + cost,
        phase: if (order.length() == s.pages + 1) 1 else 0 })
    }
  }
  pure def actOn(s: State, a: Input): Outcome =
    if (a.op == "read") done(s)
    else if (a.op == "reopen")
      if (s.open) output(s, "Conflict")
      else done({ ...(if (pending(s)) dispose(s, 1, false) else s), open: true })
    else if (not(s.open)) output(s, "Conflict")
    else if (a.op == "cut") done({ ...s, open: false, dispatched: 0 })
    else if (a.op == "stop")
      if (s.phase == 1 or s.phase == 3) done(s)
      else {
        val stopped = if (pending(s)) dispose(s, 6, false) else { ...s, revision: s.revision + 1 }
        done({ ...stopped, phase: 3 })
      }
    else if (a.op == "reserve") reserve(s)
    else if (a.op == "exhaust")
      if (s.phase != 0 or pending(s) or not(exhausted(s))) output(s, "Conflict")
      else done({ ...s, phase: 2, revision: s.revision + 1 })
    else if (a.op == "publish")
      if (s.phase == 3) output(s, "Stopped")
      else if (live(s, a.ticket) and a.ticket == s.dispatched) done(s) else output(s, "Conflict")
    else if (not(live(s, a.ticket))) output(s, "Conflict")
    else if (a.op == "dispatch")
      if (a.ticket <= s.dispatched) output(s, "Conflict")
      else done({ ...s, dispatched: a.ticket, sends: s.sends + 1 })
    else if (a.ticket != s.dispatched) output(s, "Conflict")
    else if (a.op == "commit") commit(s, a.shape)
    else if (a.op == "redirect")
      if (s.target != 0) output(s, "Conflict")
      else done({ ...dispose(s, 2, true), target: 1 })
    else if (a.op == "retry") {
      val updated = dispose(s, 3, true)
      if (attempts(s) >= 2) done({ ...updated, phase: 2 }) else done(updated)
    }
    else output(s, "Conflict")

  action init = all {cur' = initial, prev' = initial, decision' = "Ok",
                     input' = {op: "init", ticket: 0, shape: 0}}
  action apply(a: Input): bool = {
    val r = actOn(cur, a)
    all {cur' = r.value, prev' = cur, decision' = r.decision, input' = a}
  }
  action go(op) = apply({op: op, ticket: cur.revision, shape: 0})
  action stale(op) = apply({op: op, ticket: cur.revision - 1, shape: 0})
  action big(shape) = apply({op: "commit", ticket: cur.revision, shape: shape})
  action step = {
    nondet op = Set("read", "reserve", "dispatch", "commit", "cut", "reopen", "stop",
                    "redirect", "retry", "publish", "exhaust").oneOf()
    nondet shape = Set(0, 1, 2).oneOf()
    nondet current = Set(true, false).oneOf()
    apply({op: op, ticket: if (current) cur.revision else cur.revision - 1, shape: shape})
  }

  val safe = and {
    cur.order.length() == cur.order.foldl(Set(), (seen, ident) => seen.union(Set(ident))).size(),
    cur.items.length() == cur.items.foldl(Set(), (seen, ident) => seen.union(Set(ident))).size(),
    cur.pages <= cur.order.length(), cur.order.length() <= 4,
    cur.order.length() - cur.pages <= 2, cur.items.length() <= 12,
    cur.depths.length() == cur.order.length(), 0.to(3).forall(i => if (i < cur.depths.length()) cur.depths[i] >= 0 and cur.depths[i] <= 2 else true),
    1.to(3).forall(i => if (i < cur.depths.length()) cur.depths[i-1] <= cur.depths[i] else true),
    cur.ledger.length() <= 16, cur.sends <= cur.ledger.length(), cur.pages <= cur.sends,
    cur.decoded <= cur.charged, cur.charged <= 196608,
    0.to(3).forall(i => if (i < prev.order.length()) prev.order[i] == cur.order[i] else true),
    0.to(11).forall(i => if (i < prev.items.length()) prev.items[i] == cur.items[i] else true),
    cur.pages >= prev.pages, cur.revision >= prev.revision,
    cur.ledger.length() >= prev.ledger.length(),
    (input.op == "reserve" and decision == "Ok") implies cur.ledger.length() > prev.ledger.length(),
    (input.op == "commit" and decision == "Ok") implies cur.pages > prev.pages,
    (prev.phase == 3) implies (cur.phase == 3 and cur.sends == prev.sends and cur.pages == prev.pages),
    (decision != "Ok") implies cur == prev
  }
  action startPage = go("reserve").then(go("dispatch"))
  action onePage = startPage.then(go("commit"))
  run cycle_run = init.then(onePage).expect(safe and cur.order == List(0,1,2))
    .then(onePage).then(onePage).then(onePage).expect(safe and cur.phase == 1 and cur.items == List(1,2,3))
  run before_cut_run = init.then(startPage).then(go("cut")).then(go("reopen")).expect(cur.pages == 0)
    .then(stale("commit")).expect(decision == "Conflict")
    .then(onePage).expect(safe and cur.pages == 1 and cur.sends == 2)
  run after_cut_run = init.then(onePage).then(go("cut")).then(go("reopen")).then(go("read"))
    .expect(safe and cur.pages == 1 and cur.sends == 1 and cur.order == List(0,1,2))
  run stale_run = init.then(startPage).then(stale("publish")).expect(decision == "Conflict")
    .then(go("retry")).then(startPage).then(apply({op: "commit", ticket: 1, shape: 0}))
    .expect(safe and decision == "Conflict")
  run stopped_run = init.then(startPage).then(go("stop")).then(stale("publish"))
    .expect(safe and decision == "Stopped").then(stale("commit"))
    .expect(safe and decision == "Conflict" and cur.sends == 1 and cur.pages == 0)
  run exhaust_run = init.then(startPage).then(big(2)).then(startPage).then(big(2))
    .then(startPage).then(big(2)).then(go("reserve")).expect(decision == "Exhausted")
    .then(go("exhaust")).expect(safe and cur.phase == 2 and cur.pages == 3)
  run overflow_run = init.then(startPage).then(big(1))
    .expect(safe and decision == "Exhausted" and cur.pages == 0)
  run redirect_run = init.then(startPage).then(go("redirect")).then(startPage)
    .then(go("retry")).then(startPage).then(go("commit"))
    .expect(safe and cur.sends == 3 and cur.pages == 1)
}
