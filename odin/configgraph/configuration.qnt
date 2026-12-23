module configuration {
  // One local profile served to one launch at a time. `s` holds the launch
  // counters and the stored settings. `inp` carries every step's operation and
  // inputs so a production replay can drive odin/configgraph and
  // odin/localconfig from the trace alone.
  // grant: 0 none, 1 read, 2 update-appearance.
  // root: 1 configuration query, 2 update mutation, 3 any other root.
  // name: 1 the granted name, 2 another name.
  // color: 0 invalid as input and absent on disk, 1 light, 2 dark, 3 system.
  // Leaf ids: 0 stored default, 1 alpha, 2 beta. Revision TOP stands for u64 max.
  pure val TOP = 99

  type S = {
    grant: int, attempts: int, dispatches: int, writes: int, replaced: int, confirmed: int, replies: int,
    disk: str, held: bool, rev: int, rs: int, ar: int, color: int, reason: str
  }
  type Inp = { op: str, grant: int, root: int, name: int, ex: int, color: int, rs: int, ar: int }
  var s: S
  var inp: Inp

  pure def mk(o: str): Inp = { op: o, grant: 0, root: 0, name: 0, ex: 0, color: 0, rs: 0, ar: 0 }

  action init: bool = all {
    s' = { grant: 0, attempts: 0, dispatches: 0, writes: 0, replaced: 0, confirmed: 0, replies: 0,
           disk: "missing", held: false, rev: 0, rs: 0, ar: 0, color: 0, reason: "none" },
    inp' = mk("start")
  }

  action seed_profile(rs: int, ar: int, color: int): bool = all {
    s.disk == "missing",
    s' = { ...s, disk: "ok", rev: 1, rs: rs, ar: ar, color: color, reason: "ok" },
    inp' = { ...mk("seed"), rs: rs, ar: ar, color: color }
  }

  // A new process: every launch counter starts at zero.
  action launch(g: int): bool = all {
    s' = { ...s, grant: g, attempts: 0, dispatches: 0, writes: 0, replaced: 0, confirmed: 0, replies: 0, reason: "ok" },
    inp' = { ...mk("launch"), grant: g }
  }

  pure def allowed(g: int, root: int): bool = or { g == 1 and root == 1, g == 2 and root == 2 }

  pure def read_next(c: S): S =
    if (c.disk == "ok") { ...c, dispatches: 1, replies: 1, reason: "ok" }
    else if (c.disk == "missing") { ...c, dispatches: 1, reason: "missing" }
    else { ...c, dispatches: 1, reason: "invalid" }

  // Request admission before any owner call.
  pure def probe(name: int, ex: int, color: int): str =
    if (name != 1) "bad_profile"
    else if (ex == 0) "bad_revision"
    else if (color == 0) "bad_value"
    else if (ex == TOP) "revision_exhausted"
    else "ok"

  pure def write_next(c: S, ex: int, color: int, durable: bool): S =
    pure val d = { ...c, dispatches: 1, writes: 1 }
    if (d.disk == "missing") { ...d, reason: "missing" }
    else if (d.held) { ...d, reason: "busy" }
    else if (d.disk == "corrupt") { ...d, reason: "invalid" }
    else if (ex != d.rev) { ...d, reason: "stale_revision" }
    else if (durable) { ...d, rev: d.rev + 1, color: color, replaced: 1, confirmed: 1, replies: 1, reason: "ok" }
    else { ...d, rev: d.rev + 1, color: color, replaced: 1, reason: "uncertain_durability" }

  pure def request_next(c: S, root: int, name: int, ex: int, color: int, durable: bool): S =
    if (c.grant == 0) { ...c, reason: "unlaunched" }
    else if (c.attempts == 1) { ...c, reason: "spent" }
    else if (not(allowed(c.grant, root))) { ...c, attempts: 1, reason: "denied" }
    else if (root == 1) read_next({ ...c, attempts: 1 })
    else if (probe(name, ex, color) != "ok") { ...c, attempts: 1, reason: probe(name, ex, color) }
    else write_next({ ...c, attempts: 1 }, ex, color, durable)

  action request(root: int, name: int, ex: int, color: int): bool = all {
    s' = request_next(s, root, name, ex, color, true),
    inp' = { ...mk("request"), root: root, name: name, ex: ex, color: color }
  }

  // The directory sync after the rename fails.
  action uncertain_request(ex: int, color: int): bool = all {
    s.grant == 2, s.attempts == 0, s.disk == "ok", not(s.held), ex == s.rev, ex != TOP, color != 0,
    s' = request_next(s, 2, 1, ex, color, false),
    inp' = { ...mk("uncertain"), root: 2, name: 1, ex: ex, color: color }
  }

  action hold_lock: bool = all {
    s.disk != "missing", not(s.held),
    s' = { ...s, held: true, reason: "ok" },
    inp' = mk("hold")
  }

  action release_lock: bool = all {
    s.held,
    s' = { ...s, held: false, reason: "ok" },
    inp' = mk("release")
  }

  action corrupt_file: bool = all {
    s.disk != "missing",
    s' = { ...s, disk: "corrupt", rev: 0, rs: 0, ar: 0, color: 0, reason: "ok" },
    inp' = mk("corrupt")
  }

  action exhaust_revision: bool = all {
    s.disk == "ok",
    s' = { ...s, rev: TOP, reason: "ok" },
    inp' = mk("exhaust")
  }

  action step = {
    nondet g = oneOf(Set(1, 2))
    nondet root = oneOf(Set(1, 2, 3))
    nondet name = oneOf(Set(1, 2))
    nondet ex = oneOf(Set(0, 1, 2, 3, 99))
    nondet color = oneOf(Set(0, 1, 2, 3))
    nondet rs = oneOf(Set(0, 1))
    nondet ar = oneOf(Set(0, 2))
    any {
      seed_profile(rs, ar, color), launch(g), request(root, name, ex, color), uncertain_request(ex, color),
      hold_lock, release_lock, corrupt_file, exhaust_revision
    }
  }

  def once = and { s.replies <= s.attempts, s.writes <= s.attempts, s.dispatches <= s.attempts, s.attempts <= 1 }
  def chain =
    if (s.grant == 2) and { s.replies <= s.confirmed, s.confirmed <= s.replaced, s.replaced <= s.writes }
    else and { s.writes == 0, s.replaced == 0, s.confirmed == 0 }
  def safe = and { once, chain, s.disk != "ok" or s.rev >= 1 }

  run read_run = init.then(seed_profile(1, 2, 0)).then(launch(1)).then(request(1, 1, 1, 0)).then(request(1, 1, 1, 0))
    .expect(s.reason == "spent" and s.replies == 1 and s.rev == 1 and safe)
  run denial_run = init.then(seed_profile(0, 0, 0)).then(launch(1)).then(request(2, 1, 1, 2))
    .then(launch(2)).then(request(1, 1, 1, 0)).then(launch(2)).then(request(3, 1, 1, 1))
    .expect(s.reason == "denied" and s.rev == 1 and s.color == 0 and safe)
  run name_run = init.then(seed_profile(0, 0, 0)).then(launch(2)).then(request(2, 2, 1, 2))
    .expect(s.reason == "bad_profile" and s.rev == 1 and s.writes == 0 and safe)
  run syntax_run = init.then(seed_profile(0, 0, 0)).then(launch(2)).then(request(2, 1, 0, 2))
    .then(launch(2)).then(request(2, 1, 1, 0))
    .expect(s.reason == "bad_value" and s.rev == 1 and s.writes == 0 and safe)
  run write_run = init.then(seed_profile(1, 2, 0)).then(launch(2)).then(request(2, 1, 1, 2)).then(request(2, 1, 2, 1))
    .then(launch(2)).then(request(2, 1, 2, 2)).then(launch(1)).then(request(1, 1, 1, 0))
    .expect(s.rev == 3 and s.rs == 1 and s.ar == 2 and s.color == 2 and s.reason == "ok" and safe)
  run compete_run = init.then(seed_profile(0, 0, 0)).then(launch(2)).then(request(2, 1, 1, 2))
    .then(launch(2)).then(request(2, 1, 1, 1)).then(launch(2)).then(request(2, 1, 2, 1))
    .expect(s.rev == 3 and s.color == 1 and s.reason == "ok" and safe)
  run busy_run = init.then(seed_profile(0, 0, 0)).then(hold_lock).then(launch(2)).then(request(2, 1, 1, 2))
    .then(release_lock).then(launch(2)).then(request(2, 1, 1, 2))
    .expect(s.rev == 2 and s.reason == "ok" and safe)
  run corrupt_run = init.then(seed_profile(0, 0, 0)).then(corrupt_file).then(launch(2)).then(request(2, 1, 1, 2))
    .then(launch(1)).then(request(1, 1, 1, 0))
    .expect(s.reason == "invalid" and s.replaced == 0 and safe)
  run missing_run = init.then(launch(2)).then(request(2, 1, 1, 2)).then(launch(1)).then(request(1, 1, 1, 0))
    .expect(s.disk == "missing" and s.reason == "missing" and safe)
  run exhausted_run = init.then(seed_profile(0, 0, 0)).then(exhaust_revision).then(launch(2)).then(request(2, 1, 99, 2))
    .then(launch(2)).then(request(2, 1, 1, 2))
    .expect(s.rev == TOP and s.reason == "stale_revision" and safe)
  run uncertain_run = init.then(seed_profile(0, 0, 0)).then(launch(2)).then(uncertain_request(1, 2))
    .then(launch(1)).then(request(1, 1, 1, 0))
    .expect(s.rev == 2 and s.color == 2 and s.reason == "ok" and safe)
}
