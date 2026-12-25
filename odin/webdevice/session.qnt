// Quint model of one approved device and its session across the two databases
// (docs/migration/noko-device-approve.md).
//
// The device store and the session database share no transaction, so a poll can
// store a session and lose the device commit (pollLost). One device, one user,
// tokens numbered in the order they were minted. tests/device_approve/replay
// performs every step of each witness on real stores from `op` and `inToken`
// alone and compares `out`. `safe` is written from the design text over ghost
// history.
module device_session {
  var op: str
  var inToken: int
  var out: str
  var device: str     // waiting, approved, used, cancelled
  var revoked: bool
  var enabled: bool
  var session: int    // token of the stored row, 0 for none
  var minted: int
  // Ghost history for the invariant.
  var delivered: int
  var withdrawn: bool
  var disabled: bool

  def valid(t: int): bool = t > 0 and session == t and device == "used" and not(revoked) and enabled

  action record(name: str, t: int, result: str, d: str, r: bool, e: bool, s: int, m: int, given: int): bool = all {
    op' = name,
    inToken' = t,
    out' = result,
    device' = d,
    revoked' = r,
    enabled' = e,
    session' = s,
    minted' = m,
    delivered' = given,
    // Parentheses matter. Assignment binds tighter than `or`.
    withdrawn' = (withdrawn or (name == "withdraw" and result == "ok")),
    disabled' = (disabled or name == "disable"),
  }

  action init = all {
    op' = "init", inToken' = 0, out' = "ok", device' = "waiting", revoked' = false, enabled' = true,
    session' = 0, minted' = 0, delivered' = 0, withdrawn' = false, disabled' = false,
  }

  action approve: bool = {
    val ok = device == "waiting" and enabled
    record("approve", 0, if (ok) "ok" else "refused", if (ok) "approved" else device,
           revoked, enabled, session, minted, delivered)
  }

  action withdraw: bool = {
    val ok = device != "cancelled"
    record("withdraw", 0, if (ok) "ok" else "refused", if (device == "waiting") "cancelled" else device,
           if (device == "approved" or device == "used") true else revoked, enabled, session, minted, delivered)
  }

  action disable: bool = record("disable", 0, "ok", device, revoked, false, session, minted, delivered)

  action poll: bool =
    if (device == "waiting") record("poll", 0, "pending", device, revoked, enabled, session, minted, delivered)
    else if (device != "approved") record("poll", 0, "expired", device, revoked, enabled, session, minted, delivered)
    else if (revoked or not(enabled)) record("poll", 0, "unauthorized", "used", true, enabled, session, minted, delivered)
    else record("poll", 0, "authorized", "used", false, enabled, minted + 1, minted + 1, minted + 1)

  // The session is stored, then the device commit is lost.
  action pollLost: bool = all {
    device == "approved" and not(revoked) and enabled and minted < 3,
    record("pollLost", 0, "unavailable", device, revoked, enabled, minted + 1, minted + 1, delivered),
  }

  action status(t: int): bool = all {
    t <= minted,
    record("status", t, if (valid(t)) "signed-in" else "signed-out", device, revoked, enabled,
           if (session == t and not(valid(t))) 0 else session, minted, delivered),
  }

  action step = {
    nondet t = 1.to(4).oneOf()
    any { approve, withdraw, disable, poll, pollLost, status(t) }
  }

  val safe = and {
    out == "signed-in" implies (inToken == delivered and not(withdrawn) and not(disabled)),
    valid(session) implies session == delivered,
    device == "used" and not(revoked) implies delivered > 0,
  }

  run signIn_run = init.then(poll).then(approve).then(poll).expect(out == "authorized").then(status(1))
    .expect(out == "signed-in").then(poll).expect(out == "expired")
  run refused_run = init.then(withdraw).then(approve).expect(out == "refused").then(poll).expect(out == "expired")
  run revokedEarly_run = init.then(approve).then(withdraw).then(poll).expect(out == "unauthorized")
    .then(poll).expect(out == "expired")
  run revokedLate_run = init.then(approve).then(poll).then(withdraw).then(status(1)).expect(out == "signed-out")
  run disabledEarly_run = init.then(approve).then(disable).then(poll).expect(out == "unauthorized")
  run disabledLate_run = init.then(approve).then(poll).then(disable).then(status(1)).expect(out == "signed-out")
  run lost_run = init.then(approve).then(pollLost).then(status(1)).expect(out == "signed-out")
    .then(poll).expect(out == "authorized").then(status(1)).expect(out == "signed-out")
    .then(status(2)).expect(out == "signed-in")
  run lostUnseen_run = init.then(approve).then(pollLost).then(poll).expect(out == "authorized")
    .then(status(1)).expect(out == "signed-out").then(status(2)).expect(out == "signed-in")
}
