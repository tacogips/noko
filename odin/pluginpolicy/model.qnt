module plugin_owner_policy {
  // Owner plugin policy over two layers. `st` holds both layer files, one held
  // snapshot, the last reason and the merged intent. `inp` records every
  // operation and input so the replay runner drives production from the trace.
  // Rule 0 is invalid. Rules 1 to 3 are valid. auto is 0 absent, 1 true, 2 false.
  // rel is 0 none, 1 valid, 2 bad. This world holds no installation and no
  // receipt, so release edits refuse. consent.qnt models the proven cases.
  type Layer = { file: bool, has: bool, rules: List[int], auto: int, ver: int }
  type Inp = { op: str, kind: str, scope: str, rule: int, on: bool, rel: int, clear: bool, hosts: int }
  type S = {
    user: Layer, project: Layer, held: bool, hscope: str, hver: int,
    refusal: str, mhas: bool, mrules: List[int], mauto: int
  }
  var st: S
  var inp: Inp

  pure val absent: Layer = { file: false, has: false, rules: List(), auto: 0, ver: 0 }
  pure val blank: S = {
    user: absent, project: absent, held: false, hscope: "none", hver: 0,
    refusal: "none", mhas: false, mrules: List(), mauto: 0
  }

  pure def request(kind: str, scope: str, rule: int, on: bool, rel: int, clear: bool, hosts: int): Inp =
    { op: "start", kind: kind, scope: scope, rule: rule, on: on, rel: rel, clear: clear, hosts: hosts }
  pure val idle: Inp = request("none", "user", 0, false, 0, false, 0)
  pure def deny(scope: str, rule: int): Inp = request("deny", scope, rule, false, 0, false, 0)
  pure def allow(scope: str, rule: int): Inp = request("allow", scope, rule, false, 0, false, 0)
  pure def auto_install(scope: str, on: bool): Inp = request("auto", scope, 0, on, 0, false, 0)
  pure def sandbox(scope: str, on: bool, rel: int): Inp = request("sandbox", scope, 0, on, rel, false, 0)
  pure def egress(scope: str, rel: int, clear: bool, hosts: int): Inp = request("egress", scope, 0, false, rel, clear, hosts)
  pure def config_dir(scope: str, rule: int): Inp = request("config_dir", scope, rule, false, 0, false, 0)

  pure def admit(i: Inp): str =
    if (i.kind == "config_dir") (if (i.rule == 0) "bad_id" else "none")
    else if (i.kind == "deny") (if (i.rule == 0) "bad_rule" else "none")
    else if (i.scope == "project" and or { i.kind == "allow", i.kind == "auto" and i.on, i.kind == "sandbox", i.kind == "egress" }) "project_relax"
    else if (i.kind == "allow") (if (i.rule == 0) "bad_rule" else "none")
    else if (i.kind == "auto") "none"
    else if (i.kind == "sandbox") (
      if (i.rel == 0) (if (i.on) "usage" else "sandbox_approval")
      else if (i.rel == 2) "bad_release"
      else if (i.on) "sandbox_revocation"
      else "sandbox_approval"
    )
    else if (i.rel == 0) "usage"
    else if (i.rel == 2) "bad_release"
    else if (i.clear) (if (i.hosts == 0) "egress_revocation" else "usage")
    else if (i.hosts == 0) "usage"
    else "egress_approval"

  pure def listed(rules: List[int], rule: int): bool = rules.foldl(false, (found, r) => found or r == rule)

  pure def written(layer: Layer): Layer = { ...layer, file: true, ver: layer.ver + 1 }

  pure def changed(layer: Layer, i: Inp): Layer =
    if (i.kind == "deny")
      { ...written(layer), has: true, rules: if (listed(layer.rules, i.rule)) layer.rules else layer.rules.append(i.rule) }
    else if (i.kind == "allow")
      { ...written(layer), has: true, rules: layer.rules.select(r => r != i.rule) }
    else
      { ...written(layer), auto: if (i.on) 1 else 2 }

  pure def merged(c: S, user: Layer, project: Layer, reason: str): S = {
    ...c, user: user, project: project, refusal: reason,
    mhas: user.has or project.has,
    mrules: project.rules.foldl(user.rules, (acc, r) => if (listed(acc, r)) acc else acc.append(r)),
    mauto: if (project.auto == 2) 2 else user.auto
  }

  pure def layer_of(c: S, scope: str): Layer = if (scope == "user") c.user else c.project

  pure def applied(c: S, i: Inp, reason: str): S =
    if (reason != "none" or i.kind == "config_dir") { ...c, refusal: reason }
    else if (i.scope == "user") merged(c, changed(c.user, i), c.project, "none")
    else merged(c, c.user, changed(c.project, i), "none")

  // A commit redecides authority first, then compares the held snapshot.
  pure def commit_reason(c: S, i: Inp): str =
    if (admit(i) != "none" or i.kind == "config_dir") admit(i)
    else if (c.hver != layer_of(c, i.scope).ver) "stale"
    else "none"

  action init: bool = all {
    st' = blank,
    inp' = idle,
  }

  action do_edit(i: Inp): bool = all {
    st' = applied(st, i, admit(i)),
    inp' = { ...i, op: "edit" },
  }

  action do_hold(scope: str): bool = all {
    st' = { ...st, held: true, hscope: scope, hver: layer_of(st, scope).ver, refusal: "none" },
    inp' = { ...idle, op: "hold", scope: scope },
  }

  pure def bound(c: S, i: Inp): Inp = { ...i, scope: c.hscope }

  action do_commit(i: Inp): bool = all {
    st.held,
    st' = applied(st, bound(st, i), commit_reason(st, bound(st, i))),
    inp' = { ...bound(st, i), op: "commit" },
  }

  action do_show: bool = all {
    st' = { ...st, refusal: "none" },
    inp' = { ...idle, op: "show" },
  }

  // A fresh process keeps only the files.
  action do_reload: bool = all {
    st' = { ...st, held: false, hscope: "none", hver: 0, refusal: "none" },
    inp' = { ...idle, op: "reload" },
  }

  action step: bool = {
    nondet scope = oneOf(Set("user", "project"))
    nondet kind = oneOf(Set("deny", "allow", "auto", "sandbox", "egress", "config_dir"))
    nondet rule = oneOf(0.to(3))
    nondet on = oneOf(Set(true, false))
    nondet rel = oneOf(0.to(2))
    nondet clear = oneOf(Set(true, false))
    nondet hosts = oneOf(0.to(2))
    val i = request(kind, scope, rule, on, rel, clear, hosts)
    any {
      do_edit(i),
      do_hold(scope),
      do_commit(i),
      do_show,
      do_reload,
    }
  }

  val safe: bool = and {
    st.project.auto != 1,
    st.mauto == 1 implies st.user.auto == 1,
    st.project.auto == 2 implies st.mauto == 2,
    st.user.rules.indices().forall(k => listed(st.mrules, st.user.rules[k])),
    st.project.rules.indices().forall(k => listed(st.mrules, st.project.rules[k])),
  }

  run deny_run =
    init.then(do_edit(deny("user", 1)))
      .then(do_edit(deny("user", 1)))
      .then(do_edit(deny("project", 1)))
      .then(do_edit(deny("project", 2)))
      .then(do_edit(deny("user", 3)))
      .then(do_show)
      .expect(st.mrules == List(1, 3, 2))

  run owner_allow_run =
    init.then(do_edit(deny("user", 1)))
      .then(do_edit(deny("project", 1)))
      .then(do_edit(allow("user", 1)))
      .expect(st.mrules == List(1) and st.user.rules == List())

  run project_relax_run =
    init.then(do_edit(allow("project", 3)))
      .expect(st.refusal == "project_relax")
      .then(do_edit(auto_install("project", true)))
      .expect(st.refusal == "project_relax" and not(st.project.file))
      .then(do_edit(sandbox("project", true, 1)))
      .expect(st.refusal == "project_relax")
      .then(do_edit(egress("project", 1, true, 0)))
      .expect(st.refusal == "project_relax")

  run auto_run =
    init.then(do_edit(auto_install("user", true)))
      .then(do_edit(auto_install("project", false)))
      .expect(st.mauto == 2 and st.user.auto == 1)
      .then(do_edit(auto_install("user", false)))
      .then(do_edit(auto_install("user", true)))
      .then(do_reload)
      .expect(st.mauto == 2)

  run bad_input_run =
    init.then(do_edit(deny("user", 0)))
      .expect(st.refusal == "bad_rule")
      .then(do_edit(allow("user", 0)))
      .expect(st.refusal == "bad_rule")
      .then(do_edit(config_dir("user", 0)))
      .expect(st.refusal == "bad_id")
      .then(do_edit(config_dir("project", 1)))
      .expect(st.refusal == "none" and not(st.project.file))

  run sandbox_run =
    init.then(do_edit(sandbox("user", false, 0)))
      .expect(st.refusal == "sandbox_approval")
      .then(do_edit(sandbox("user", true, 0)))
      .expect(st.refusal == "usage")
      .then(do_edit(sandbox("user", true, 1)))
      .expect(st.refusal == "sandbox_revocation")
      .then(do_edit(sandbox("user", false, 1)))
      .expect(st.refusal == "sandbox_approval")
      .then(do_edit(sandbox("user", false, 2)))
      .expect(st.refusal == "bad_release")

  run egress_run =
    init.then(do_edit(egress("user", 1, false, 0)))
      .expect(st.refusal == "usage" and not(st.user.file))
      .then(do_edit(egress("user", 1, false, 1)))
      .expect(st.refusal == "egress_approval")
      .then(do_edit(egress("user", 1, false, 2)))
      .expect(st.refusal == "egress_approval")
      .then(do_edit(egress("user", 1, true, 0)))
      .expect(st.refusal == "egress_revocation")
      .then(do_edit(egress("user", 2, true, 0)))
      .expect(st.refusal == "bad_release")
      .then(do_edit(egress("user", 0, true, 0)))
      .expect(st.refusal == "usage")

  run stale_run =
    init.then(do_hold("user"))
      .then(do_edit(deny("user", 1)))
      .then(do_commit(deny("user", 2)))
      .expect(st.refusal == "stale" and st.user.rules == List(1))
      .then(do_reload)
      .then(do_show)

  run held_commit_run =
    init.then(do_edit(deny("project", 1)))
      .then(do_hold("project"))
      .then(do_commit(allow("user", 1)))
      .expect(st.refusal == "project_relax")
      .then(do_commit(deny("user", 2)))
      .expect(st.refusal == "none" and st.project.rules == List(1, 2))
      .then(do_commit(deny("user", 3)))
      .expect(st.refusal == "stale")
}
