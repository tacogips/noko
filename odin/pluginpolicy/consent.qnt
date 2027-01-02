module plugin_consent {
  // Release consent of two owners over one installable plugin. rel 1 and 2 are
  // competing releases, origin 1 and 2 competing registries. Host input 0 is
  // none, 1 a duplicated mixed case pair, 2 one host, 3 a wildcard. Stored
  // hosts are 1 for a, 2 for b and 3 for c.
  type Receipt = { kind: str, rel: int, origin: int, hosts: List[int] }
  type World = { installed: int, origin: int, shadow: bool, drift: bool }
  type S = { a: List[Receipt], b: List[Receipt], world: World, result: str, write: str }
  type Inp = { op: str, owner: str, kind: str, rel: int, revoke: bool, hosts: int, flag: bool, origin: int }

  var st: S
  var inp: Inp

  pure val idle: Inp =
    { op: "start", owner: "a", kind: "sandbox", rel: 1, revoke: false, hosts: 0, flag: false, origin: 1 }

  pure def stored_hosts(code: int): List[int] =
    if (code == 1) List(1, 2) else if (code == 2) List(3) else List()

  pure def owned(c: S, owner: str): List[Receipt] = if (owner == "a") c.a else c.b

  pure def keyed(r: Receipt, i: Inp): bool = r.kind == i.kind and r.rel == i.rel

  pure def approval(kind: str): str = if (kind == "egress") "egress_approval" else "sandbox_approval"

  pure def missing(kind: str): str = if (kind == "egress") "egress_revocation" else "sandbox_revocation"

  pure def reason(c: S, i: Inp): str = {
    val found = owned(c, i.owner).select(r => keyed(r, i))
    if (i.kind == "egress" and not(i.revoke) and i.hosts == 0) "usage"
    else if (i.kind == "egress" and not(i.revoke) and i.hosts == 3) "bad_host"
    else if (i.revoke) (if (found.length() == 1) "ok" else missing(i.kind))
    else if (c.world.shadow) "project_shadow"
    else if (c.world.installed == 0) approval(i.kind)
    else if (c.world.drift) "release_changed"
    else if (c.world.installed != i.rel) approval(i.kind)
    else if (found.length() == 1 and found[0].origin != c.world.origin) "release_conflict"
    else "ok"
  }

  pure def intent(c: S, i: Inp): str = {
    val had = owned(c, i.owner).select(r => keyed(r, i)).length()
    if (reason(c, i) != "ok") "none"
    else if (i.revoke) "drop"
    else if (had == 1) "replace"
    else "add"
  }

  pure def changed(c: S, i: Inp): List[Receipt] = {
    val kept = owned(c, i.owner).select(r => not(keyed(r, i)))
    if (reason(c, i) != "ok") owned(c, i.owner)
    else if (i.revoke) kept
    else kept.append({
      kind: i.kind, rel: i.rel, origin: c.world.origin,
      hosts: if (i.kind == "egress") stored_hosts(i.hosts) else List()
    })
  }

  pure def edited(c: S, i: Inp): S = {
    val decided = { ...c, result: reason(c, i), write: intent(c, i) }
    if (i.owner == "a") { ...decided, a: changed(c, i) } else { ...decided, b: changed(c, i) }
  }

  action init: bool = all {
    st' = {
      a: List(), b: List(), world: { installed: 0, origin: 1, shadow: false, drift: false },
      result: "ok", write: "none"
    },
    inp' = idle,
  }

  action do_install(rel: int, origin: int): bool = all {
    st' = { ...st, world: { ...st.world, installed: rel, origin: origin }, result: "ok", write: "none" },
    inp' = { ...idle, op: "install", rel: rel, origin: origin },
  }

  action do_shadow(on: bool): bool = all {
    st' = { ...st, world: { ...st.world, shadow: on }, result: "ok", write: "none" },
    inp' = { ...idle, op: "shadow", flag: on },
  }

  action do_drift(on: bool): bool = all {
    st' = { ...st, world: { ...st.world, drift: on }, result: "ok", write: "none" },
    inp' = { ...idle, op: "drift", flag: on },
  }

  action do_grant(owner: str, kind: str, rel: int, hosts: int): bool = {
    val i = { ...idle, op: "edit", owner: owner, kind: kind, rel: rel, hosts: hosts }
    all {
      st' = edited(st, i),
      inp' = i,
    }
  }

  action do_revoke(owner: str, kind: str, rel: int): bool = {
    val i = { ...idle, op: "edit", owner: owner, kind: kind, rel: rel, revoke: true }
    all {
      st' = edited(st, i),
      inp' = i,
    }
  }

  action step: bool = {
    nondet owner = oneOf(Set("a", "b"))
    nondet kind = oneOf(Set("sandbox", "egress"))
    nondet rel = oneOf(1.to(2))
    nondet origin = oneOf(1.to(2))
    nondet installed = oneOf(0.to(2))
    nondet hosts = oneOf(0.to(3))
    nondet on = oneOf(Set(true, false))
    any {
      do_install(installed, origin),
      do_shadow(on),
      do_drift(on),
      do_grant(owner, kind, rel, hosts),
      do_revoke(owner, kind, rel),
    }
  }

  pure def sound(list: List[Receipt]): bool = list.indices().forall(k => and {
    (list[k].kind == "sandbox") iff (list[k].hosts.length() == 0),
    list.indices().forall(j => (list[j].kind == list[k].kind and list[j].rel == list[k].rel) implies j == k),
  })

  val safe: bool = and {
    sound(st.a),
    sound(st.b),
    st.result != "ok" implies st.write == "none",
  }

  run grant_run =
    init.then(do_install(1, 1))
      .then(do_grant("a", "sandbox", 1, 0))
      .then(do_grant("a", "egress", 1, 1))
      .then(do_grant("b", "egress", 1, 2))
      .then(do_grant("a", "egress", 1, 2))
      .expect(st.write == "replace")
      .then(do_revoke("a", "sandbox", 1))
      .then(do_revoke("a", "egress", 1))
      .expect(st.a == List() and st.b.length() == 1)

  run refusal_run =
    init.then(do_grant("a", "sandbox", 1, 0))
      .expect(st.result == "sandbox_approval")
      .then(do_install(1, 1))
      .then(do_grant("a", "egress", 1, 0))
      .expect(st.result == "usage" and st.a == List())
      .then(do_grant("a", "egress", 1, 3))
      .expect(st.result == "bad_host")
      .then(do_grant("a", "egress", 2, 2))
      .expect(st.result == "egress_approval")
      .then(do_revoke("a", "egress", 1))
      .expect(st.result == "egress_revocation")

  run drift_run =
    init.then(do_install(1, 1))
      .then(do_grant("a", "egress", 1, 1))
      .then(do_drift(true))
      .then(do_grant("a", "sandbox", 1, 0))
      .expect(st.result == "release_changed" and st.a.length() == 1)
      .then(do_revoke("a", "egress", 1))
      .expect(st.a == List())

  run shadow_run =
    init.then(do_install(1, 1))
      .then(do_shadow(true))
      .then(do_grant("b", "sandbox", 1, 0))
      .expect(st.result == "project_shadow" and st.b == List())
      .then(do_shadow(false))
      .then(do_grant("b", "sandbox", 1, 0))
      .expect(st.result == "ok")

  run conflict_run =
    init.then(do_install(1, 1))
      .then(do_grant("a", "sandbox", 1, 0))
      .then(do_install(1, 2))
      .then(do_grant("a", "sandbox", 1, 0))
      .expect(st.result == "release_conflict")
      .then(do_install(2, 2))
      .then(do_grant("a", "sandbox", 2, 0))
      .then(do_revoke("a", "sandbox", 1))
      .expect(st.a.length() == 1)
}
