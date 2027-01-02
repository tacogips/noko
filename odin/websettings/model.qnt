// Finite model of the key settings surface, stated independently of production.
// Keys are named by their position. tests/web_settings/replay decodes `inp`,
// drives the production route gate and Hako store and compares `s` and `out`.
module settings {
  type Key = { scope: str, revoked: int }
  type State = { require: bool, revision: int, keys: List[Key] }
  type Input = {
    op: str,
    target: int,
    now: int,
    require: bool,
    scope: str,
    locked: bool,
    writable: bool,
    amount: int,
  }
  type Outcome = { code: str }
  type Decision = { after: State, outcome: Outcome }

  var s: State
  var prior: State
  var inp: Input
  var out: Outcome

  pure val capacity = 64
  pure val absent = -1
  pure val writes = Set("issue", "fill", "policy", "revoke", "serverOpen")
  pure val fresh: State = { require: true, revision: 0, keys: [] }
  pure val noInput: Input = {
    op: "init", target: 0, now: 0, require: false, scope: "read", locked: false, writable: true, amount: 0,
  }

  pure def refuse(st: State, code: str): Decision = { after: st, outcome: { code: code } }
  pure def accept(st: State, code: str): Decision = { after: st, outcome: { code: code } }

  pure def appended(st: State, scope: str): State =
    { require: st.require, revision: st.revision + 1, keys: st.keys.append({ scope: scope, revoked: absent }) }

  pure def filled(st: State, amount: int, scope: str): State =
    range(st.keys.length(), amount).foldl(st, (acc, _) => appended(acc, scope))

  pure def decide(st: State, e: Input): Decision =
    if (writes.contains(e.op) and not(e.writable)) refuse(st, "forbidden")
    else if (e.op == "serverOpen") accept(st, "ok")
    else if (e.locked) refuse(st, "unavailable")
    else if (e.op == "read") accept(st, "ok")
    else if (e.op == "issue") {
      if (st.keys.length() >= capacity) refuse(st, "capacity")
      else accept(appended(st, e.scope), "created")
    }
    else if (e.op == "fill") {
      if (e.amount > capacity) refuse(st, "capacity")
      else accept(filled(st, e.amount, e.scope), "created")
    }
    else if (e.op == "policy") {
      if (st.require == e.require) accept(st, "ok")
      else accept({ require: e.require, revision: st.revision + 1, keys: st.keys }, "ok")
    }
    else if (e.op == "revoke") {
      if (e.target >= st.keys.length()) refuse(st, "not_found")
      else if (st.keys[e.target].revoked != absent) accept(st, "ok")
      else accept({
        require: st.require,
        revision: st.revision + 1,
        keys: st.keys.replaceAt(e.target, { scope: st.keys[e.target].scope, revoked: e.now }),
      }, "ok")
    }
    else refuse(st, "invalid")

  action init: bool = all {
    s' = fresh,
    prior' = fresh,
    inp' = noInput,
    out' = { code: "ok" },
  }

  action send(e: Input): bool = {
    val decision = decide(s, e)
    all {
      s' = decision.after,
      prior' = s,
      inp' = e,
      out' = decision.outcome,
    }
  }

  action read: bool = send(noInput.with("op", "read"))
  action issue(scope: str): bool = send(noInput.with("op", "issue").with("scope", scope).with("now", 100))
  action fill(amount: int): bool = send(noInput.with("op", "fill").with("amount", amount).with("now", 100))
  action policy(require: bool): bool = send(noInput.with("op", "policy").with("require", require))
  action revoke(target: int, now: int): bool =
    send(noInput.with("op", "revoke").with("target", target).with("now", now))
  action serverOpen: bool = send(noInput.with("op", "serverOpen"))
  action lockedCall(op: str): bool = send(noInput.with("op", op).with("locked", true).with("now", 100))
  action ungranted(op: str): bool = send(noInput.with("op", op).with("writable", false).with("now", 100))

  action step = {
    nondet op = Set("read", "issue", "policy", "revoke", "serverOpen").oneOf()
    nondet target = Set(0, 1, 2).oneOf()
    nondet now = Set(200, 300, 400).oneOf()
    nondet require = Set(true, false).oneOf()
    nondet scope = Set("read", "operate", "admin").oneOf()
    // One call in four meets a held lock or a missing write grant.
    nondet lockDraw = 1.to(4).oneOf()
    nondet grantDraw = 1.to(4).oneOf()
    send({
      op: op, target: target, now: now, require: require, scope: scope, locked: lockDraw == 1,
      writable: grantDraw != 1, amount: 0,
    })
  }

  val bounded = s.keys.length() <= capacity
  val revocationMonotone = prior.keys.indices().forall(i =>
    prior.keys[i].revoked != absent implies s.keys[i] == prior.keys[i])
  val revisionMonotone = s.revision >= prior.revision and s.keys.length() >= prior.keys.length()
  val refusalPreserves = (out.code != "ok" and out.code != "created") implies s == prior
  val safe = bounded and revocationMonotone and revisionMonotone and refusalPreserves

  run issue_run =
    init
      .then(read)
      .then(issue("read"))
      .then(issue("admin"))
      .expect(out.code == "created" and s.keys.length() == 2 and s.revision == 2)
      .then(read)

  run policy_run =
    init
      .then(policy(true))
      .expect(s.revision == 0)
      .then(policy(false))
      .expect(s.revision == 1 and not(s.require))
      .then(policy(false))
      .expect(s.revision == 1)
      .then(policy(true))
      .expect(s.revision == 2 and s.require)

  run revoke_run =
    init
      .then(issue("operate"))
      .then(issue("read"))
      .then(revoke(0, 200))
      .expect(s.keys[0].revoked == 200 and s.keys[1].revoked == absent)

  run repeat_run =
    init
      .then(issue("read"))
      .then(revoke(0, 200))
      .then(revoke(0, 300))
      .expect(out.code == "ok" and s.keys[0].revoked == 200 and s.revision == 2)

  run unknown_run =
    init
      .then(revoke(0, 200))
      .expect(out.code == "not_found")
      .then(issue("read"))
      .then(revoke(5, 200))
      .expect(out.code == "not_found" and s.revision == 1)

  run capacity_run =
    init
      .then(fill(63))
      .then(issue("read"))
      .expect(out.code == "created" and s.keys.length() == 64)
      .then(issue("read"))
      .expect(out.code == "capacity" and s.keys.length() == 64)

  run locked_run =
    init
      .then(issue("read"))
      .then(lockedCall("read"))
      .expect(out.code == "unavailable")
      .then(lockedCall("issue"))
      .then(lockedCall("policy"))
      .then(lockedCall("revoke"))
      .expect(out.code == "unavailable" and s.revision == 1)
      .then(revoke(0, 200))
      .expect(s.revision == 2)

  run denial_run =
    init
      .then(ungranted("issue"))
      .expect(out.code == "forbidden")
      .then(ungranted("policy"))
      .then(ungranted("revoke"))
      .then(ungranted("serverOpen"))
      .expect(out.code == "forbidden" and s.revision == 0)
      .then(ungranted("read"))
      .expect(out.code == "ok")

  run open_run =
    init
      .then(serverOpen)
      .expect(out.code == "ok" and s == fresh)
}
