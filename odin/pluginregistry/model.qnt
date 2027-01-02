module model {
  // Two scoped registries. The user store holds alpha (enabled), beta
  // (disabled) and ghost (enabled, untiered so hidden). The project store
  // holds another alpha. `s` is the observable state and `inp` carries every
  // operation input, so production replay runs from inputs alone. `drift`
  // means the user alpha manifest no longer matches its digest.
  type Entry = { enabled: bool, updated: int }
  type View = {
    ua: Entry, ub: Entry, ug: Entry, pa: Entry,
    drift: bool, journal: bool,
    rows: List[str], hidden: bool, result: str, writes: int, lines: int
  }
  type Input = { op: str, scope: str, id: str, want: bool, now: int, fmt: str, events: int }

  var s: View
  var inp: Input

  pure def blank(o: str): Input =
    { op: o, scope: "user", id: "alpha", want: false, now: 0, fmt: "text", events: 0 }

  action init: bool = all {
    s' = {
      ua: { enabled: true, updated: 10 }, ub: { enabled: false, updated: 10 },
      ug: { enabled: true, updated: 10 }, pa: { enabled: true, updated: 10 },
      drift: false, journal: false,
      rows: List(), hidden: false, result: "ok", writes: 0, lines: 0
    },
    inp' = blank("start")
  }

  pure def cleared(v: View): View = { ...v, rows: List(), hidden: false, lines: 0 }

  pure def known(scope: str, id: str): bool =
    if (scope == "user") (id == "alpha" or id == "beta") else id == "alpha"

  pure def entry(v: View, scope: str, id: str): Entry =
    if (scope == "project") v.pa
    else if (id == "alpha") v.ua
    else v.ub

  pure def store_entry(v: View, scope: str, id: str, changed: Entry): View =
    if (scope == "project") { ...v, pa: changed }
    else if (id == "alpha") { ...v, ua: changed }
    else { ...v, ub: changed }

  pure def token_alpha(e: Entry, f: str): str =
    if (f == "json") (if (e.enabled) "alpha-on-v1" else "alpha-off-v1")
    else (if (e.enabled) "alpha-on" else "alpha-off")

  pure def token_beta(e: Entry, f: str): str =
    if (f == "json") (if (e.enabled) "beta-on-v1" else "beta-off-v1")
    else (if (e.enabled) "beta-on" else "beta-off")

  pure def listed(v: View, scope: str, f: str): View =
    if (v.journal) { ...cleared(v), result: "journal" }
    else if (f == "json" and scope == "user" and v.drift) { ...cleared(v), result: "mismatch" }
    else if (scope == "user")
      { ...cleared(v), result: "ok", hidden: true, rows: List(token_alpha(v.ua, f), token_beta(v.ub, f)) }
    else { ...cleared(v), result: "ok", rows: List(token_alpha(v.pa, f)) }

  pure def changed_view(v: View, scope: str, id: str, want: bool, now: int): View =
    val e = entry(v, scope, id)
    val c = cleared(v)
    if (e.enabled == want) { ...c, result: "ok" }
    else if (now < e.updated) { ...c, result: "stale" }
    else store_entry({ ...c, result: "ok", writes: c.writes + 1 }, scope, id, { enabled: want, updated: now })

  pure def toggled(v: View, scope: str, id: str, want: bool, now: int): View =
    if (v.journal) { ...cleared(v), result: "journal" }
    else if (not(known(scope, id))) { ...cleared(v), result: "absent" }
    else if (want and v.drift and scope == "user" and id == "alpha") { ...cleared(v), result: "mismatch" }
    else changed_view(v, scope, id, want, now)

  pure def logged(v: View, scope: str, id: str, events: int): View =
    if (v.journal) { ...cleared(v), result: "journal" }
    else if (not(known(scope, id))) { ...cleared(v), result: "absent" }
    else { ...cleared(v), result: "ok", lines: events }

  action list_scope(scope: str, f: str): bool = all {
    s' = listed(s, scope, f),
    inp' = { ...blank("list"), scope: scope, fmt: f }
  }

  action toggle(scope: str, id: str, want: bool, now: int): bool = all {
    s' = toggled(s, scope, id, want, now),
    inp' = { ...blank("toggle"), scope: scope, id: id, want: want, now: now }
  }

  action read_log(scope: str, id: str, events: int): bool = all {
    s' = logged(s, scope, id, events),
    inp' = { ...blank("log"), scope: scope, id: id, events: events }
  }

  action change_manifest: bool = all {
    s' = { ...cleared(s), drift: true, result: "ok" },
    inp' = blank("drift")
  }

  action leave_journal: bool = all {
    s' = { ...cleared(s), journal: true, result: "ok" },
    inp' = blank("journal")
  }

  action step = {
    nondet scope = oneOf(Set("user", "project"))
    nondet id = oneOf(Set("alpha", "beta", "ghost", "zeta"))
    nondet want = oneOf(Set(true, false))
    nondet now = oneOf(Set(5, 20, 30))
    nondet f = oneOf(Set("text", "json"))
    nondet events = oneOf(Set(0, 1, 2))
    any {
      list_scope(scope, f), toggle(scope, id, want, now), read_log(scope, id, events),
      change_manifest, leave_journal
    }
  }

  val safe = and {
    s.ug.enabled, s.ug.updated == 10,
    s.ua.updated >= 10, s.ub.updated >= 10, s.pa.updated >= 10
  }

  run list_run = init.then(list_scope("user", "text")).then(list_scope("user", "json"))
    .then(list_scope("project", "json"))
    .expect(s.result == "ok" and safe)
  run toggle_run = init.then(toggle("user", "alpha", false, 20)).then(list_scope("user", "json"))
    .then(toggle("user", "alpha", true, 30))
    .expect(s.ua.enabled and s.writes == 2 and safe)
  run repeat_run = init.then(toggle("user", "beta", false, 20)).then(toggle("user", "alpha", true, 30))
    .expect(s.writes == 0 and s.ub.updated == 10 and safe)
  run scope_run = init.then(toggle("project", "alpha", false, 20)).then(list_scope("user", "text"))
    .then(list_scope("project", "text"))
    .expect(s.ua.enabled and not(s.pa.enabled) and safe)
  run hidden_run = init.then(toggle("user", "ghost", false, 20)).then(read_log("user", "ghost", 1))
    .then(list_scope("user", "text"))
    .expect(s.hidden and safe)
  run absent_run = init.then(toggle("user", "zeta", true, 20)).then(toggle("project", "beta", true, 20))
    .expect(s.result == "absent" and s.writes == 0 and safe)
  run mismatch_run = init.then(change_manifest).then(toggle("user", "alpha", true, 20))
    .then(list_scope("user", "json")).then(toggle("user", "alpha", false, 20))
    .expect(s.writes == 1 and safe)
  run stale_run = init.then(toggle("user", "alpha", false, 5))
    .expect(s.result == "stale" and s.writes == 0 and safe)
  run log_run = init.then(read_log("user", "alpha", 2)).then(read_log("project", "alpha", 0))
    .expect(s.result == "ok" and safe)
  run journal_run = init.then(leave_journal).then(list_scope("user", "text"))
    .then(toggle("user", "alpha", false, 20)).then(read_log("user", "alpha", 1))
    .expect(s.result == "journal" and s.writes == 0 and safe)
}
