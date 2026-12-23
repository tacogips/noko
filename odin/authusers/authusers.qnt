// Quint model of odin/authusers
// (docs/migration/noko-local-user-management.md).
//
// Every action records its name and inputs, then the users, the invitations,
// the symbolic keys, the outcome and whether a commit changed anything.
// odin/authusers/replay applies each step to the public production decisions
// from the decoded inputs alone and compares every field.
//
// Names: 1 alice, 2 bob, 3 an unknown name. Three tracked digests own one slot
// each. `fill` adds many invitations of alice with one deadline and `crowd`
// adds many other users, so the real capacity bounds are reachable. Times are
// seconds. Scope 0 is the stored origin and 1 is another origin. Keys are
// symbolic pure decisions, the durable store holds none. `safe` is written from
// the design text and does not call the transition functions.
module authusers {
  type St = {
    aExists: bool, aEnabled: bool, bExists: bool, bEnabled: bool,
    exp1: int, own1: int, exp2: int, own2: int, exp3: int, own3: int,
    fillCount: int, fillExpiry: int, crowd: int, key1: int, key2: int
  }
  type Res = { s: St, out: str, changed: bool }

  var op: str
  var inName: int
  var inDigest: int
  var inNow: int
  var inScope: int
  var inCommit: bool
  var inCount: int
  var inKey: int
  var outcome: str
  var changed: bool
  var aExists: bool
  var aEnabled: bool
  var bExists: bool
  var bEnabled: bool
  var exp1: int
  var own1: int
  var exp2: int
  var own2: int
  var exp3: int
  var own3: int
  var fillCount: int
  var fillExpiry: int
  var crowd: int
  var key1: int
  var key2: int
  // Ghost history for the invariant.
  var deadA: bool
  var deadB: bool
  var gone1: bool
  var gone2: bool
  var stable: bool

  pure def one(flag: bool): int = if (flag) 1 else 0
  pure def live(expiry: int, now: int): bool = expiry > 0 and now < expiry
  pure def hasUser(s: St, n: int): bool = if (n == 1) s.aExists else if (n == 2) s.bExists else false
  pure def isEnabled(s: St, n: int): bool = if (n == 1) s.aEnabled else if (n == 2) s.bEnabled else false
  pure def userTotal(s: St): int = one(s.aExists) + one(s.bExists) + s.crowd
  pure def expiryAt(s: St, d: int): int = if (d == 1) s.exp1 else if (d == 2) s.exp2 else s.exp3
  pure def occupied(s: St): int = one(s.exp1 > 0) + one(s.exp2 > 0) + one(s.exp3 > 0)

  pure def survivors(s: St, now: int): int =
    one(live(s.exp1, now)) + one(live(s.exp2, now)) + one(live(s.exp3, now))
      + (if (live(s.fillExpiry, now)) s.fillCount else 0)

  pure def prune(s: St, now: int): St = {
    ...s,
    exp1: if (live(s.exp1, now)) s.exp1 else 0, own1: if (live(s.exp1, now)) s.own1 else 0,
    exp2: if (live(s.exp2, now)) s.exp2 else 0, own2: if (live(s.exp2, now)) s.own2 else 0,
    exp3: if (live(s.exp3, now)) s.exp3 else 0, own3: if (live(s.exp3, now)) s.own3 else 0,
    fillCount: if (live(s.fillExpiry, now)) s.fillCount else 0,
    fillExpiry: if (live(s.fillExpiry, now)) s.fillExpiry else 0
  }

  pure def enroll(s: St, n: int): St =
    if (n == 1) { ...s, aExists: true, aEnabled: true } else { ...s, bExists: true, bEnabled: true }

  pure def place(s: St, d: int, n: int, expiry: int): St =
    if (d == 1) { ...s, exp1: expiry, own1: n }
    else if (d == 2) { ...s, exp2: expiry, own2: n }
    else { ...s, exp3: expiry, own3: n }

  pure def refuse(s: St, why: str): Res = { s: s, out: why, changed: false }
  pure def same(s: St): Res = { s: s, out: "ok", changed: false }

  // A failed publication keeps the previous state.
  pure def settle(s: St, t: St, durable: bool): Res =
    if (durable) { s: t, out: "ok", changed: true } else refuse(s, "unavailable")

  pure def inviteOp(s: St, n: int, d: int, now: int, scope: int, durable: bool): Res =
    if (scope != 0) refuse(s, "mismatch")
    else if (survivors(s, now) >= 256) refuse(s, "capacity")
    else if (live(expiryAt(s, d), now)) refuse(s, "collision")
    else if (hasUser(s, n) and not(isEnabled(s, n))) refuse(s, "disabled")
    else if (not(hasUser(s, n)) and userTotal(s) >= 1024) refuse(s, "capacity")
    else settle(s, place(enroll(prune(s, now), n), d, n, now + 900), durable)

  pure def ownsAny(s: St, n: int): bool = or {
    s.exp1 > 0 and s.own1 == n,
    s.exp2 > 0 and s.own2 == n,
    s.exp3 > 0 and s.own3 == n,
    n == 1 and s.fillCount > 0,
  }

  pure def disable(s: St, n: int): St = {
    ...s,
    aEnabled: if (n == 1) false else s.aEnabled,
    bEnabled: if (n == 2) false else s.bEnabled,
    exp1: if (s.own1 == n) 0 else s.exp1, own1: if (s.own1 == n) 0 else s.own1,
    exp2: if (s.own2 == n) 0 else s.exp2, own2: if (s.own2 == n) 0 else s.own2,
    exp3: if (s.own3 == n) 0 else s.exp3, own3: if (s.own3 == n) 0 else s.own3,
    fillCount: if (n == 1) 0 else s.fillCount,
    fillExpiry: if (n == 1) 0 else s.fillExpiry
  }

  pure def revokeUserOp(s: St, n: int, scope: int, durable: bool): Res =
    if (scope != 0) refuse(s, "mismatch")
    else if (not(hasUser(s, n))) refuse(s, "missing")
    else if (not(isEnabled(s, n)) and not(ownsAny(s, n))) same(s)
    else settle(s, disable(s, n), durable)

  pure def keyState(s: St, k: int): int = if (k == 1) s.key1 else if (k == 2) s.key2 else 0

  pure def setKey(s: St, k: int, v: int): St = if (k == 1) { ...s, key1: v } else { ...s, key2: v }

  pure def revokeKeyOp(s: St, k: int, scope: int, durable: bool): Res =
    if (scope != 0) refuse(s, "mismatch")
    else if (keyState(s, k) == 0) refuse(s, "missing")
    else if (keyState(s, k) == 2) same(s)
    else settle(s, setKey(s, k, 2), durable)

  pure def listOp(s: St, scope: int): Res = if (scope != 0) refuse(s, "mismatch") else same(s)

  pure def fillOp(s: St, count: int, expiry: int): Res =
    if (s.aEnabled and s.fillCount == 0 and occupied(s) + count <= 256)
      { s: { ...s, fillCount: count, fillExpiry: expiry }, out: "ok", changed: true }
    else refuse(s, "refused")

  pure def crowdOp(s: St, count: int): Res =
    if (s.crowd == 0 and userTotal(s) + count <= 1024)
      { s: { ...s, crowd: count }, out: "ok", changed: true }
    else refuse(s, "refused")

  // Key k belongs to name k.
  pure def bindOp(s: St, k: int): Res =
    if (hasUser(s, k) and keyState(s, k) == 0)
      { s: setKey(s, k, 1), out: "ok", changed: true }
    else refuse(s, "refused")

  val cur: St = {
    aExists: aExists, aEnabled: aEnabled, bExists: bExists, bEnabled: bEnabled,
    exp1: exp1, own1: own1, exp2: exp2, own2: own2, exp3: exp3, own3: own3,
    fillCount: fillCount, fillExpiry: fillExpiry, crowd: crowd, key1: key1, key2: key2
  }

  action commit(o: str, n: int, d: int, now: int, scope: int, durable: bool, count: int, k: int, x: Res): bool = all {
    op' = o, inName' = n, inDigest' = d, inNow' = now, inScope' = scope, inCommit' = durable,
    inCount' = count, inKey' = k, outcome' = x.out, changed' = x.changed,
    aExists' = x.s.aExists, aEnabled' = x.s.aEnabled, bExists' = x.s.bExists, bEnabled' = x.s.bEnabled,
    exp1' = x.s.exp1, own1' = x.s.own1, exp2' = x.s.exp2, own2' = x.s.own2,
    exp3' = x.s.exp3, own3' = x.s.own3, fillCount' = x.s.fillCount, fillExpiry' = x.s.fillExpiry,
    crowd' = x.s.crowd, key1' = x.s.key1, key2' = x.s.key2,
    deadA' = if (deadA) true else if (x.s.aExists) not(x.s.aEnabled) else false,
    deadB' = if (deadB) true else if (x.s.bExists) not(x.s.bEnabled) else false,
    gone1' = if (gone1) true else x.s.key1 == 2,
    gone2' = if (gone2) true else x.s.key2 == 2,
    stable' = if (x.changed) true else x.s == cur,
  }

  action init: bool = all {
    op' = "init", inName' = 0, inDigest' = 0, inNow' = 0, inScope' = 0, inCommit' = true,
    inCount' = 0, inKey' = 0, outcome' = "ok", changed' = false,
    aExists' = false, aEnabled' = false, bExists' = false, bEnabled' = false,
    exp1' = 0, own1' = 0, exp2' = 0, own2' = 0, exp3' = 0, own3' = 0,
    fillCount' = 0, fillExpiry' = 0, crowd' = 0, key1' = 0, key2' = 0,
    deadA' = false, deadB' = false, gone1' = false, gone2' = false, stable' = true,
  }

  action doInvite(n: int, d: int, now: int, scope: int, durable: bool): bool =
    commit("invite", n, d, now, scope, durable, 0, 0, inviteOp(cur, n, d, now, scope, durable))
  action doRevokeUser(n: int, scope: int, durable: bool): bool =
    commit("revokeUser", n, 0, 0, scope, durable, 0, 0, revokeUserOp(cur, n, scope, durable))
  action doRevokeKey(k: int, scope: int, durable: bool): bool =
    commit("revokeKey", 0, 0, 0, scope, durable, 0, k, revokeKeyOp(cur, k, scope, durable))
  action doList(now: int, scope: int): bool =
    commit("list", 0, 0, now, scope, true, 0, 0, listOp(cur, scope))
  action doReopen: bool =
    commit("reopen", 0, 0, 0, 0, true, 0, 0, same(cur))
  action doFill(count: int, expiry: int): bool =
    commit("fill", 0, 0, expiry, 0, true, count, 0, fillOp(cur, count, expiry))
  action doCrowd(count: int): bool =
    commit("crowd", 0, 0, 0, 0, true, count, 0, crowdOp(cur, count))
  action doBind(k: int): bool =
    commit("bind", 0, 0, 0, 0, true, 0, k, bindOp(cur, k))

  pure val TIMES = Set(1, 2, 900, 901, 902, 1801, 2701)

  action step: bool = {
    nondet n = Set(1, 2).oneOf()
    nondet who = Set(1, 2, 3).oneOf()
    nondet d = Set(1, 2, 3).oneOf()
    nondet now = TIMES.oneOf()
    nondet scope = Set(0, 1).oneOf()
    nondet durable = Set(true, false).oneOf()
    nondet count = Set(253, 254, 255, 256).oneOf()
    nondet others = Set(1021, 1022, 1023).oneOf()
    nondet k = Set(1, 2).oneOf()
    any {
      doInvite(n, d, now, 0, true),
      doInvite(n, d, now, scope, durable),
      doRevokeUser(who, 0, true),
      doRevokeUser(who, scope, durable),
      doRevokeKey(k, scope, durable),
      doList(now, scope),
      doReopen,
      doFill(count, now),
      doCrowd(others),
      doBind(k),
    }
  }

  val safe: bool = and {
    aEnabled implies aExists,
    bEnabled implies bExists,
    exp1 > 0 implies (if (own1 == 1) aEnabled else bEnabled),
    exp2 > 0 implies (if (own2 == 1) aEnabled else bEnabled),
    exp3 > 0 implies (if (own3 == 1) aEnabled else bEnabled),
    fillCount > 0 implies aEnabled,
    one(exp1 > 0) + one(exp2 > 0) + one(exp3 > 0) + fillCount <= 256,
    one(aExists) + one(bExists) + crowd <= 1024,
    deadA implies not(aEnabled),
    deadB implies not(bEnabled),
    gone1 implies key1 == 2,
    gone2 implies key2 == 2,
    stable,
    outcome != "ok" implies not(changed),
    (op == "list" or op == "reopen") implies not(changed),
  }

  // Deterministic witnesses.
  run success_run = init
    .then(doInvite(1, 1, 1, 0, true)).expect(outcome == "ok" and aEnabled and exp1 == 901)
    .then(doInvite(1, 2, 2, 0, true)).expect(outcome == "ok" and exp2 == 902)
    .then(doInvite(2, 1, 3, 0, true)).expect(outcome == "collision" and not(bExists))
    .then(doList(5000, 0)).expect(exp1 == 901 and not(changed))
    .then(doReopen)

  run expiry_run = init
    .then(doInvite(1, 1, 1, 0, true))
    .then(doInvite(1, 2, 900, 0, true)).expect(outcome == "ok" and exp1 == 901)
    .then(doInvite(1, 1, 900, 0, true)).expect(outcome == "collision")
    .then(doInvite(1, 1, 901, 0, true)).expect(outcome == "ok" and exp1 == 1801)

  run saturation_run = init
    .then(doInvite(1, 1, 1, 0, true))
    .then(doFill(254, 2701)).expect(outcome == "ok")
    .then(doInvite(1, 2, 2, 0, true)).expect(outcome == "ok")
    .then(doInvite(2, 3, 2, 0, true)).expect(outcome == "capacity" and not(bExists) and fillCount == 254)

  run crowd_run = init
    .then(doInvite(1, 1, 1, 0, true))
    .then(doCrowd(1023)).expect(outcome == "ok")
    .then(doInvite(2, 2, 2, 0, true)).expect(outcome == "capacity" and not(bExists))
    .then(doInvite(1, 2, 2, 0, true)).expect(outcome == "ok")

  run scope_run = init
    .then(doInvite(1, 1, 1, 1, true)).expect(outcome == "mismatch" and not(aExists))
    .then(doInvite(1, 1, 1, 0, true))
    .then(doRevokeUser(1, 1, true)).expect(outcome == "mismatch" and aEnabled)
    .then(doList(2, 1)).expect(outcome == "mismatch")

  run disabled_run = init
    .then(doInvite(1, 1, 1, 0, true))
    .then(doRevokeUser(1, 0, true)).expect(not(aEnabled) and exp1 == 0)
    .then(doInvite(1, 2, 2, 0, true)).expect(outcome == "disabled" and exp2 == 0)

  run missing_run = init
    .then(doRevokeUser(1, 0, true)).expect(outcome == "missing")
    .then(doRevokeUser(3, 0, true)).expect(outcome == "missing")
    .then(doRevokeKey(1, 0, true)).expect(outcome == "missing")

  run repeat_run = init
    .then(doInvite(1, 1, 1, 0, true))
    .then(doRevokeUser(1, 0, true)).expect(outcome == "ok" and changed)
    .then(doRevokeUser(1, 0, true)).expect(outcome == "ok" and not(changed))
    .then(doBind(1))
    .then(doRevokeKey(1, 0, true)).expect(outcome == "ok" and changed)
    .then(doRevokeKey(1, 0, true)).expect(outcome == "ok" and not(changed))

  run peer_run = init
    .then(doInvite(1, 1, 1, 0, true))
    .then(doInvite(2, 2, 1, 0, true))
    .then(doBind(1))
    .then(doBind(2))
    .then(doRevokeUser(1, 0, true))
    .expect(not(aEnabled) and bEnabled and exp1 == 0 and own2 == 2 and key1 == 1 and key2 == 1)
    .then(doRevokeKey(2, 0, true)).expect(key2 == 2 and key1 == 1)

  run rollback_run = init
    .then(doInvite(1, 1, 1, 0, false)).expect(outcome == "unavailable" and not(aExists) and exp1 == 0)
    .then(doInvite(1, 1, 1, 0, true))
    .then(doRevokeUser(1, 0, false)).expect(outcome == "unavailable" and aEnabled and exp1 == 901)
    .then(doInvite(1, 2, 901, 0, false)).expect(exp1 == 901)
}
