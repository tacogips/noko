// Quint model of odin/servicekeys, one immutable managed grant under one
// instance ledger and one listener mount
// (docs/migration/noko-service-key-lifetime.md).
//
// Every action records its name and inputs, then the durable ledger, the grant,
// the mount, the effective rights, the decision and the count of dispatches.
// odin/servicekeys/replay applies each step to the public production procedures
// from the decoded inputs alone and compares every field.
//
// Scope sets are bit masks in enum order: 1 catalog.read, 2 catalog.source,
// 4 catalog.author, 8 catalog.delete, 16 session.status. Hosts are 0 none,
// 1 catalog, 2 runtime. `safe` is written from the design text and does not
// call the transition functions.
module servicekeys {
  type St = {
    floor: int, highest: int, host: int,
    present: bool, gInst: int, gGen: int, gScopes: int, issued: int, expires: int,
    active: bool, revoked: bool,
    mInst: int, mGen: int, mHost: int, mCeiling: int,
    dispatches: int,
    // Ghost evidence carried through every transition unchanged.
    dead: bool
  }
  type Res = { s: St, out: str }

  var op: str
  var inWall: int
  var inG: int
  var inHost: int
  var inScopes: int
  var inTtl: int
  var inInst: int
  var outcome: str
  var floor: int
  var highest: int
  var host: int
  var present: bool
  var gInst: int
  var gGen: int
  var gScopes: int
  var issued: int
  var expires: int
  var active: bool
  var revoked: bool
  var mInst: int
  var mGen: int
  var mHost: int
  var mCeiling: int
  var effective: int
  var dispatches: int
  // Ghost history for the invariant.
  var wasDead: bool
  var lastFloor: int

  pure def bit(x: int, w: int): bool = (x / w) % 2 == 1

  pure val WEIGHTS = Set(1, 2, 4, 8, 16)

  pure def both(a: int, b: int): int =
    WEIGHTS.fold(0, (acc, w) => if (bit(a, w) and bit(b, w)) acc + w else acc)

  pure def within(req: int, have: int): bool =
    WEIGHTS.forall(w => bit(req, w) implies bit(have, w))

  // The one host family of a set, 0 when the set is not allowed.
  pure def family(x: int): int =
    if (x == 0) 0
    else if (x == 16) 2
    else if (x < 16 and (bit(x, 2) implies bit(x, 1))) 1
    else 0

  pure def observeFloor(f: int, wall: int): int = if (wall == 0) f else if (wall > f) wall else f
  pure def trusted(f: int, wall: int): bool = wall != 0 and wall >= f

  pure def issuable(s: St, g: int, h: int): bool =
    g != 0 and h != 0 and (g > s.highest or (g == s.highest and h == s.host))

  pure def at(s: St, wall: int): St = { ...s, floor: observeFloor(s.floor, wall) }

  pure def issueOp(s: St, wall: int, inst: int, g: int, scopes: int, ttl: int): Res =
    val x = at(s, wall)
    if (s.present or not(trusted(s.floor, wall)) or family(scopes) == 0 or ttl < 1 or not(issuable(x, g, family(scopes))))
      { s: x, out: "refused" }
    else
      { s: { ...x, present: true, gInst: inst, gGen: g, gScopes: scopes, issued: x.floor, expires: x.floor + ttl,
             active: false, revoked: false }, out: "ok" }

  pure def activateOp(s: St, wall: int): Res =
    val x = at(s, wall)
    if (not(s.present) or not(trusted(s.floor, wall)) or x.revoked or x.active or x.floor >= x.expires
        or not(issuable(x, x.gGen, family(x.gScopes))))
      { s: x, out: "refused" }
    else { s: { ...x, active: true }, out: "ok" }

  pure def revokeOp(s: St, wall: int): Res =
    val x = at(s, wall)
    if (not(s.present) or x.revoked) { s: x, out: "refused" }
    else { s: { ...x, revoked: true }, out: "ok" }

  // A listener claims a strictly increasing generation and freezes its mount.
  pure def mountOp(s: St, inst: int, g: int, h: int, ceiling: int): Res =
    if (h == 0 or g <= s.highest) { s: s, out: "refused" }
    else { s: { ...s, highest: g, host: h, mInst: inst, mGen: g, mHost: h, mCeiling: ceiling }, out: "ok" }

  // Another listener claims. The mount held here is unchanged.
  pure def rivalOp(s: St, g: int, h: int): Res =
    if (h == 0 or g <= s.highest) { s: s, out: "refused" }
    else { s: { ...s, highest: g, host: h }, out: "ok" }

  // A restart drops the mount and keeps every durable fact.
  pure def reopenOp(s: St): Res = { s: { ...s, mInst: 0, mGen: 0, mHost: 0, mCeiling: 0 }, out: "ok" }

  pure def currentOf(x: St, ok: bool): str =
    if (not(ok)) "Clock"
    else if (x.revoked) "Revoked"
    else if (not(x.active)) "Pending"
    else if (x.floor < x.issued) "Not_Yet"
    else if (x.floor >= x.expires) "Expired"
    else if (x.mGen == 0 or x.mGen != x.highest or x.mHost != x.host) "Fenced"
    else if (x.gInst != x.mInst) "Wrong_Instance"
    else if (x.gGen != x.mGen) "Wrong_Generation"
    else if (family(x.gScopes) != x.mHost) "Wrong_Host"
    else "Admit"

  pure def decideOp(x: St, c: str, required: int): Res =
    if (c != "Admit") { s: x, out: c }
    else if (required == 0 or not(within(required, both(x.gScopes, x.mCeiling)))) { s: x, out: "Scope" }
    else { s: { ...x, dispatches: x.dispatches + 1 }, out: "Admit" }

  pure def admitOp(s: St, wall: int, required: int): Res =
    val x = at(s, wall)
    if (not(s.present)) { s: x, out: "Pending" }
    else decideOp(x, currentOf(x, trusted(s.floor, wall)), required)

  val cur: St = {
    floor: floor, highest: highest, host: host, present: present, gInst: gInst, gGen: gGen,
    gScopes: gScopes, issued: issued, expires: expires, active: active, revoked: revoked,
    mInst: mInst, mGen: mGen, mHost: mHost, mCeiling: mCeiling, dispatches: dispatches,
    dead: wasDead
  }

  action commit(o: str, wall: int, g: int, h: int, scopes: int, ttl: int, inst: int, x: Res): bool = all {
    op' = o, inWall' = wall, inG' = g, inHost' = h, inScopes' = scopes, inTtl' = ttl, inInst' = inst,
    outcome' = x.out,
    floor' = x.s.floor, highest' = x.s.highest, host' = x.s.host, present' = x.s.present,
    gInst' = x.s.gInst, gGen' = x.s.gGen, gScopes' = x.s.gScopes, issued' = x.s.issued,
    expires' = x.s.expires, active' = x.s.active, revoked' = x.s.revoked,
    mInst' = x.s.mInst, mGen' = x.s.mGen, mHost' = x.s.mHost, mCeiling' = x.s.mCeiling,
    effective' = both(x.s.gScopes, x.s.mCeiling), dispatches' = x.s.dispatches,
    // Sticky: dead, or present and (revoked or expired). Written with `if` because
    // Boolean connectives over `x` here can give these actions a temporal effect.
    wasDead' = if (x.s.dead) true
      else if (x.s.present) (if (x.s.revoked) true else x.s.floor >= x.s.expires)
      else false,
    lastFloor' = floor,
  }

  action init: bool = all {
    op' = "init", inWall' = 0, inG' = 0, inHost' = 0, inScopes' = 0, inTtl' = 0, inInst' = 0,
    outcome' = "ok",
    floor' = 0, highest' = 0, host' = 0, present' = false, gInst' = 0, gGen' = 0, gScopes' = 0,
    issued' = 0, expires' = 0, active' = false, revoked' = false,
    mInst' = 0, mGen' = 0, mHost' = 0, mCeiling' = 0, effective' = 0, dispatches' = 0,
    wasDead' = false, lastFloor' = 0,
  }

  action doIssue(wall: int, inst: int, g: int, scopes: int, ttl: int): bool =
    commit("issue", wall, g, 0, scopes, ttl, inst, issueOp(cur, wall, inst, g, scopes, ttl))
  action doActivate(wall: int): bool =
    commit("activate", wall, 0, 0, 0, 0, 0, activateOp(cur, wall))
  action doRevoke(wall: int): bool =
    commit("revoke", wall, 0, 0, 0, 0, 0, revokeOp(cur, wall))
  action doMount(inst: int, g: int, h: int, ceiling: int): bool =
    commit("mount", 0, g, h, ceiling, 0, inst, mountOp(cur, inst, g, h, ceiling))
  action doRival(g: int, h: int): bool =
    commit("rival", 0, g, h, 0, 0, 0, rivalOp(cur, g, h))
  action doReopen: bool =
    commit("reopen", 0, 0, 0, 0, 0, 0, reopenOp(cur))
  action doAdmit(wall: int, required: int): bool =
    commit("admit", wall, 0, 0, required, 0, 0, admitOp(cur, wall, required))

  pure val WALLS = Set(0, 1, 2, 3, 5, 8, 13)
  pure val INSTS = Set(1, 2)
  pure val GENS = Set(1, 2, 3, 4)
  pure val HOSTS = Set(1, 2)
  pure val GRANTS = Set(1, 3, 5, 12, 15, 16, 2, 17)
  pure val CEILINGS = Set(1, 3, 4, 15, 16)
  pure val REQUIRED = Set(1, 3, 4, 8, 16)

  action step: bool = {
    nondet wall = WALLS.oneOf()
    nondet inst = INSTS.oneOf()
    nondet g = GENS.oneOf()
    nondet h = HOSTS.oneOf()
    nondet scopes = GRANTS.oneOf()
    nondet ceiling = CEILINGS.oneOf()
    nondet required = REQUIRED.oneOf()
    nondet ttl = Set(1, 2, 5, 9).oneOf()
    any {
      doIssue(wall, inst, g, scopes, ttl),
      doActivate(wall),
      doRevoke(wall),
      doMount(inst, g, h, ceiling),
      doRival(g, h),
      doReopen,
      doAdmit(wall, required),
      doAdmit(wall, 1),
    }
  }

  val safe: bool = and {
    floor >= lastFloor,
    active implies present,
    revoked implies present,
    (op == "admit" and outcome == "Admit") implies and {
      present, active, not(revoked), issued <= floor, floor < expires,
      mGen != 0, mGen == highest, gGen == mGen, gInst == mInst,
      inScopes != 0, within(inScopes, effective),
    },
    wasDead implies (revoked or floor >= expires),
    (wasDead and op == "admit") implies outcome != "Admit",
  }

  // Deterministic witnesses.
  run issue_allow_run = init
    .then(doIssue(1, 1, 1, 3, 9)).expect(outcome == "ok" and not(active))
    .then(doMount(1, 1, 1, 3))
    .then(doAdmit(2, 1)).expect(outcome == "Pending")
    .then(doActivate(2)).expect(outcome == "ok" and active)
    .then(doAdmit(2, 3)).expect(outcome == "Admit" and dispatches == 1)

  run narrowed_denial_run = init
    .then(doIssue(1, 1, 1, 3, 9)).then(doActivate(1))
    .then(doMount(1, 1, 1, 5)).expect(effective == 1)
    .then(doAdmit(2, 3)).expect(outcome == "Scope" and dispatches == 0)
    .then(doAdmit(2, 4)).expect(outcome == "Scope")
    .then(doAdmit(2, 1)).expect(outcome == "Admit")

  run expiry_rollback_run = init
    .then(doIssue(1, 1, 1, 1, 2)).then(doActivate(1)).then(doMount(1, 1, 1, 1))
    .then(doAdmit(2, 1)).expect(outcome == "Admit")
    .then(doAdmit(3, 1)).expect(outcome == "Expired")
    .then(doAdmit(1, 1)).expect(outcome == "Clock" and floor == 3)
    .then(doAdmit(3, 1)).expect(outcome == "Expired" and dispatches == 1)

  run revoke_reopen_run = init
    .then(doIssue(1, 1, 3, 1, 9)).then(doActivate(1)).then(doMount(1, 1, 1, 1))
    .then(doReopen).then(doMount(1, 3, 1, 1))
    .then(doAdmit(2, 1)).expect(outcome == "Admit")
    .then(doRevoke(2)).expect(outcome == "ok")
    .then(doRevoke(2)).expect(outcome == "refused")
    .then(doReopen)
    .then(doAdmit(2, 1)).expect(outcome == "Revoked" and revoked)

  run identity_run = init
    .then(doIssue(1, 1, 1, 1, 9)).then(doActivate(1))
    .then(doMount(2, 1, 1, 1))
    .then(doAdmit(2, 1)).expect(outcome == "Wrong_Instance" and dispatches == 0)

  run generation_replacement_run = init
    .then(doIssue(1, 1, 1, 1, 9)).then(doActivate(1)).then(doMount(1, 1, 1, 1))
    .then(doAdmit(1, 1)).expect(outcome == "Admit")
    .then(doRival(2, 1))
    .then(doAdmit(2, 1)).expect(outcome == "Fenced")
    .then(doMount(1, 3, 1, 1))
    .then(doAdmit(2, 1)).expect(outcome == "Wrong_Generation" and dispatches == 1)
}
