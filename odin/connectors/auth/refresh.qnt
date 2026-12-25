// The refresh protocol of odin/connectors/auth: two clients, one record, one
// lock. begin reads the record without the lock, lock takes it, finish reads
// again and decides again before it refreshes. revoke and login hold the lock
// for one step, so they run only while it is free. A crash drops whatever the
// client holds and leaves the last complete record.
//
// odin/connectors/auth/replay drives a real store through these traces. The
// model says nothing about files, durability or the token service.
module refresh {
  type Client = { phase: str, rejected: int }
  type Action = { name: str, client: int, arg: str }

  var state: str           // "active", "rejected" or "revoked"
  var generation: int
  var expired: bool
  var c0: Client           // phase "idle", "waiting" or "locked"
  var c1: Client
  var owner: int           // lock owner, -1 when free
  var refreshes: int       // successful refreshes
  var expiries: int
  var reported: Set[int]   // generations a service answered 401 to
  var revoked: bool        // revoked and not logged in since
  var previous: int        // generation before the last step
  var lastAction: Action

  pure val idle: Client = { phase: "idle", rejected: 0 }

  action init = all {
    state' = "active", generation' = 1, expired' = false,
    c0' = idle, c1' = idle, owner' = -1,
    refreshes' = 0, expiries' = 0, reported' = Set(), revoked' = false, previous' = 1,
    lastAction' = { name: "init", client: 0, arg: "" },
  }

  def client(c: int): Client = if (c == 0) c0 else c1

  action setClient(c: int, v: Client): bool = all {
    c0' = if (c == 0) v else c0,
    c1' = if (c == 1) v else c1,
  }

  // The pure decision of decide.odin without the time arithmetic.
  def usable(rejected: int): bool = and { not(expired), rejected != generation }

  // arg "current" reports the generation now stored as rejected.
  action begin(c: int, arg: str): bool = {
    val rej = if (arg == "current") generation else 0
    all {
      client(c).phase == "idle",
      setClient(c, if (state == "active" and not(usable(rej))) { phase: "waiting", rejected: rej } else idle),
      reported' = if (arg == "current" and state == "active") reported.union(Set(generation)) else reported,
      state' = state, generation' = generation, expired' = expired, owner' = owner,
      refreshes' = refreshes, expiries' = expiries, revoked' = revoked, previous' = generation,
      lastAction' = { name: "begin", client: c, arg: arg },
    }
  }

  action lock(c: int): bool = all {
    client(c).phase == "waiting",
    owner == -1,
    owner' = c,
    setClient(c, { phase: "locked", rejected: client(c).rejected }),
    state' = state, generation' = generation, expired' = expired, refreshes' = refreshes,
    expiries' = expiries, reported' = reported, revoked' = revoked, previous' = generation,
    lastAction' = { name: "lock", client: c, arg: "" },
  }

  // result is what the service answers if this client has to refresh.
  action finish(c: int, result: str): bool = {
    val refresh = state == "active" and not(usable(client(c).rejected))
    all {
      client(c).phase == "locked",
      owner == c,
      owner' = -1,
      setClient(c, idle),
      state' = if (refresh and result == "rejected") "rejected" else state,
      generation' = if (refresh and result != "failed") generation + 1 else generation,
      expired' = if (refresh and result == "ok") false else expired,
      refreshes' = if (refresh and result == "ok") refreshes + 1 else refreshes,
      expiries' = expiries, reported' = reported, revoked' = revoked, previous' = generation,
      lastAction' = { name: "finish", client: c, arg: result },
    }
  }

  action revoke = all {
    owner == -1,
    state != "revoked",
    state' = "revoked", generation' = generation + 1, revoked' = true,
    expired' = expired, c0' = c0, c1' = c1, owner' = owner, refreshes' = refreshes,
    expiries' = expiries, reported' = reported, previous' = generation,
    lastAction' = { name: "revoke", client: 0, arg: "" },
  }

  action login = all {
    owner == -1,
    state' = "active", generation' = generation + 1, expired' = false, revoked' = false,
    c0' = c0, c1' = c1, owner' = owner, refreshes' = refreshes, expiries' = expiries,
    reported' = reported, previous' = generation,
    lastAction' = { name: "login", client: 0, arg: "" },
  }

  action expire = all {
    state == "active",
    not(expired),
    expired' = true, expiries' = expiries + 1,
    state' = state, generation' = generation, c0' = c0, c1' = c1, owner' = owner,
    refreshes' = refreshes, reported' = reported, revoked' = revoked, previous' = generation,
    lastAction' = { name: "expire", client: 0, arg: "" },
  }

  action crash(c: int): bool = all {
    client(c).phase != "idle",
    owner' = if (owner == c) -1 else owner,
    setClient(c, idle),
    state' = state, generation' = generation, expired' = expired, refreshes' = refreshes,
    expiries' = expiries, reported' = reported, revoked' = revoked, previous' = generation,
    lastAction' = { name: "crash", client: c, arg: "" },
  }

  action step = {
    nondet c = Set(0, 1).oneOf()
    nondet forced = Set("", "current").oneOf()
    nondet result = Set("ok", "rejected", "failed").oneOf()
    any {
      begin(c, forced),
      lock(c),
      finish(c, result),
      revoke,
      login,
      expire,
      crash(c),
    }
  }

  // Only the lock holder is in the refresh step, so at most one refreshes.
  val oneRefresher = and {
    c0.phase == "locked" iff owner == 0,
    c1.phase == "locked" iff owner == 1,
  }
  val generationsNeverFall = generation >= previous
  val revokeHolds = revoked implies state == "revoked"
  val refreshesNeedACause = refreshes <= expiries + reported.size()
  val safe = and { oneRefresher, generationsNeverFall, revokeHolds, refreshesNeedACause }

  // Witnesses.
  run reuse_run =
    init.then(expire).then(begin(0, "")).then(begin(1, ""))
      .then(lock(0)).then(finish(0, "ok")).then(lock(1)).then(finish(1, "ok"))
      .then(all { assert(refreshes == 1), assert(generation == 2), assert(safe), expire })

  run rejected_run =
    init.then(expire).then(begin(0, "")).then(begin(1, ""))
      .then(lock(0)).then(finish(0, "rejected")).then(lock(1)).then(finish(1, "ok"))
      .then(all { assert(state == "rejected"), assert(refreshes == 0), assert(safe), login })

  run revoke_during_wait_run =
    init.then(expire).then(begin(0, "")).then(revoke).then(lock(0)).then(finish(0, "ok"))
      .then(all { assert(state == "revoked"), assert(refreshes == 0), assert(safe), login })

  run crash_run =
    init.then(expire).then(begin(0, "")).then(lock(0)).then(begin(1, "")).then(crash(0))
      .then(lock(1)).then(finish(1, "ok"))
      .then(all { assert(refreshes == 1), assert(generation == 2), assert(safe), expire })

  run forced_run =
    init.then(begin(0, "current")).then(begin(1, "current"))
      .then(lock(0)).then(finish(0, "ok")).then(lock(1)).then(finish(1, "ok"))
      .then(all { assert(refreshes == 1), assert(generation == 2), assert(safe), expire })

  run login_after_revoke_run =
    init.then(revoke).then(begin(0, "")).then(login).then(expire)
      .then(begin(0, "")).then(lock(0)).then(finish(0, "failed"))
      .then(begin(1, "")).then(lock(1)).then(finish(1, "ok"))
      .then(all { assert(state == "active"), assert(refreshes == 1), assert(safe), expire })
}
