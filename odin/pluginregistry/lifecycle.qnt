module lifecycle {
  // Two scoped registries with two IDs. The user store holds an installed
  // alpha with Write and a linked beta. The project store holds a remote
  // alpha. `inp` carries every operation input, so production replay runs
  // from inputs alone. `drift` means registered content no longer verifies.
  // `tick` counts equal-time replacements.
  type Entry = {
    present: bool, linked: bool, remote: bool, tier: str, digest: int,
    updated: int, tick: int, enabled: bool, drift: bool, effective: str
  }
  type View = {
    ua: Entry, ub: Entry, pa: Entry, pb: Entry,
    journal: bool, result: str, writes: int, ids: List[str]
  }
  type Input = {
    op: str, verb: str, scope: str, id: str, digest: int, tier: str,
    explicit: bool, confirmed: bool, now: int, query: str
  }

  var s: View
  var inp: Input

  pure val empty_entry: Entry = {
    present: false, linked: false, remote: false, tier: "Read", digest: 0,
    updated: 0, tick: 0, enabled: false, drift: false, effective: "none"
  }

  pure def sealed(e: Entry): Entry =
    { ...e, effective: if (e.present and not(e.drift)) e.tier else "none" }

  pure def registered(linked: bool, remote: bool, tier: str): Entry =
    sealed({ ...empty_entry, present: true, linked: linked, remote: remote,
      tier: tier, digest: 1, updated: 10, enabled: true })

  pure def blank(o: str): Input = {
    op: o, verb: "none", scope: "user", id: "alpha", digest: 1, tier: "Read",
    explicit: false, confirmed: false, now: 0, query: ""
  }

  action init: bool = all {
    s' = {
      ua: registered(false, false, "Write"), ub: registered(true, false, "Read"),
      pa: registered(false, true, "Write"), pb: empty_entry,
      journal: false, result: "ok", writes: 0, ids: List()
    },
    inp' = blank("start")
  }

  pure def entry_of(v: View, scope: str, id: str): Entry =
    if (scope == "user") (if (id == "alpha") v.ua else v.ub)
    else (if (id == "alpha") v.pa else v.pb)

  pure def with_entry(v: View, scope: str, id: str, e: Entry): View =
    if (scope == "user") (if (id == "alpha") { ...v, ua: e } else { ...v, ub: e })
    else (if (id == "alpha") { ...v, pa: e } else { ...v, pb: e })

  pure def chosen(i: Input): str = if (i.explicit) i.tier else "Read"

  pure def refused(v: View, why: str): View = { ...v, result: why, ids: List() }

  pure def written(v: View, i: Input, e: Entry): View =
    with_entry({ ...v, result: "ok", writes: v.writes + 1, ids: List() }, i.scope, i.id, sealed(e))

  pure def added(v: View, i: Input, e: Entry): View =
    if (e.present) refused(v, "already")
    else written(v, i, { ...empty_entry, present: true, linked: i.verb == "link",
      tier: chosen(i), digest: i.digest, updated: i.now, enabled: true })

  pure def removed(v: View, i: Input, e: Entry): View =
    if (not(e.present)) refused(v, "absent")
    else if (i.verb == "unlink")
      (if (not(e.linked)) refused(v, "kind") else written(v, i, empty_entry))
    else if (e.linked) refused(v, "kind")
    else if (e.remote) refused(v, "remote")
    else if (e.drift) refused(v, "mismatch")
    else written(v, i, empty_entry)

  pure def replaced(v: View, i: Input, e: Entry): View =
    if (not(e.present)) refused(v, "absent")
    else if (e.linked) refused(v, "kind")
    else if (e.remote) refused(v, "remote")
    else if (e.drift) refused(v, "mismatch")
    else if (i.now < e.updated or (i.now == e.updated and e.tick > 0)) refused(v, "stale")
    else written(v, i, { ...e, tier: chosen(i), digest: i.digest, updated: i.now,
      tick: if (i.now == e.updated) 1 else 0 })

  pure def approved(v: View, i: Input, e: Entry): View =
    if (not(e.present)) refused(v, "absent")
    else if (e.remote) refused(v, "remote")
    else if (e.drift) refused(v, "mismatch")
    else if (not(i.explicit)) refused(v, "unconfirmed")
    else if (e.tier == i.tier) { ...v, result: "ok", ids: List() }
    else written(v, i, { ...e, tier: i.tier })

  pure def outcome(v: View, i: Input): View =
    val e = entry_of(v, i.scope, i.id)
    if (v.journal) refused(v, "journal")
    else if (i.explicit and not(i.confirmed)) refused(v, "unconfirmed")
    else if (i.verb == "install" or i.verb == "link") added(v, i, e)
    else if (i.verb == "unlink" or i.verb == "uninstall") removed(v, i, e)
    else if (i.verb == "update") replaced(v, i, e)
    else approved(v, i, e)

  pure def request(o: str, verb: str, scope: str, id: str, digest: int, tier: str,
      explicit: bool, confirmed: bool, now: int): Input =
    { ...blank(o), verb: verb, scope: scope, id: id, digest: digest, tier: tier,
      explicit: explicit, confirmed: confirmed, now: now }

  action commit_change(verb: str, scope: str, id: str, digest: int, tier: str,
      explicit: bool, confirmed: bool, now: int): bool =
    val i = request("commit", verb, scope, id, digest, tier, explicit, confirmed, now)
    all { s' = outcome(s, i), inp' = i }

  // Publication fails after the decision, so the committed state stays.
  action roll_back(verb: str, scope: str, id: str, digest: int, tier: str,
      explicit: bool, confirmed: bool, now: int): bool =
    val i = request("abort", verb, scope, id, digest, tier, explicit, confirmed, now)
    val decided = outcome(s, i)
    all {
      s' = if (decided.writes > s.writes) refused(s, "rolledback") else refused(s, decided.result),
      inp' = i
    }

  action change_source(scope: str, id: str): bool =
    val e = entry_of(s, scope, id)
    all {
      s' = with_entry({ ...s, result: "ok", ids: List() }, scope, id,
        if (e.present) sealed({ ...e, drift: true }) else e),
      inp' = { ...blank("drift"), scope: scope, id: id }
    }

  action leave_journal: bool = all {
    s' = { ...s, journal: true, result: "ok", ids: List() },
    inp' = blank("journal")
  }

  action reopen_store: bool = all {
    s' = { ...s, result: "ok", ids: List() },
    inp' = blank("reopen")
  }

  pure def matching(query: str): List[str] =
    if (query == "") List("anydoc", "gmail", "google-analytics", "google-documents",
      "google-service", "notion", "wrike", "x", "youtube")
    else if (query == "google") List("google-analytics", "google-documents", "google-service")
    else if (query == "x") List("x")
    else List()

  action query_ids(query: str): bool = all {
    s' = { ...s, result: "ok", ids: matching(query) },
    inp' = { ...blank("search"), query: query }
  }

  action step = {
    nondet verb = oneOf(Set("install", "link", "unlink", "uninstall", "update", "trust"))
    nondet scope = oneOf(Set("user", "project"))
    nondet id = oneOf(Set("alpha", "beta"))
    nondet digest = oneOf(Set(1, 2))
    nondet tier = oneOf(Set("Read", "Write", "Emit"))
    nondet explicit = oneOf(Set(true, false))
    nondet confirmed = oneOf(Set(true, false))
    nondet now = oneOf(Set(5, 10, 20))
    nondet query = oneOf(Set("", "google", "x", "Gmail"))
    any {
      commit_change(verb, scope, id, digest, tier, explicit, confirmed, now),
      roll_back(verb, scope, id, digest, tier, explicit, confirmed, now),
      change_source(scope, id), leave_journal, reopen_store, query_ids(query)
    }
  }

  pure def coherent(e: Entry): bool = and {
    e.effective == "none" or (e.present and not(e.drift) and e.effective == e.tier),
    e.present or e == empty_entry
  }

  val safe = and { coherent(s.ua), coherent(s.ub), coherent(s.pa), coherent(s.pb) }

  run install_run = init.then(commit_change("install", "project", "beta", 1, "Read", false, false, 20))
    .then(commit_change("install", "project", "beta", 2, "Read", false, false, 30))
    .expect(s.result == "already" and s.writes == 1 and safe)
  run link_run = init.then(commit_change("link", "project", "beta", 2, "Write", true, true, 20))
    .then(reopen_store)
    .expect(s.pb.linked and s.pb.tier == "Write" and safe)
  run update_run = init.then(commit_change("update", "user", "alpha", 2, "Read", false, false, 20))
    .expect(s.ua.tier == "Read" and s.ua.digest == 2 and safe)
  run elevate_run = init.then(commit_change("update", "user", "alpha", 1, "Emit", true, true, 10))
    .then(commit_change("update", "user", "alpha", 2, "Write", true, true, 10))
    .expect(s.result == "stale" and s.ua.tier == "Emit" and s.ua.tick == 1 and safe)
  run trust_run = init.then(commit_change("trust", "user", "alpha", 1, "Read", true, true, 20))
    .then(commit_change("trust", "user", "alpha", 1, "Emit", true, true, 20))
    .then(commit_change("trust", "user", "alpha", 1, "Emit", true, true, 20))
    .expect(s.writes == 2 and s.ua.tier == "Emit" and s.ua.updated == 10 and safe)
  run unlink_run = init.then(commit_change("unlink", "user", "alpha", 1, "Read", false, false, 20))
    .then(commit_change("unlink", "user", "beta", 1, "Read", false, false, 20))
    .expect(s.writes == 1 and not(s.ub.present) and safe)
  run uninstall_run = init.then(commit_change("uninstall", "user", "beta", 1, "Read", false, false, 20))
    .then(commit_change("uninstall", "user", "alpha", 1, "Read", false, false, 20))
    .then(commit_change("uninstall", "user", "alpha", 1, "Read", false, false, 20))
    .expect(s.result == "absent" and s.writes == 1 and safe)
  run drift_run = init.then(change_source("user", "alpha"))
    .then(commit_change("trust", "user", "alpha", 1, "Emit", true, true, 20))
    .then(commit_change("update", "user", "alpha", 2, "Read", false, false, 20))
    .then(commit_change("uninstall", "user", "alpha", 1, "Read", false, false, 20))
    .expect(s.result == "mismatch" and s.writes == 0 and s.ua.effective == "none" and safe)
  run broken_link_run = init.then(change_source("user", "beta"))
    .then(commit_change("unlink", "user", "beta", 1, "Read", false, false, 20))
    .expect(s.writes == 1 and safe)
  run remote_run = init.then(commit_change("uninstall", "project", "alpha", 1, "Read", false, false, 20))
    .then(commit_change("trust", "project", "alpha", 1, "Read", true, true, 20))
    .then(commit_change("update", "project", "alpha", 2, "Read", false, false, 20))
    .expect(s.result == "remote" and s.writes == 0 and safe)
  run unconfirmed_run = init.then(commit_change("install", "project", "beta", 1, "Write", true, false, 20))
    .then(commit_change("trust", "user", "alpha", 1, "Emit", true, false, 20))
    .expect(s.result == "unconfirmed" and s.writes == 0 and safe)
  run stale_run = init.then(commit_change("update", "user", "alpha", 2, "Read", false, false, 5))
    .expect(s.result == "stale" and safe)
  run journal_run = init.then(leave_journal)
    .then(commit_change("unlink", "user", "beta", 1, "Read", false, false, 20))
    .expect(s.result == "journal" and s.writes == 0 and safe)
  run rollback_run = init.then(roll_back("update", "user", "alpha", 2, "Emit", true, true, 20))
    .then(reopen_store).then(roll_back("unlink", "user", "alpha", 1, "Read", false, false, 20))
    .expect(s.writes == 0 and s.ua.tier == "Write" and safe)
  run search_run = init.then(query_ids("")).then(query_ids("google")).then(query_ids("x"))
    .then(query_ids("Gmail"))
    .expect(s.ids == List() and safe)
}
