module public_catalog {
  // One workflow ID that may exist as a mutable user entry and as an immutable
  // project entry. `inp` records every input so the replay needs nothing else.
  type State = {
    user: bool, reserved: bool, shadow: bool, active: bool,
    rev: int, writes: int, retired: int, removed: int, outcome: str
  }
  type Inp = {
    op: str, scope: str, origin: str, expected: int, fence: str, overwrite: bool,
    author: bool, deleter: bool, switcher: bool, joiner: bool, sources: int, retire: str
  }
  var s: State
  var inp: Inp
  var prev: State

  pure val START: State = {
    user: false, reserved: false, shadow: false, active: false,
    rev: 0, writes: 0, retired: 0, removed: 0, outcome: "init"
  }
  pure def plain(o: str): Inp = {
    op: o, scope: "auto", origin: "none", expected: 0, fence: "none", overwrite: false,
    author: true, deleter: true, switcher: true, joiner: true, sources: 2, retire: "deactivate"
  }

  action init = all { s' = START, prev' = START, inp' = plain("init") }

  pure def project_seen(x: State, i: Inp): bool = x.shadow and i.scope != "user"
  pure def user_seen(x: State, i: Inp): bool = x.user and i.scope != "project"

  // Which entry a target names. AUTO prefers the project entry.
  pure def target(x: State, i: Inp): str =
    if (i.origin == "blank") "bad_origin"
    else if (not(project_seen(x, i)) and not(user_seen(x, i))) "missing"
    else if (i.origin == "none") (if (project_seen(x, i)) "project" else "user")
    else if (i.origin == "user" and user_seen(x, i)) "user"
    else if (i.origin == "project" and project_seen(x, i)) "project"
    else "bad_origin"

  pure def permitted(i: Inp): bool =
    if (i.op == "register" or i.op == "update") i.author
    else if (i.op == "delete") i.author and i.deleter
    else if (i.op == "activate" or i.op == "deactivate") i.switcher
    else i.author and i.joiner and (i.retire != "delete" or i.deleter)

  pure def judge_register(x: State, i: Inp): str =
    if (not(x.shadow) and not(x.user)) (if (x.reserved) "duplicate" else "publish")
    else if (not(i.overwrite)) "duplicate"
    else if (x.shadow) "immutable"
    else "publish"

  pure def judge_change(x: State, i: Inp): str = {
    val found = target(x, i)
    if (found == "missing" or found == "bad_origin") found
    else if (found == "project") "immutable"
    else if (i.expected != 0 and i.expected != x.rev) "conflict"
    else if ((i.op == "activate" or i.op == "deactivate") and
      ((i.fence == "active" and not(x.active)) or (i.fence == "inactive" and x.active))) "conflict"
    else "publish"
  }

  // With a project entry present the first source is that immutable entry.
  pure def judge_join(x: State, i: Inp): str =
    if (i.sources < 2 or i.sources > 7) "invalid"
    else if (x.shadow) "immutable"
    else if (x.retired + x.removed > 0) "duplicate"
    else "publish"

  pure def judge(x: State, i: Inp): str =
    if (not(permitted(i))) "forbidden"
    else if (i.op == "register") judge_register(x, i)
    else if (i.op == "consolidate") judge_join(x, i)
    else judge_change(x, i)

  pure def publish(x: State, i: Inp): State =
    if (i.op == "register")
      { ...x, user: true, reserved: true, active: true, rev: x.rev + 1, writes: x.writes + 1, outcome: "publish" }
    else if (i.op == "update")
      { ...x, rev: x.rev + 1, writes: x.writes + 1, outcome: "publish" }
    else if (i.op == "delete")
      { ...x, user: false, active: false, rev: x.rev + 1, writes: x.writes + 1, outcome: "publish" }
    else if (i.op == "activate" or i.op == "deactivate") {
      val desired = i.op == "activate"
      if (x.active == desired) { ...x, outcome: "unchanged" }
      else { ...x, active: desired, writes: x.writes + 1, outcome: "publish" }
    }
    else if (i.retire == "delete")
      { ...x, removed: i.sources, writes: x.writes + 1, outcome: "publish" }
    else { ...x, retired: i.sources, writes: x.writes + 1, outcome: "publish" }

  action attempt(i: Inp): bool = {
    val verdict = judge(s, i)
    all {
      inp' = i,
      prev' = s,
      s' = if (verdict == "publish") publish(s, i) else { ...s, outcome: verdict }
    }
  }

  action mount_project = all {
    inp' = plain("shadow"),
    prev' = s,
    s' = { ...s, shadow: not(s.shadow), outcome: "mounted" }
  }

  action register_wf = attempt(plain("register"))
  action update_wf(expected: int): bool = attempt({ ...plain("update"), expected: expected })
  action delete_wf = attempt(plain("delete"))
  action off_wf = attempt(plain("deactivate"))
  action join_wf(count: int, how: str): bool = attempt({ ...plain("consolidate"), sources: count, retire: how })

  action step = {
    nondet op = oneOf(Set("register", "update", "delete", "activate", "deactivate", "consolidate"))
    nondet scope = oneOf(Set("auto", "project", "user"))
    nondet origin = oneOf(Set("none", "user", "project", "foreign", "blank"))
    nondet expected = oneOf(Set(0, 1, 2, 3))
    nondet fence = oneOf(Set("none", "active", "inactive"))
    nondet overwrite = oneOf(Set(false, true))
    nondet author = oneOf(Set(true, false))
    nondet deleter = oneOf(Set(true, false))
    nondet switcher = oneOf(Set(true, false))
    nondet joiner = oneOf(Set(true, false))
    nondet sources = oneOf(Set(1, 2, 7, 8))
    nondet retire = oneOf(Set("deactivate", "delete"))
    any {
      attempt({
        op: op, scope: scope, origin: origin, expected: expected, fence: fence, overwrite: overwrite,
        author: author, deleter: deleter, switcher: switcher, joiner: joiner, sources: sources, retire: retire
      }),
      register_wf,
      off_wf,
      mount_project
    }
  }

  def refusal_stable = (s.outcome != "publish" and s.outcome != "mounted") implies
    (s.user == prev.user and s.active == prev.active and s.rev == prev.rev and
     s.writes == prev.writes and s.retired == prev.retired and s.removed == prev.removed)
  def publication_authorized = (s.outcome == "publish") implies permitted(inp)
  def immutable_untouched = (s.outcome == "publish" and prev.shadow) implies
    (inp.op != "register" and inp.op != "consolidate" and (inp.scope == "user" or inp.origin == "user"))
  def publication_fresh = (s.outcome == "publish" and inp.expected != 0 and
    inp.op != "register" and inp.op != "consolidate") implies inp.expected == prev.rev
  def one_transition = (s.outcome == "publish") implies s.writes == prev.writes + 1
  def retirement_total = (s.outcome == "publish" and inp.op == "consolidate") implies
    (if (inp.retire == "delete") s.removed == inp.sources and s.retired == 0
     else s.retired == inp.sources and s.removed == 0)

  def safe = and {
    refusal_stable, publication_authorized, immutable_untouched, publication_fresh,
    one_transition, retirement_total
  }

  run scope_run = init
    .then(register_wf)
    .expect(s.outcome == "publish" and safe)
    .then(mount_project)
    .then(update_wf(0))
    .expect(s.outcome == "immutable" and s.writes == 1 and safe)
    .then(attempt({ ...plain("update"), scope: "user", origin: "project" }))
    .expect(s.outcome == "bad_origin" and safe)
    .then(attempt({ ...plain("update"), origin: "user" }))
    .expect(s.outcome == "publish" and s.rev == 2 and safe)
    .then(attempt({ ...plain("register"), overwrite: true }))
    .expect(s.outcome == "immutable" and s.writes == 2 and safe)

  run revision_run = init
    .then(register_wf)
    .then(attempt({ ...plain("register"), overwrite: true }))
    .expect(s.outcome == "publish" and s.rev == 2 and safe)
    .then(update_wf(1))
    .expect(s.outcome == "conflict" and s.writes == 2 and safe)
    .then(off_wf)
    .then(attempt({ ...plain("deactivate"), fence: "active" }))
    .expect(s.outcome == "conflict" and safe)
    .then(off_wf)
    .expect(s.outcome == "unchanged" and s.writes == 3 and safe)
    .then(delete_wf)
    .then(register_wf)
    .expect(s.outcome == "duplicate" and safe)

  run grant_run = init
    .then(register_wf)
    .then(attempt({ ...plain("delete"), deleter: false }))
    .expect(s.outcome == "forbidden" and s.user and safe)
    .then(attempt({ ...plain("consolidate"), retire: "delete", deleter: false }))
    .expect(s.outcome == "forbidden" and s.removed == 0 and safe)
    .then(join_wf(1, "delete"))
    .expect(s.outcome == "invalid" and safe)
    .then(join_wf(7, "delete"))
    .expect(s.outcome == "publish" and s.removed == 7 and safe)
    .then(join_wf(2, "deactivate"))
    .expect(s.outcome == "duplicate" and s.writes == 2 and safe)
}
