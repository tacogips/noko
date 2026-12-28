// Typed decision authorization and settlement. Inputs describe substitutions,
// control signals and physical driver evidence supplied to the native replay.
module Decision {
  type S = {
    phase: str, grant: str, reservations: int, dispatches: int, sends: int,
    ticket: int, cause: str, receipts: int, published: bool, uncertain: bool,
    accepted: bool
  }
  var op: str
  var s: S

  pure val initial: S = {
    phase: "idle", grant: "fresh", reservations: 0, dispatches: 0, sends: 0,
    ticket: 0, cause: "none", receipts: 0, published: false, uncertain: false,
    accepted: false
  }
  action init = all { op' = "init", s' = initial }

  pure def active(x: S): bool = x.phase == "held" or x.phase == "running"
  pure def stop(x: S, cause: str): S =
    if (active(x)) { ...x, phase: "stopping", cause: cause, accepted: true }
    else { ...x, accepted: false }

  pure def settle(x: S, i: str): S =
    if ((x.phase == "running" or x.phase == "stopping") and i != "stale_return"
        and (i != "early_return" or x.dispatches == 0)) {
      val cause = if (x.cause == "none" and (i == "expire_commit" or i == "backwards_commit"))
        "timeout" else x.cause
      { ...x, phase: "done", grant: "spent", cause: cause, receipts: 1,
        published: x.sends == 1 and cause == "none" and i == "finish",
        uncertain: i == "partial_return" and x.sends == 1, accepted: true }
    } else { ...x, accepted: false }

  pure def transition(x: S, i: str): S =
    if (x.phase == "done") { ...x, accepted: false }
    else if (i == "begin" and x.phase == "idle") {
      { ...x, phase: "held", grant: "held", reservations: 1, ticket: 6, accepted: true }
    } else if (i == "dispatch" and x.phase == "held") {
      { ...x, phase: "running", dispatches: 1, accepted: true }
    } else if (i == "send" and x.phase == "running" and x.sends == 0) {
      { ...x, sends: 1, accepted: true }
    } else if (i == "cancel") stop(x, "cancelled")
    else if (i == "revoke") stop(x, "revoked")
    else if (Set("finish", "partial_return", "refused_return", "early_return", "stale_return",
                 "expire_commit", "backwards_commit").contains(i)) settle(x, i)
    else { ...x, accepted: false }

  action input(i: str): bool = all { op' = i, s' = transition(s, i) }
  action step = {
    nondet i = Set("begin", "dispatch", "send", "cancel", "revoke", "finish", "partial_return",
                   "refused_return", "early_return", "stale_return", "expire_commit", "backwards_commit",
                   "bad_digest", "bad_generation", "bad_suffix", "copied_grant", "foreign_source").oneOf()
    input(i)
  }

  val safe = s.sends <= s.dispatches and s.dispatches <= s.reservations and s.reservations <= 1
    and s.receipts <= s.reservations
    and (s.phase == "done" iff s.receipts == 1)
    and (s.published implies (s.receipts == 1 and s.sends == 1 and s.cause == "none"))
    and (s.uncertain implies (s.receipts == 1 and s.sends == 1 and not(s.published)))

  run match_run = init.then(input("bad_digest")).then(input("bad_generation")).then(input("bad_suffix"))
    .then(input("copied_grant")).then(input("foreign_source")).then(input("begin")).then(input("dispatch"))
    .then(input("send")).then(input("send")).then(input("stale_return")).then(input("early_return"))
    .then(input("finish")).then(input("finish")).expect(safe and s.published and not(s.accepted))
  run held_stop_run = init.then(input("begin")).then(input("revoke")).then(input("dispatch"))
    .then(input("cancel")).then(input("finish")).expect(safe and s.cause == "revoked" and not(s.published))
  run mid_body_run = init.then(input("begin")).then(input("dispatch")).then(input("send")).then(input("cancel"))
    .then(input("partial_return")).expect(safe and s.uncertain and s.cause == "cancelled")
  run refusal_run = init.then(input("begin")).then(input("dispatch")).then(input("send"))
    .then(input("refused_return")).expect(safe and s.receipts == 1 and not(s.published))
  run expiry_run = init.then(input("begin")).then(input("dispatch")).then(input("send"))
    .then(input("expire_commit")).expect(safe and s.cause == "timeout" and not(s.published))
  run backwards_run = init.then(input("begin")).then(input("dispatch")).then(input("send"))
    .then(input("backwards_commit")).expect(safe and s.cause == "timeout" and not(s.published))
}
