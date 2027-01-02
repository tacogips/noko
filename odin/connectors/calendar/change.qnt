// The change protocol of odin/connectors/calendar/change.odin. `applied` is
// what Google did, which the program cannot see. replay/ runs the traces
// through change_next. The model says nothing about HTTP, tokens or time.
module change {
  type Action = { name: str, arg: str }

  var phase: str     // "sending", "waiting", "renewing" or "done"
  var retries: int
  var renewed: bool
  var sends: int
  var applied: int
  var outcome: str
  var lastAction: Action

  pure val answers = Set("unreached", "unsent", "ok", "ok_unread", "error_done", "error_not",
    "lost_done", "lost_not", "limited", "limited_long", "limited_unread", "unauthorized", "refused")
  pure def applies(a: str): bool = Set("ok", "ok_unread", "error_done", "lost_done").contains(a)
  pure def repeats(a: str): bool = Set("unreached", "limited").contains(a)

  pure def ending(a: str): str =
    if (a == "ok") "applied"
    else if (a == "ok_unread") "applied_unread"
    else if (a == "unreached" or a == "unsent") "not_sent"
    else if (Set("limited", "limited_long", "limited_unread").contains(a)) "rate_limited"
    else if (a == "unauthorized") "unauthorized"
    else if (a == "refused") "refused"
    else "unknown"

  action init = all {
    phase' = "sending", retries' = 0, renewed' = false, sends' = 1, applied' = 0, outcome' = "",
    lastAction' = { name: "init", arg: "" },
  }

  action answer(a: str): bool = all {
    phase == "sending",
    applied' = applied + (if (applies(a)) 1 else 0),
    sends' = sends,
    lastAction' = { name: "answer", arg: a },
    if (repeats(a) and retries < 3) all {
      phase' = "waiting", retries' = retries + 1, renewed' = renewed, outcome' = "",
    } else if (a == "unauthorized" and not(renewed)) all {
      phase' = "renewing", retries' = retries, renewed' = true, outcome' = "",
    } else all {
      phase' = "done", retries' = retries, renewed' = renewed, outcome' = ending(a),
    },
  }

  action resend(from: str, name: str): bool = all {
    phase == from,
    phase' = "sending", sends' = sends + 1,
    retries' = retries, renewed' = renewed, applied' = applied, outcome' = "",
    lastAction' = { name: name, arg: "" },
  }
  action tick = resend("waiting", "tick")
  action renew = resend("renewing", "renew")

  action give_up(from: str, name: str, why: str): bool = all {
    phase == from,
    phase' = "done", outcome' = why,
    sends' = sends, retries' = retries, renewed' = renewed, applied' = applied,
    lastAction' = { name: name, arg: "" },
  }
  action cancel = give_up("waiting", "cancel", "cancelled")
  action renew_failed = give_up("renewing", "renew_failed", "signed_out")

  action rest = all {
    phase == "done",
    phase' = phase, outcome' = outcome, sends' = sends, retries' = retries, renewed' = renewed,
    applied' = applied, lastAction' = { name: "rest", arg: "" },
  }

  action step = {
    nondet a = answers.oneOf()
    any { answer(a), tick, renew, cancel, renew_failed, rest }
  }

  val once = applied <= 1
  val no_send_in_doubt = phase != "done" implies applied == 0
  val honest = and {
    Set("not_sent", "rate_limited", "unauthorized", "refused", "cancelled", "signed_out").contains(outcome) implies applied == 0,
    Set("applied", "applied_unread").contains(outcome) implies applied == 1,
  }
  val bounded = sends <= 5 and retries <= 3
  val safe = once and no_send_in_doubt and honest and bounded

  run applied_run = init.then(answer("ok")).then(all { assert(outcome == "applied"), assert(safe), rest })
  run retry_run = init.then(answer("unreached")).then(tick).then(answer("ok_unread"))
    .then(all { assert(sends == 2), assert(outcome == "applied_unread"), assert(safe), rest })
  run renew_run = init.then(answer("unauthorized")).then(renew).then(answer("unauthorized"))
    .then(all { assert(sends == 2), assert(outcome == "unauthorized"), assert(safe), rest })
  run lost_run = init.then(answer("lost_done"))
    .then(all { assert(sends == 1), assert(outcome == "unknown"), assert(safe), rest })
  run longest_run = init.then(answer("unauthorized")).then(renew).then(answer("limited")).then(tick)
    .then(answer("limited")).then(tick).then(answer("limited")).then(tick).then(answer("limited"))
    .then(all { assert(sends == 5), assert(outcome == "rate_limited"), assert(safe), rest })
  // A 429 whose answer did not arrive whole ends the change at once.
  run unread_run = init.then(answer("limited_unread"))
    .then(all { assert(sends == 1), assert(retries == 0), assert(outcome == "rate_limited"), assert(safe), rest })
  run cancel_run = init.then(answer("limited")).then(cancel)
    .then(all { assert(sends == 1), assert(outcome == "cancelled"), assert(safe), rest })
}
