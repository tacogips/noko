module modelconfig {
  // Two routes of odin/modelconfig: codex (route 1, Restricted syntax) and
  // openai (route 2, Open syntax). A refresh is split into the fetch, which
  // holds a listing, and the commit, which reads the config again, so a user set
  // or clear can happen between them. A failed fetch never commits. Restart
  // renders the config and parses it back.
  //
  // Model codes: 0 absent, 1 "fake-a", 2 "fake-b", 3 "vend/fake" (codex syntax
  // refuses it), 4 "fake-z" (in no list). Revision MAXREV stands for the largest
  // production revision.
  type Entry = { user: int, fetched: int, previous: int, src: bool, list: List[int] }
  type Pending = { live: bool, list: List[int], declared: int }
  type World = { rev: int, a: Entry, b: Entry, pa: Pending, pb: Pending, reason: str, origin: str, model: int }
  type Inp = { op: str, r: int, m: int, list: List[int], declared: int }
  var s: World
  var inp: Inp

  pure val MAXREV = 1000
  pure val noentry: Entry = { user: 0, fetched: 0, previous: 0, src: false, list: [] }
  pure val nopending: Pending = { live: false, list: [], declared: 0 }

  pure def has(l: List[int], v: int): bool = l.indices().exists(i => l[i] == v)
  pure def syntaxOk(r: int, m: int): bool = m != 3 or r == 2
  pure def entry(w: World, r: int): Entry = if (r == 1) w.a else w.b
  pure def pending(w: World, r: int): Pending = if (r == 1) w.pa else w.pb
  pure def putEntry(w: World, r: int, e: Entry): World = if (r == 1) { ...w, a: e } else { ...w, b: e }
  pure def putPending(w: World, r: int, p: Pending): World = if (r == 1) { ...w, pa: p } else { ...w, pb: p }
  pure def quiet(w: World, why: str): World = { ...w, reason: why, origin: "", model: 0 }

  pure def commitWhy(w: World, r: int): str = {
    val p = pending(w, r)
    if (p.list.length() == 0) "empty"
    else if (p.declared != 0 and (not(syntaxOk(r, p.declared)) or not(has(p.list, p.declared)))) "bad_default"
    else if (w.rev >= MAXREV) "exhausted"
    else "ok"
  }

  pure def committed(w: World, r: int): World = {
    val p = pending(w, r)
    val old = entry(w, r)
    val prev = if (p.declared != old.fetched and old.fetched != 0) old.fetched else old.previous
    val e = { user: old.user, fetched: p.declared, previous: prev, src: true, list: p.list }
    { ...putEntry(w, r, e), rev: w.rev + 1 }
  }

  pure def userWhy(w: World, r: int, m: int): str =
    if (m != 0 and not(syntaxOk(r, m))) "bad_model" else if (w.rev >= MAXREV) "exhausted" else "ok"

  pure def resolved(e: Entry, explicit: int): (str, int) =
    if (explicit != 0) ("explicit", explicit)
    else if (e.user != 0) ("user", e.user)
    else if (e.fetched != 0) ("fetched", e.fetched)
    else ("none", 0)

  action init: bool = all {
    s' = { rev: 0, a: noentry, b: noentry, pa: nopending, pb: nopending, reason: "ok", origin: "", model: 0 },
    inp' = { op: "start", r: 0, m: 0, list: [], declared: 0 }
  }

  action fetch(r: int, l: List[int], d: int): bool = all {
    s' = quiet(putPending(s, r, { live: true, list: l, declared: d }), "ok"),
    inp' = { op: "fetch", r: r, m: 0, list: l, declared: d }
  }

  action failFetch(r: int): bool = all {
    pending(s, r).live,
    s' = quiet(putPending(s, r, nopending), "fetch_failed"),
    inp' = { op: "fail", r: r, m: 0, list: [], declared: 0 }
  }

  action commit(r: int): bool = {
    val why = commitWhy(s, r)
    all {
      pending(s, r).live,
      s' = quiet(putPending(if (why == "ok") committed(s, r) else s, r, nopending), why),
      inp' = { op: "commit", r: r, m: 0, list: [], declared: 0 }
    }
  }

  action user(r: int, m: int): bool = {
    val why = userWhy(s, r, m)
    val after = if (why == "ok") { ...putEntry(s, r, { ...entry(s, r), user: m }), rev: s.rev + 1 } else s
    all {
      s' = quiet(after, why),
      inp' = { op: "user", r: r, m: m, list: [], declared: 0 }
    }
  }

  action ask(r: int, m: int): bool = {
    val got = resolved(entry(s, r), m)
    all {
      s' = { ...s, reason: "ok", origin: got._1, model: got._2 },
      inp' = { op: "resolve", r: r, m: m, list: [], declared: 0 }
    }
  }

  action restart: bool = all {
    s' = quiet({ ...s, pa: nopending, pb: nopending }, "ok"),
    inp' = { op: "restart", r: 0, m: 0, list: [], declared: 0 }
  }

  action exhaust: bool = all {
    s.rev > 0,
    s' = quiet({ ...s, rev: MAXREV }, "ok"),
    inp' = { op: "exhaust", r: 0, m: 0, list: [], declared: 0 }
  }

  pure val LISTS: Set[List[int]] = Set([], [1], [2], [1, 2], [2, 1], [3, 1])

  action step: bool = {
    nondet r = Set(1, 2).oneOf()
    nondet m = 0.to(3).oneOf()
    nondet l = LISTS.oneOf()
    nondet d = 0.to(4).oneOf()
    any { fetch(r, l, d), failFetch(r), commit(r), user(r, m), ask(r, m), restart, exhaust }
  }

  // A fetched default is always one the source listed, and it passes the route's
  // syntax. A route without a source holds no fetched state.
  pure def entryOk(r: int, e: Entry): bool =
    (e.fetched == 0 or (e.src and has(e.list, e.fetched) and syntaxOk(r, e.fetched))) and
    (e.src or (e.previous == 0 and e.list.length() == 0))
  val entries = entryOk(1, s.a) and entryOk(2, s.b)
  val bounded = s.rev >= 0 and s.rev <= MAXREV + 0
  val userSyntax = (s.a.user == 0 or syntaxOk(1, s.a.user)) and (s.b.user == 0 or syntaxOk(2, s.b.user))
  val inv: bool = entries and bounded and userSyntax

  run refresh_keeps_user_run = init.then(user(1, 2)).then(fetch(1, [1, 2], 1)).then(commit(1)).then(ask(1, 0))
  run user_over_fetched_run = init.then(fetch(1, [1, 2], 1)).then(commit(1)).then(user(1, 2)).then(ask(1, 0))
  run explicit_wins_run = init.then(user(2, 1)).then(ask(2, 3)).then(ask(2, 0)).then(user(2, 0)).then(ask(2, 0))
  run failure_run = init.then(fetch(1, [1], 1)).then(commit(1)).then(fetch(1, [2], 2)).then(failFetch(1)).then(ask(1, 0))
  run concurrent_set_run = init.then(fetch(1, [1], 1)).then(user(1, 2)).then(commit(1)).then(ask(1, 0))
  run concurrent_clear_run = init.then(user(2, 2)).then(fetch(2, [1], 1)).then(user(2, 0)).then(commit(2)).then(ask(2, 0))
  run previous_run = init.then(fetch(1, [1, 2], 1)).then(commit(1)).then(fetch(1, [1, 2], 2)).then(commit(1)).then(fetch(1, [1, 2], 2)).then(commit(1)).then(fetch(1, [1, 2], 0)).then(commit(1))
  run bad_default_run = init.then(fetch(1, [1], 4)).then(commit(1)).then(fetch(1, [3, 1], 3)).then(commit(1)).then(fetch(2, [3, 1], 3)).then(commit(2))
  run restart_run = init.then(user(1, 1)).then(fetch(2, [3, 1], 3)).then(commit(2)).then(restart).then(ask(2, 0))
  run exhausted_run = init.then(user(1, 1)).then(exhaust).then(user(1, 2)).then(fetch(2, [1], 1)).then(commit(2))
  run empty_run = init.then(fetch(1, [], 0)).then(commit(1))
}
