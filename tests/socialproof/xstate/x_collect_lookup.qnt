// Invariant: requested and deferred split the original sequence. Returned
// IDs follow input order, posts follow provider order, and pending removes
// only admitted IDs. No malformed batch can commit an author delta.
module x_collect_lookup {
  type Input = { op: str, variant: str, ids: List[int], maxPosts: int }
  type State = {
    phase: str, allIds: List[int], requested: List[int], deferred: List[int],
    rows: List[int], returned: List[int], pending: List[int], complete: bool,
    calls: int, usage: int, authorDeltas: int, skipped: int, reason: str
  }
  pure val empty: List[int] = List()
  pure val initialInput: Input = { op: "init", variant: "", ids: empty, maxPosts: 0 }
  pure val initial: State = {
    phase: "idle", allIds: empty, requested: empty, deferred: empty,
    rows: empty, returned: empty, pending: empty, complete: false,
    calls: 0, usage: 0, authorDeltas: 0, skipped: 0, reason: "none"
  }
  var input: Input
  var s: State

  pure def members(ids: List[int]): Set[int] =
    ids.foldl(Set(), (seen, id) => seen.union(Set(id)))
  pure def has(ids: List[int], id: int): bool = ids.indices().exists(n => ids.nth(n) == id)
  pure def distinct(ids: List[int]): bool = members(ids).size() == ids.length()

  action init = all { input' = initialInput, s' = initial }

  pure def advance(x: State, i: Input): State =
    if (i.op == "begin" and x.phase == "idle") {
      if (i.variant != "admitted" or not(distinct(i.ids)) or i.maxPosts < 1 or i.maxPosts > 100)
        { ...x, phase: "done", reason: "invalid" }
      else {
        val count = if (i.maxPosts < i.ids.length()) i.maxPosts else i.ids.length()
        val done = count == 0
        { ...x, phase: if (done) "done" else "owner",
          allIds: i.ids, pending: i.ids, requested: i.ids.slice(0, count),
          deferred: i.ids.slice(count, i.ids.length()), complete: done,
          reason: if (done) "complete" else "none" }
      }
    } else if (i.op == "owner" and x.phase == "owner") {
      { ...x, phase: if (i.variant == "match") "batch" else "done", calls: 1, usage: 1,
        reason: if (i.variant == "match") "none" else "owner" }
    } else if (i.op == "batch" and x.phase == "batch") {
      val checked = Set("valid", "body_budget").contains(i.variant) and distinct(i.ids)
        and members(i.ids).subseteq(members(x.requested))
      val common = { ...x, phase: "done", calls: 2, usage: 2 }
      if (not(checked)) { ...common, reason: "lookup-unavailable" }
      else {
        // For the body cut fixture the last provider row exceeds the remaining budget.
        val skip = if (i.variant == "body_budget" and i.ids.length() > 0) 1 else 0
        val kept = i.ids.slice(0, i.ids.length() - skip)
        val remaining = x.allIds.select(id => not(has(kept, id)))
        { ...common, rows: kept, returned: x.requested.select(id => has(kept, id)),
          pending: remaining, complete: remaining.length() == 0, skipped: skip,
          reason: if (skip > 0) "lookup-body-budget" else "accepted",
          authorDeltas: if (kept.length() == 0) 0 else 1 }
      }
    } else if (i.op == "stop" and Set("owner", "batch").contains(x.phase))
      { ...x, phase: "done", reason: i.variant }
    else x

  action apply(i: Input): bool = all { input' = i, s' = advance(s, i) }
  action begin(detail: str, ids: List[int], cap: int): bool =
    apply({ op: "begin", variant: detail, ids: ids, maxPosts: cap })
  action owner(detail: str): bool = apply({ ...initialInput, op: "owner", variant: detail })
  action batch(detail: str, ids: List[int]): bool =
    apply({ ...initialInput, op: "batch", variant: detail, ids: ids })
  action stop(detail: str): bool = apply({ ...initialInput, op: "stop", variant: detail })

  action step = any {
    begin("admitted", empty, 100), begin("admitted", List(42, 43), 1),
    begin("admitted", List(42, 43), 2), begin("admitted", List(42, 42), 2),
    begin("denied", empty, 100), begin("short_reserve", List(42), 1),
    owner("match"), owner("wrong_id"), owner("wrong_handle"), owner("unavailable"), batch("valid", List(42)),
    batch("valid", List(43, 42)), batch("valid", List(42, 42)), batch("valid", List(43)),
    batch("malformed", List(42, 43)), batch("body_budget", List(42, 43)),
    batch("provider_failure", empty), stop("cancelled"), stop("deadline")
  }

  val safe = all {
    s.requested.concat(s.deferred) == s.allIds,
    distinct(s.rows), members(s.rows).subseteq(members(s.requested)),
    s.returned == s.requested.select(id => has(s.rows, id)),
    s.pending == s.allIds.select(id => not(has(s.rows, id))),
    s.complete implies s.pending.length() == 0,
    Set("complete", "accepted", "lookup-body-budget").contains(s.reason)
      implies (s.complete == (s.pending.length() == 0)),
    s.calls == s.usage, s.calls <= 2,
    s.allIds.length() == 0 implies s.calls == 0,
    s.authorDeltas > 0 implies (s.calls == 2 and s.rows.length() > 0),
    s.reason == "lookup-unavailable" implies (s.rows.length() == 0 and s.authorDeltas == 0)
  }

  run empty_run = init.then(begin("admitted", empty, 100)).then(owner("match"))
    .expect(safe and s.complete and s.calls == 0)
  run denied_empty_run = init.then(begin("denied", empty, 100)).then(owner("match"))
    .expect(safe and not(s.complete) and s.reason == "invalid" and s.calls == 0)
  run deferred_run = init.then(begin("admitted", List(42, 43), 1))
    .then(owner("match")).then(batch("valid", List(42)))
    .expect(safe and s.returned == List(42) and s.deferred == List(43) and s.pending == List(43))
  run order_run = init.then(begin("admitted", List(42, 43), 2))
    .then(owner("match")).then(batch("valid", List(43, 42)))
    .expect(safe and s.complete and s.rows == List(43, 42) and s.returned == List(42, 43))
  run duplicate_input_run = init.then(begin("admitted", List(42, 42), 2))
    .expect(safe and s.calls == 0 and s.reason == "invalid")
  run short_reserve_run = init.then(begin("short_reserve", List(42), 1))
    .expect(safe and s.calls == 0 and s.reason == "invalid")
  run wrong_owner_run = init.then(begin("admitted", List(42), 1)).then(owner("wrong_id"))
    .then(batch("valid", List(42))).expect(safe and s.calls == 1 and s.reason == "owner")
  run owner_unavailable_run = init.then(begin("admitted", List(42), 1)).then(owner("unavailable"))
    .then(batch("valid", List(42))).expect(safe and s.calls == 1 and s.reason == "owner")
  run wrong_handle_run = init.then(begin("admitted", List(42), 1)).then(owner("wrong_handle"))
    .expect(safe and s.calls == 1 and s.reason == "owner")
  run foreign_row_run = init.then(begin("admitted", List(42, 43), 1)).then(owner("match"))
    .then(batch("valid", List(43))).expect(safe and s.reason == "lookup-unavailable" and s.calls == 2)
  run duplicate_row_run = init.then(begin("admitted", List(42, 43), 2)).then(owner("match"))
    .then(batch("valid", List(42, 42))).expect(safe and s.reason == "lookup-unavailable")
  run malformed_run = init.then(begin("admitted", List(42, 43), 2)).then(owner("match"))
    .then(batch("malformed", List(42, 43))).expect(safe and s.reason == "lookup-unavailable")
  run body_budget_run = init.then(begin("admitted", List(42, 43), 2)).then(owner("match"))
    .then(batch("body_budget", List(42, 43)))
    .expect(safe and s.skipped == 1 and s.pending == List(43) and s.reason == "lookup-body-budget")
  run failed_read_run = init.then(begin("admitted", List(42), 1)).then(owner("match"))
    .then(batch("provider_failure", empty)).expect(safe and s.usage == 2 and s.authorDeltas == 0)
  run cancelled_run = init.then(begin("admitted", List(42), 1)).then(owner("match"))
    .then(stop("cancelled")).then(batch("valid", List(42))).expect(safe and s.calls == 1 and s.reason == "cancelled")
  run deadline_run = init.then(begin("admitted", List(42), 1)).then(owner("match"))
    .then(stop("deadline")).then(batch("valid", List(42)))
    .expect(safe and s.calls == 1 and s.reason == "deadline")
}
