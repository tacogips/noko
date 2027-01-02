// The sign-in protocol of odin/connectors/google together with refresh and
// revoke: two processes, one account record, one lock.
//
// Every sign-in that is stored gets a login of its own. A refresh, a rejection
// and a revoke keep it. A logout removes the record, so that the generation
// starts again at 1: only the login tells the two records apart.
//
// begin reads the record without the lock and opens a loopback listener.
// callback is one browser answer; only a valid one ends the wait. exchange
// spends the code. store takes the lock, reads the record again and writes only
// when no other sign-in, logout or revoke changed it. refresh, logout and revoke
// hold the lock.
// A crash drops whatever the process holds and leaves the last whole record.
//
// odin/connectors/google/replay drives the production steps through these
// traces. The model says nothing about files, sockets, PKCE or time values.
module signin {
  // login is 0 for no record. In the store it is random.
  type Record = { state: str, gen: int, login: int, scopes: Set[str] }
  type Proc = { phase: str, seen: Record, want: Set[str], granted: Set[str], answers: int, exchanges: int }
  type Action = { name: str, p: int, arg: str }

  var record: Record       // state "absent", "active", "rejected" or "revoked"
  var p0: Proc             // phase "idle", "waiting", "answered", "exchanged",
  var p1: Proc             // "queued" (wants the lock) or "locked" (refreshing)
  var owner: int           // lock owner, -1 when free
  var expired: bool
  var refreshes: int
  var expiries: int
  var logins: int          // sign-ins stored so far; never reset
  var lost: bool           // a store replaced scopes it had not seen
  var stale: bool          // a store replaced a sign-in it had not seen
  var revived: bool        // a store replaced a revoke it had not seen
  var previous: int        // generation before the last step
  var lastAction: Action

  pure val absent: Record = { state: "absent", gen: 0, login: 0, scopes: Set() }
  pure val idle: Proc = { phase: "idle", seen: absent, want: Set(), granted: Set(), answers: 0, exchanges: 0 }

  action init = all {
    record' = absent, p0' = idle, p1' = idle, owner' = -1, expired' = false,
    refreshes' = 0, expiries' = 0, logins' = 0, lost' = false, stale' = false, revived' = false, previous' = 0,
    lastAction' = { name: "init", p: 0, arg: "" },
  }

  def proc(p: int): Proc = if (p == 0) p0 else p1

  action setProc(p: int, v: Proc): bool = all {
    p0' = if (p == 0) v else p0,
    p1' = if (p == 1) v else p1,
  }

  // Everything except the processes stays.
  action keep = all {
    record' = record, owner' = owner, expired' = expired, refreshes' = refreshes,
    expiries' = expiries, logins' = logins, lost' = lost, stale' = stale, revived' = revived,
    previous' = record.gen,
  }

  pure def held(r: Record): bool = r.state == "active" or r.state == "rejected"

  // may_replace of flow.odin. A held record can change state only as
  // part of a later generation of the same login with unchanged scopes.
  pure def mayReplace(seen: Record, now: Record): bool =
    if (seen.scopes != now.scopes) false
    else if (seen.state == "absent" or now.state == "absent")
      and { seen.state == "absent", now.state == "absent", seen.gen == 0, now.gen == 0, seen.login == 0, now.login == 0 }
    else and {
      // Login 0 is an unknown sign-in, as in a record of the first format.
      seen.login != 0, seen.login == now.login,
      or {
        and { now.state == seen.state, now.gen == seen.gen },
        and { held(seen), held(now), now.gen > seen.gen },
      },
    }

  action begin(p: int, scope: str): bool = all {
    proc(p).phase == "idle",
    setProc(p, { phase: "waiting", seen: record,
      want: if (held(record)) record.scopes.union(Set(scope)) else Set(scope),
      granted: Set(), answers: 0, exchanges: 0 }),
    keep,
    lastAction' = { name: "begin", p: p, arg: scope },
  }

  // "good", "bad_state" or "denied". Only a valid answer ends the wait.
  action callback(p: int, kind: str): bool = all {
    proc(p).phase == "waiting",
    setProc(p, if (kind == "good") { ...proc(p), phase: "answered", answers: proc(p).answers + 1 }
      else if (kind == "denied") idle else proc(p)),
    keep,
    lastAction' = { name: "callback", p: p, arg: kind },
  }

  // A second valid answer finds the listener closed.
  action late(p: int): bool = all {
    proc(p).phase == "answered",
    setProc(p, proc(p)),
    keep,
    lastAction' = { name: "late", p: p, arg: "" },
  }

  action timeout(p: int): bool = all {
    proc(p).phase == "waiting",
    setProc(p, idle),
    keep,
    lastAction' = { name: "timeout", p: p, arg: "" },
  }

  // After the exchange succeeded a cancel no longer stops the store.
  action cancel(p: int): bool = all {
    proc(p).phase == "waiting" or proc(p).phase == "answered",
    setProc(p, idle),
    keep,
    lastAction' = { name: "cancel", p: p, arg: "" },
  }

  // "all", "part" (the user left out the new scope), "refused" or "network".
  action exchange(p: int, result: str): bool = {
    val s = proc(p)
    val got = if (result == "all") s.want else if (result == "part") s.want.intersect(s.seen.scopes) else Set()
    all {
      s.phase == "answered",
      setProc(p, if (got == Set()) idle
        else { ...s, phase: "exchanged", granted: got, exchanges: s.exchanges + 1 }),
      keep,
      lastAction' = { name: "exchange", p: p, arg: result },
    }
  }

  action store(p: int): bool = {
    val s = proc(p)
    val write = mayReplace(s.seen, record)
    all {
      s.phase == "exchanged",
      owner == -1,
      record' = if (write) { state: "active", gen: record.gen + 1, login: logins + 1, scopes: s.granted } else record,
      logins' = if (write) logins + 1 else logins,
      expired' = if (write) false else expired,
      lost' = (lost or (write and held(record) and record.scopes != s.seen.scopes)),
      stale' = (stale or (write and record.state != "absent" and record.login != s.seen.login)),
      revived' = (revived or (write and record.state == "revoked" and s.seen.state != "revoked")),
      setProc(p, idle),
      owner' = owner, refreshes' = refreshes, expiries' = expiries, previous' = record.gen,
      lastAction' = { name: "store", p: p, arg: "" },
    }
  }

  action crash(p: int): bool = all {
    proc(p).phase != "idle",
    setProc(p, idle),
    owner' = if (owner == p) -1 else owner,
    record' = record, expired' = expired, refreshes' = refreshes, expiries' = expiries,
    logins' = logins, lost' = lost, stale' = stale, revived' = revived, previous' = record.gen,
    lastAction' = { name: "crash", p: p, arg: "" },
  }

  action expire = all {
    record.state == "active", not(expired),
    expired' = true, expiries' = expiries + 1,
    record' = record, p0' = p0, p1' = p1, owner' = owner, refreshes' = refreshes,
    logins' = logins, lost' = lost, stale' = stale, revived' = revived, previous' = record.gen,
    lastAction' = { name: "expire", p: 0, arg: "" },
  }

  // A connector asks for a token while the stored one is expired.
  action ask(p: int): bool = all {
    proc(p).phase == "idle", record.state == "active", expired,
    setProc(p, { ...idle, phase: "queued" }),
    keep,
    lastAction' = { name: "ask", p: p, arg: "" },
  }

  action lock(p: int): bool = all {
    proc(p).phase == "queued", owner == -1,
    owner' = p,
    setProc(p, { ...proc(p), phase: "locked" }),
    record' = record, expired' = expired, refreshes' = refreshes, expiries' = expiries,
    logins' = logins, lost' = lost, stale' = stale, revived' = revived, previous' = record.gen,
    lastAction' = { name: "lock", p: p, arg: "" },
  }

  // "ok", "gone" (invalid_grant) or "network" is what Google answers if needed.
  action refresh(p: int, result: str): bool = {
    val due = record.state == "active" and expired
    all {
      proc(p).phase == "locked", owner == p,
      owner' = -1,
      setProc(p, idle),
      record' = if (due and result == "ok") { ...record, gen: record.gen + 1 }
        else if (due and result == "gone") { ...record, state: "rejected", gen: record.gen + 1 }
        else record,
      expired' = if (due and result == "ok") false else expired,
      refreshes' = if (due and result == "ok") refreshes + 1 else refreshes,
      expiries' = expiries, logins' = logins, lost' = lost, stale' = stale, revived' = revived,
      previous' = record.gen,
      lastAction' = { name: "refresh", p: p, arg: result },
    }
  }

  // "gone": Google confirmed. "network": the local record stays.
  action revoke(result: str): bool = all {
    owner == -1, record.state == "active",
    record' = if (result == "gone") { ...record, state: "revoked", gen: record.gen + 1 } else record,
    p0' = p0, p1' = p1, owner' = owner, expired' = expired, refreshes' = refreshes,
    expiries' = expiries, logins' = logins, lost' = lost, stale' = stale, revived' = revived,
    previous' = record.gen,
    lastAction' = { name: "revoke", p: 0, arg: result },
  }

  // Removes the record, and with it the generation.
  action logout = all {
    owner == -1, record.state != "absent",
    record' = absent, expired' = false,
    p0' = p0, p1' = p1, owner' = owner, refreshes' = refreshes, expiries' = expiries,
    logins' = logins, lost' = lost, stale' = stale, revived' = revived, previous' = record.gen,
    lastAction' = { name: "logout", p: 0, arg: "" },
  }

  action step = {
    nondet p = Set(0, 1).oneOf()
    nondet scope = Set("gmail", "docs", "calendar").oneOf()
    nondet answer = Set("good", "bad_state", "denied").oneOf()
    nondet token = Set("all", "part", "refused", "network").oneOf()
    nondet fresh = Set("ok", "gone", "network").oneOf()
    nondet remote = Set("gone", "network").oneOf()
    any {
      begin(p, scope), callback(p, answer), late(p), timeout(p), cancel(p),
      exchange(p, token), store(p), crash(p), expire, ask(p), lock(p),
      refresh(p, fresh), revoke(remote), logout,
    }
  }

  val oneAnswer = p0.answers <= 1 and p1.answers <= 1 and p0.exchanges <= p0.answers and p1.exchanges <= p1.answers
  val oneRefresher = (p0.phase == "locked" iff owner == 0) and (p1.phase == "locked" iff owner == 1)
  // Within one record. A logout starts the next one at 1.
  val generationsNeverFall = record.state == "absent" or record.gen >= previous
  val noLostScope = not(lost)
  val noStaleLogin = not(stale)
  val revokeHolds = not(revived)
  val refreshesNeedExpiry = refreshes <= expiries
  // No step here stores a record without a login, so the rule for one is checked
  // by itself: two of them are never one sign-in, and no record is.
  pure val unknown: Record = { state: "active", gen: 1, login: 0, scopes: Set("gmail") }
  val unknownNeverMatches = mayReplace(absent, absent) and not(mayReplace(unknown, unknown))
    and not(mayReplace(unknown, { ...unknown, gen: 2 })) and not(mayReplace(absent, unknown))
  pure val observed: Record = { state: "active", gen: 3, login: 1, scopes: Set("gmail") }
  val replacementGuards = and {
    mayReplace(observed, observed),
    mayReplace(observed, { ...observed, gen: 4 }),
    mayReplace(observed, { ...observed, state: "rejected", gen: 4 }),
    not(mayReplace(observed, { ...observed, state: "rejected" })),
    not(mayReplace(observed, { ...observed, gen: 2 })),
    not(mayReplace(observed, { ...observed, scopes: Set("docs") })),
    not(mayReplace(observed, { ...observed, gen: 4, scopes: Set("docs") })),
    not(mayReplace(observed, { ...observed, gen: 4, login: 2 })),
    not(mayReplace(observed, { ...observed, gen: 4, state: "revoked" })),
    not(mayReplace(absent, { ...absent, scopes: Set("gmail") })),
  }
  val safe = and { oneAnswer, oneRefresher, generationsNeverFall, noLostScope, noStaleLogin, revokeHolds,
    refreshesNeedExpiry, unknownNeverMatches, replacementGuards }

  // Signs in once, so that a record exists.
  run signedIn = init.then(begin(0, "gmail")).then(callback(0, "good")).then(exchange(0, "all")).then(store(0))

  run add_service_run =
    signedIn.then(begin(0, "docs")).then(callback(0, "good")).then(late(0)).then(exchange(0, "all")).then(store(0))
      .then(all { assert(record == { state: "active", gen: 2, login: 2, scopes: Set("gmail", "docs") }), assert(safe), expire })
  run cancel_run =
    signedIn.then(begin(0, "docs")).then(cancel(0)).then(begin(0, "docs")).then(callback(0, "good")).then(cancel(0))
      .then(all { assert(record.gen == 1), assert(p0 == idle), assert(safe), expire })
  run timeout_run =
    init.then(begin(0, "gmail")).then(callback(0, "bad_state")).then(timeout(0))
      .then(all { assert(record == absent), assert(safe), begin(0, "gmail") })
  run crash_unsaved_run =
    signedIn.then(begin(0, "docs")).then(callback(0, "good")).then(exchange(0, "all")).then(crash(0))
      .then(all { assert(record.gen == 1), assert(record.scopes == Set("gmail")), assert(safe), expire })
  run two_sign_ins_run =
    signedIn.then(begin(0, "docs")).then(begin(1, "calendar"))
      .then(callback(0, "good")).then(callback(1, "good")).then(exchange(1, "all")).then(exchange(0, "all"))
      .then(store(0)).then(store(1))
      .then(all { assert(record.gen == 2), assert(record.scopes == Set("gmail", "docs")), assert(record.login == 2),
        assert(safe), expire })
  // Both ask for the same scopes and finish in the other order: the first one
  // that stores wins, although the scopes the second one saw are still there.
  run reverse_order_run =
    signedIn.then(begin(0, "gmail")).then(begin(1, "gmail"))
      .then(callback(0, "good")).then(callback(1, "good")).then(exchange(0, "all")).then(exchange(1, "all"))
      .then(store(1)).then(store(0))
      .then(all { assert(record == { state: "active", gen: 2, login: 2, scopes: Set("gmail") }), assert(safe), expire })
  // A logout and a new sign-in reach generation 1 again. The earlier window
  // sees the same generation and scopes and still has another login.
  run recreated_run =
    signedIn.then(begin(0, "gmail")).then(callback(0, "good")).then(exchange(0, "all"))
      .then(logout).then(begin(1, "gmail")).then(callback(1, "good")).then(exchange(1, "all"))
      .then(store(1)).then(store(0))
      .then(all { assert(record == { state: "active", gen: 1, login: 2, scopes: Set("gmail") }), assert(safe), expire })
  run refresh_between_run =
    signedIn.then(expire).then(begin(0, "docs")).then(ask(1)).then(lock(1)).then(callback(0, "good"))
      .then(exchange(0, "all")).then(refresh(1, "ok")).then(store(0))
      .then(all { assert(record.gen == 3), assert(record.scopes == Set("gmail", "docs")), assert(record.login == 2),
        assert(safe), expire })
  run rejected_then_stored_run =
    signedIn.then(expire).then(begin(0, "gmail")).then(ask(1)).then(lock(1)).then(refresh(1, "gone"))
      .then(callback(0, "good")).then(exchange(0, "all")).then(store(0))
      .then(all { assert(record.state == "active"), assert(record.gen == 3), assert(safe), expire })
  run revoke_wins_run =
    signedIn.then(begin(0, "docs")).then(callback(0, "good")).then(exchange(0, "all"))
      .then(revoke("network")).then(revoke("gone")).then(store(0))
      .then(all { assert(record.state == "revoked"), assert(record.gen == 2), assert(safe), begin(0, "docs") })
  run one_refresh_run =
    signedIn.then(expire).then(ask(0)).then(ask(1)).then(lock(0)).then(refresh(0, "ok")).then(lock(1)).then(refresh(1, "ok"))
      .then(all { assert(refreshes == 1), assert(record.gen == 2), assert(safe), expire })
  run network_run =
    signedIn.then(expire).then(ask(0)).then(lock(0)).then(refresh(0, "network")).then(ask(1)).then(lock(1)).then(crash(1))
      .then(all { assert(record.state == "active"), assert(record.gen == 1), assert(safe), ask(0) })
  run partial_run =
    signedIn.then(begin(0, "docs")).then(callback(0, "good")).then(exchange(0, "part")).then(store(0))
      .then(all { assert(record.gen == 2), assert(record.scopes == Set("gmail")), assert(safe), expire })
}
