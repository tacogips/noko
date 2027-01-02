// Invariant: only the terminal accepted regular segment of the current identity
// can advance since_id. Page acceptance is atomic. Usage counts attempts even
// when admission fails. Fresh and sampled pages cannot write regular history.
module x_collect_author {
  type Input = { op: str, variant: str, cursor: int, post: int }
  type State = {
    identity: str, scan: str, token: int, seen: Set[int], stagedMax: int,
    sinceId: int, complete: bool, growth: bool, freshHead: bool, posts: Set[int], recent: Set[int],
    ownerReads: int, attempted: int, usage: int, authorDeltas: int,
    pending: bool, stop: str, active: bool, turns: int
  }
  pure val initialInput: Input = { op: "init", variant: "", cursor: 0, post: 0 }
  pure val initial: State = {
    identity: "original", scan: "suffix", token: 0, seen: Set(), stagedMax: 9,
    sinceId: 9, complete: false, growth: false, freshHead: false, posts: Set(), recent: Set(),
    ownerReads: 0, attempted: 0, usage: 0, authorDeltas: 0,
    pending: false, stop: "none", active: false, turns: 0
  }
  var input: Input
  var s: State
  var noPremature: bool
  var atomicPage: bool

  action init = all {
    input' = initialInput, s' = initial, noPremature' = true, atomicPage' = true
  }

  pure def cycle(x: State, i: Input): bool =
    i.cursor != 0 and (i.cursor == x.token or x.seen.contains(i.cursor))

  pure def regular(x: State, i: Input): bool =
    x.active and x.scan != "done" and x.attempted < 5
      and i.op == "page" and i.variant == "valid" and not(cycle(x, i))

  pure def sealed(x: State, i: Input): bool =
    regular(x, i) and i.cursor == 0 and x.scan != "suffix"

  pure def history(x: State): (str, int, Set[int], int, int, bool, Set[int]) =
    (x.scan, x.token, x.seen, x.stagedMax, x.sinceId, x.complete, x.recent)

  pure def openTurn(x: State, i: Input): State = {
    val started = { ...x, turns: x.turns + 1 }
    val lookedUp = { ...started, ownerReads: x.ownerReads + 1 }
    if (i.variant == "bad_budget" or i.variant == "bad_right")
      { ...started, stop: i.variant }
    else if (Set("bad_pending", "wrong_owner", "unavailable_owner").contains(i.variant))
      { ...lookedUp, active: false, stop: i.variant }
    else if (i.variant != x.identity and i.variant != "growth") {
      ...initial, identity: i.variant, scan: "whole", stagedMax: 0, sinceId: 0,
      ownerReads: lookedUp.ownerReads, attempted: x.attempted, usage: x.usage,
      authorDeltas: x.authorDeltas, active: true, turns: started.turns
    } else { ...lookedUp, active: true, stop: "none", posts: Set(),
      growth: x.growth or (i.variant == "growth" and x.pending and x.scan != "done") }
  }

  pure def acceptPage(x: State, i: Input): State = {
    val top = if (i.post > x.stagedMax) i.post else x.stagedMax
    val common = { ...x, attempted: x.attempted + 1, usage: x.usage + 1,
      authorDeltas: x.authorDeltas + 1, stagedMax: top, recent: x.recent.union(Set(i.post)),
      posts: if (x.recent.contains(i.post)) x.posts else x.posts.union(Set(i.post)) }
    if (i.cursor != 0)
      { ...common, token: i.cursor, seen: x.seen.union(Set(x.token)), pending: true }
    else if (x.scan == "suffix")
      { ...common, scan: "prefix", token: 0, seen: Set(), pending: true }
    else
      { ...common, scan: "done", token: 0, seen: Set(), sinceId: top,
        pending: false, complete: not(x.growth), stop: if (x.growth) "window-growth" else "none" }
  }

  pure def advance(x: State, i: Input, premature: bool): State =
    if (i.op == "open" and not(x.active) and x.turns < 3) openTurn(x, i)
    else if (not(x.active)) x
    else if (i.op == "stop")
      { ...x, active: false, stop: i.variant }
    else if (regular(x, i)) {
      val accepted = acceptPage(x, i)
      if (premature) { ...accepted, sinceId: accepted.stagedMax } else accepted
    } else if (i.op == "page" and x.scan != "done" and x.attempted < 5) {
      { ...x, active: false, stop: "gateway-failure", attempted: x.attempted + 1, usage: x.usage + 1 }
    } else if (i.op == "head" and i.variant == "reuse" and x.freshHead) x
    else if ((i.op == "head" and x.pending and x.growth or i.op == "sample")
      and i.variant != "reuse" and x.attempted < 5) {
      val used = { ...x, attempted: x.attempted + 1, usage: x.usage + 1 }
      if (i.variant == "failure") used
      else { ...used, freshHead: x.freshHead or (i.op == "head" and i.variant != "open_window"),
        posts: x.posts.union(Set(i.post)),
        authorDeltas: x.authorDeltas + 1 }
    } else x

  action apply(i: Input, premature: bool): bool = {
    val updatedState = advance(s, i, premature)
    all {
      input' = i, s' = updatedState,
      noPremature' = (updatedState.identity == s.identity and updatedState.sinceId != s.sinceId
        implies sealed(s, i)),
      atomicPage' = ((i.op != "open" and not(regular(s, i)) implies history(s) == history(updatedState))
        and (i.op == "page" and updatedState.attempted > s.attempted and not(regular(s, i))
          implies updatedState.posts == s.posts and updatedState.authorDeltas == s.authorDeltas))
    }
  }

  action turn(kind: str, detail: str): bool =
    apply({ ...initialInput, op: kind, variant: detail }, false)
  action page(detail: str, token: int, id: int): bool =
    apply({ op: "page", variant: detail, cursor: token, post: id }, false)
  action checkHead(detail: str): bool =
    apply({ op: "head", variant: detail, cursor: 0, post: 43 }, false)
  action sample(detail: str): bool =
    apply({ op: "sample", variant: detail, cursor: 0, post: 43 }, false)

  action step = any {
    turn("open", "original"), turn("open", "other_owner"), turn("open", "other_query"),
    turn("open", "wrong_owner"), turn("open", "unavailable_owner"),
    turn("open", "bad_budget"), turn("open", "bad_right"), turn("open", "other_depth"), turn("open", "other_config"), turn("open", "bad_pending"), turn("open", "growth"),
    turn("stop", "cancelled"), turn("stop", "page-budget"), turn("stop", "lag_deadline"),
    page("valid", 1, 42), page("valid", 2, 42), page("valid", 0, 42),
    page("invalid_late_row", 0, 43), page("provider_failure", 0, 0),
    page("body_budget", 0, 43),
    checkHead("valid"), checkHead("failure"), checkHead("reuse"), checkHead("open_window"),
    checkHead("stale_signature"), sample("valid"), sample("failure")
  }

  val safe = all {
    noPremature, atomicPage, s.attempted == s.usage, s.authorDeltas <= s.usage,
    s.ownerReads <= s.turns, s.active implies s.ownerReads > 0,
    s.sinceId <= s.stagedMax, s.complete == (s.scan == "done" and not(s.growth)),
    s.pending implies not(s.complete),
    s.token != 0 implies (s.pending and not(s.seen.contains(s.token)))
  }

  // Dedicated mutation search. The normal step relation has no mutant branch.
  action prematureStep = any {
    turn("open", "original"),
    apply({ op: "page", variant: "valid", cursor: 1, post: 42 }, true)
  }
  val no_premature_advancement = noPremature

  run suffix_prefix_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).expect(safe and s.pending and s.sinceId == 9)
    .then(turn("open", "original")).then(page("valid", 0, 42))
    .expect(safe and s.scan == "prefix" and s.token == 0 and s.sinceId == 9)
    .then(page("valid", 0, 8)).expect(safe and s.complete and s.sinceId == 42)
  run failed_page_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(page("provider_failure", 0, 0))
    .expect(safe and s.pending and s.token == 1 and s.sinceId == 9 and s.usage == 2 and s.authorDeltas == 1)
  run malformed_page_run = init.then(turn("open", "original")).then(page("invalid_late_row", 0, 43))
    .expect(safe and s.posts == Set() and s.sinceId == 9 and s.usage == 1)
  run body_budget_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(page("body_budget", 0, 43)).expect(safe and s.token == 1 and s.usage == 2 and s.authorDeltas == 1)
  run cursor_cycle_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(page("valid", 2, 42)).then(page("valid", 1, 42))
    .expect(safe and s.token == 2 and s.usage == 3 and s.authorDeltas == 2)
  run fresh_head_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).then(turn("open", "growth"))
    .then(checkHead("failure")).expect(safe and not(s.freshHead) and s.token == 1)
    .then(checkHead("valid")).then(turn("stop", "page-budget")).then(turn("open", "growth"))
    .then(checkHead("reuse"))
    .expect(safe and s.freshHead and s.token == 1 and s.sinceId == 9 and s.usage == 3)
  run open_head_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).then(turn("open", "growth"))
    .then(checkHead("open_window")).expect(safe and not(s.freshHead) and s.token == 1 and s.usage == 2)
  run stale_head_signature_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).then(turn("open", "growth"))
    .then(checkHead("valid")).then(turn("stop", "page-budget")).then(turn("open", "growth"))
    .then(checkHead("stale_signature")).expect(safe and s.freshHead and s.token == 1 and s.usage == 3)
  run sampled_run = init.then(turn("open", "original")).then(sample("failure")).then(sample("valid"))
    .expect(safe and s.sinceId == 9 and s.token == 0 and s.posts == Set(43) and s.usage == 2)
  run owner_change_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).then(turn("open", "other_owner"))
    .expect(safe and s.sinceId == 0 and not(s.pending) and s.scan == "whole")
  run query_change_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).then(turn("open", "other_query"))
    .expect(safe and s.token == 0 and not(s.pending))
  run depth_change_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).then(turn("open", "other_depth"))
    .expect(safe and s.token == 0 and not(s.pending))
  run config_change_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).then(turn("open", "other_config"))
    .expect(safe and s.token == 0 and not(s.pending))
  run bad_pending_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).then(turn("open", "bad_pending"))
    .then(page("valid", 0, 42)).expect(safe and s.stop == "bad_pending" and s.ownerReads == 2 and s.usage == 1)
  run denied_run = init.then(turn("open", "bad_right")).then(page("valid", 0, 42))
    .expect(safe and s.ownerReads == 0 and s.usage == 0 and s.stop == "bad_right")
  run preflight_budget_run = init.then(turn("open", "bad_budget")).then(page("valid", 0, 42))
    .expect(safe and s.ownerReads == 0 and s.usage == 0 and s.stop == "bad_budget")
  run owner_refusal_run = init.then(turn("open", "wrong_owner")).then(page("valid", 0, 42))
    .expect(safe and s.ownerReads == 1 and s.usage == 0 and s.stop == "wrong_owner")
  run owner_unavailable_run = init.then(turn("open", "unavailable_owner")).then(page("valid", 0, 42))
    .expect(safe and s.ownerReads == 1 and s.usage == 0 and s.stop == "unavailable_owner")
  run cancel_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "cancelled")).then(page("valid", 0, 42))
    .expect(safe and s.pending and s.token == 1 and s.usage == 1)
  run lag_deadline_run = init.then(turn("open", "original")).then(turn("stop", "lag_deadline"))
    .then(page("valid", 0, 42)).expect(safe and s.usage == 0 and s.sinceId == 9)
  run window_growth_run = init.then(turn("open", "original")).then(page("valid", 1, 42))
    .then(turn("stop", "page-budget")).then(turn("open", "growth")).then(page("valid", 0, 42))
    .then(page("valid", 0, 8))
    .expect(safe and not(s.pending) and not(s.complete) and s.sinceId == 42 and s.stop == "window-growth")
}
