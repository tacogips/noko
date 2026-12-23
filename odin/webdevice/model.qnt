// Quint model of odin/webdevice (docs/migration/noko-legacy-web-auth-device.md).
//
// Every step records its operation and inputs, then both devices, the start
// window, the clock watermark and the outcome. tests/web_auth_device/replay
// applies each step to the public production Table from the inputs alone and
// compares every field. The policy is TTL 3, capacity 2, 2 starts in 2 seconds.
// Devices 1 and 2, secrets 1 and 2, users 1 and 2. User 0 is the empty name.
// `safe` is written from the design text over ghost history.
module device_auth {
  type Dev = { status: str, secret: int, exp: int, user: int, revoked: bool }

  pure val TTL = 3
  pure val CAPACITY = 2
  pure val RATE = 2
  pure val WINDOW = 2
  pure val absent: Dev = { status: "absent", secret: 0, exp: 0, user: 0, revoked: false }

  var op: str
  var inDevice: int
  var inSecret: int
  var inUser: int
  var inNow: int
  var out: str
  var outUser: int
  var lastNow: int
  var dev1: Dev
  var dev2: Dev
  var starts: List[int]
  // Ghost history for the invariant.
  var got1: int
  var got2: int
  var dead1: bool
  var dead2: bool
  var priorNow: int

  pure def isOpen(x: Dev): bool = x.status == "pending" or x.status == "authorized"
  pure def occupies(x: Dev, now: int): bool = isOpen(x) and now < x.exp
  pure def pruned(x: Dev, now: int): Dev = if (isOpen(x) and not(now < x.exp)) absent else x
  pure def isTerminal(x: Dev): bool = x.status == "consumed" or x.status == "cancelled"
  pure def one(flag: bool): int = if (flag) 1 else 0

  def chosen(d: int): Dev = if (d == 1) dev1 else dev2
  def admits(d: int, s: int, now: int): bool = occupies(chosen(d), now) and chosen(d).secret == s

  action commitStep(name: str, d: int, s: int, u: int, now: int, result: str, user: int,
                    first: Dev, second: Dev, window: List[int], watermark: int): bool = all {
    op' = name,
    inDevice' = d,
    inSecret' = s,
    inUser' = u,
    inNow' = now,
    out' = result,
    outUser' = user,
    lastNow' = watermark,
    dev1' = first,
    dev2' = second,
    starts' = window,
    got1' = got1 + one(d == 1 and result == "authorized"),
    got2' = got2 + one(d == 2 and result == "authorized"),
    // Parentheses matter. Assignment binds tighter than `or`.
    dead1' = (dead1 or isTerminal(first)),
    dead2' = (dead2 or isTerminal(second)),
    priorNow' = lastNow,
  }

  // One device changes, everything else is kept.
  action answer(name: str, d: int, s: int, u: int, now: int, result: str, user: int, changed: Dev): bool =
    commitStep(name, d, s, u, now, result, user,
               if (d == 1) changed else dev1, if (d == 2) changed else dev2, starts, now)

  action refuseClock(name: str, d: int, s: int, u: int, now: int): bool =
    commitStep(name, d, s, u, now, "unavailable", 0, dev1, dev2, starts, lastNow)

  action init = all {
    op' = "init",
    inDevice' = 0,
    inSecret' = 0,
    inUser' = 0,
    inNow' = 0,
    out' = "ok",
    outUser' = 0,
    lastNow' = 0,
    dev1' = absent,
    dev2' = absent,
    starts' = [],
    got1' = 0,
    got2' = 0,
    dead1' = false,
    dead2' = false,
    priorNow' = 0,
  }

  action startDevice(d: int, s: int, now: int): bool =
    if (now < lastNow) refuseClock("start", d, s, 0, now) else {
      val first = pruned(dev1, now)
      val second = pruned(dev2, now)
      val window = starts.select(t => now - t < WINDOW)
      val active = one(occupies(first, now)) + one(occupies(second, now))
      val target = if (d == 1) first else second
      val refused = if (active >= CAPACITY or window.length() >= RATE) "capacity"
                    else if (target.status != "absent") "unavailable"
                    else "ok"
      val created = { status: "pending", secret: s, exp: now + TTL, user: 0, revoked: false }
      commitStep("start", d, s, 0, now, refused, 0,
                 if (d == 1 and refused == "ok") created else first,
                 if (d == 2 and refused == "ok") created else second,
                 if (refused == "ok") window.append(now) else window,
                 now)
    }

  action showDevice(d: int, now: int): bool =
    if (now < lastNow) refuseClock("info", d, 0, 0, now) else {
      val x = chosen(d)
      val result = if (x.status == "pending" and now < x.exp) "ok" else "expired"
      answer("info", d, 0, 0, now, result, 0, x)
    }

  action approveDevice(d: int, u: int, now: int): bool =
    if (now < lastNow) refuseClock("approve", d, 0, u, now) else {
      val x = chosen(d)
      val result = if (not(x.status == "pending" and now < x.exp)) "expired"
                   else if (u == 0) "invalid"
                   else "ok"
      val changed = if (result == "ok") { ...x, status: "authorized", user: u } else x
      answer("approve", d, 0, u, now, result, 0, changed)
    }

  action revokeDevice(d: int, now: int): bool =
    if (now < lastNow) refuseClock("revoke", d, 0, 0, now) else {
      val x = chosen(d)
      val result = if (x.status == "authorized" and now < x.exp) "ok" else "expired"
      val changed = if (result == "ok") { ...x, revoked: true } else x
      answer("revoke", d, 0, 0, now, result, 0, changed)
    }

  action pollDevice(d: int, s: int, now: int): bool =
    if (now < lastNow) refuseClock("poll", d, s, 0, now) else {
      val x = chosen(d)
      val result = if (not(admits(d, s, now))) "expired"
                   else if (x.status == "pending") "pending"
                   else if (x.revoked) "unauthorized"
                   else "authorized"
      val changed = if (result == "authorized" or result == "unauthorized") { ...x, status: "consumed" } else x
      answer("poll", d, s, 0, now, result, if (result == "authorized") x.user else 0, changed)
    }

  action cancelDevice(d: int, s: int, now: int): bool =
    if (now < lastNow) refuseClock("cancel", d, s, 0, now) else {
      val x = chosen(d)
      val result = if (admits(d, s, now)) "ok" else "expired"
      val changed = if (result == "ok") { ...x, status: "cancelled" } else x
      answer("cancel", d, s, 0, now, result, 0, changed)
    }

  action step = {
    nondet d = 1.to(2).oneOf()
    nondet s = 1.to(2).oneOf()
    nondet u = 0.to(2).oneOf()
    nondet delta = Set(-1, 0, 0, 1, 2, 3).oneOf()
    val now = if (lastNow + delta < 0) 0 else lastNow + delta
    any {
      startDevice(d, s, now),
      showDevice(d, now),
      approveDevice(d, u, now),
      revokeDevice(d, now),
      pollDevice(d, s, now),
      cancelDevice(d, s, now),
    }
  }

  val accepted = out == "pending" or out == "authorized" or out == "unauthorized" or (out == "ok" and op != "init")

  val safe = and {
    got1 <= 1,
    got2 <= 1,
    dead1 implies isTerminal(dev1),
    dead2 implies isTerminal(dev2),
    one(occupies(dev1, lastNow)) + one(occupies(dev2, lastNow)) <= CAPACITY,
    starts.length() <= RATE,
    lastNow >= priorNow,
    accepted implies inNow < chosen(inDevice).exp,
    (accepted and (op == "poll" or op == "cancel")) implies inSecret == chosen(inDevice).secret,
  }

  run lifecycle_run =
    init
      .then(startDevice(1, 1, 0))
      .then(showDevice(1, 0))
      .then(pollDevice(1, 1, 0))
      .then(approveDevice(1, 0, 1))
      .then(approveDevice(1, 1, 1))
      .then(pollDevice(1, 1, 2))
      .expect(out == "authorized" and outUser == 1)

  run wrongSecret_run =
    init
      .then(startDevice(1, 1, 0))
      .then(approveDevice(1, 2, 1))
      .then(pollDevice(1, 2, 1))
      .expect(out == "expired")
      .then(cancelDevice(1, 2, 1))
      .expect(out == "expired")
      .then(pollDevice(1, 1, 1))
      .expect(out == "authorized")

  run doublePoll_run =
    init
      .then(startDevice(1, 1, 0))
      .then(approveDevice(1, 1, 1))
      .then(pollDevice(1, 1, 1))
      .then(pollDevice(1, 1, 1))
      .expect(out == "expired")

  run cancelled_run =
    init
      .then(startDevice(2, 2, 0))
      .then(cancelDevice(2, 2, 1))
      .then(pollDevice(2, 2, 1))
      .expect(out == "expired")
      .then(showDevice(2, 1))
      .then(approveDevice(2, 1, 1))
      .expect(out == "expired")

  run expiry_run =
    init
      .then(startDevice(1, 1, 0))
      .then(approveDevice(1, 1, 2))
      .then(pollDevice(1, 1, 3))
      .expect(out == "expired")
      .then(cancelDevice(1, 1, 3))
      .then(showDevice(1, 3))
      .expect(out == "expired")

  run approvedInfo_run =
    init
      .then(startDevice(1, 1, 0))
      .then(approveDevice(1, 1, 0))
      .then(showDevice(1, 0))
      .expect(out == "expired")

  run rollback_run =
    init
      .then(startDevice(1, 1, 2))
      .then(cancelDevice(1, 1, 1))
      .expect(out == "unavailable")
      .then(startDevice(2, 2, 1))
      .expect(out == "unavailable")
      .then(pollDevice(1, 1, 2))
      .expect(out == "pending")

  run capacity_run =
    init
      .then(startDevice(1, 1, 0))
      .then(startDevice(2, 2, 0))
      .then(startDevice(1, 1, 1))
      .expect(out == "capacity")
      .then(startDevice(1, 1, 2))
      .expect(out == "capacity")
      .then(startDevice(1, 1, 3))
      .expect(out == "ok")

  run rate_run =
    init
      .then(startDevice(1, 1, 0))
      .then(cancelDevice(1, 1, 0))
      .then(startDevice(2, 2, 0))
      .then(cancelDevice(2, 2, 0))
      .then(startDevice(2, 2, 1))
      .expect(out == "capacity")
      .then(startDevice(2, 2, 2))
      .expect(out == "unavailable")

  run revoked_run =
    init
      .then(startDevice(1, 1, 0))
      .then(revokeDevice(1, 0))
      .then(approveDevice(1, 1, 0))
      .then(revokeDevice(1, 0))
      .then(pollDevice(1, 1, 1))
      .expect(out == "unauthorized")
      .then(pollDevice(1, 1, 1))
      .expect(out == "expired")
}
