// Read-only browser view from docs/migration/browser-console-entry.md.
// Every published detail belongs to the active binding and selection and
// follows a validated response bracketed by matching bootstrap observations.
// Blocked views have no data, pending request or dispatch. Stale callbacks
// change no view data or work. The client never emits an effect.
module browser {
  type Binding = {
    host: int,
    profile: int,
    port: int,
    workflows: bool,
    workers: bool,
  }

  type Detail = { binding: Binding, target: int }

  type View = {
    phase: str,
    binding: Binding,
    target: int,
    stage: str,
    retired: bool,
    candidate: Detail,
    detail: Detail,
    lastResult: str,
  }

  type Input = {
    op: str,
    ticket: str,
    seen: Binding,
    target: int,
    result: str,
  }

  var s: View
  var inp: Input
  var handled: bool
  var dispatch: str
  var previousOnObsolete: View

  // Host represents the lifetime token. Port represents the bound numeric
  // origin. A bootstrap input has already passed wire and same-origin
  // validation. Workers represents a change to the reported support set even
  // when workflows remains available. Use one isolated variation per binding
  // field. All pairs of these observations can occur in either order. The
  // no-workflows case is a synthetic client gate fixture.
  pure val noBinding: Binding = {
    host: 0, profile: 0, port: 0, workflows: false, workers: false,
  }
  pure val primary: Binding = {
    host: 1, profile: 1, port: 4100, workflows: true, workers: true,
  }
  pure val otherHost = primary.with("host", 2)
  pure val otherProfile = primary.with("profile", 2)
  pure val otherPort = primary.with("port", 4200)
  pure val withoutWorkflows = primary.with("workflows", false)
  pure val withoutWorkers = primary.with("workers", false)
  pure val bindings = Set(primary, otherHost, otherProfile, otherPort, withoutWorkflows, withoutWorkers)
  pure val targets = Set(1, 2)
  pure val refusals = Set("invalid_request", "missing", "conflict", "too_large", "unavailable")
  pure val failures = Set("malformed", "wrong_origin", "redirect", "deadline", "interrupted")

  pure val noDetail: Detail = { binding: noBinding, target: 0 }
  pure val cold: View = {
    phase: "cold", binding: noBinding, target: 0, stage: "none", retired: false,
    candidate: noDetail, detail: noDetail, lastResult: "none",
  }
  pure val noInput: Input = {
    op: "init", ticket: "none", seen: noBinding, target: 0, result: "none",
  }

  // Finite quotient of opaque identities, never a pair of reusable IDs.
  // A pending request owns the only current ticket. Replacing or settling it
  // retires that identity forever. "obsolete" denotes any retired identity,
  // so all earlier callbacks remain stale even if a new request has the same
  // binding and target. Replay creates fresh concrete identities and resolves
  // ticket operands before delivering the event, using actual request history.
  // retired records whether a witness identity exists, not its generation.
  pure def arrives(view: View, ticket: str): bool =
    if (ticket == "current") view.stage != "none"
    else ticket == "obsolete" and view.retired

  pure def retire(view: View): View =
    view.with("stage", "none").with("retired", view.retired or view.stage != "none")
      .with("candidate", noDetail)

  pure def reset(view: View, phase: str, result: str): View =
    cold.with("retired", view.retired or view.stage != "none").with("phase", phase).with("lastResult", result)

  action record(input: Input, view: View, accepted: bool, read: str): bool = all {
    inp' = input,
    s' = view,
    handled' = accepted,
    dispatch' = read,
    previousOnObsolete' = if (input.ticket == "obsolete") s else cold,
  }

  action ignore(input: Input): bool = record(input, s, false, "none")

  action init: bool = all {
    inp' = noInput,
    s' = cold,
    handled' = true,
    dispatch' = "none",
    previousOnObsolete' = cold,
  }

  action connect: bool = {
    val input = noInput.with("op", "connect")
    if (s.phase == "blocked") ignore(input)
    else record(input, reset(s, "loading", "pending").with("stage", "bootstrap"), true, "bootstrap")
  }

  action refresh: bool = {
    val input = noInput.with("op", "refresh")
    if (s.binding == noBinding) ignore(input)
    else if (s.target == 0)
      record(input, retire(s).with("phase", "loading").with("stage", "bootstrap")
        .with("lastResult", "pending"), true, "bootstrap")
    else
      record(input, retire(s).with("stage", "before").with("detail", noDetail)
        .with("lastResult", "pending"), true, "bootstrap")
  }

  // Target 0 represents input that failed selection validation. Switching
  // uses the same selection event with an existing, different target.
  action choose(op: str, target: int): bool = {
    val input = noInput.with("op", op).with("target", target)
    if (targets.contains(target) and s.binding.workflows and
        (s.phase == "ready" or s.phase == "selected") and
        (op == "select" or (s.target != 0 and s.target != target)))
      record(input, retire(s).with("phase", "selected").with("target", target)
        .with("stage", "before").with("detail", noDetail).with("lastResult", "pending"), true, "bootstrap")
    else ignore(input)
  }

  // The first observation establishes the binding. Refresh, preflight and
  // postflight compare against the established binding. No network call
  // follows a mismatch and a changed observation does not establish a binding.
  action bootstrap(ticket: str, seen: Binding): bool = {
    val input = noInput.with("op", "bootstrap").with("ticket", ticket).with("seen", seen)
    all {
      arrives(s, ticket),
      if (ticket != "current" or s.stage == "detail") ignore(input)
      else if (s.binding != noBinding and seen != s.binding)
        record(input, reset(s, "interrupted", "binding_changed"), true, "none")
      else if (s.stage == "bootstrap")
        record(input, retire(s).with("phase", "ready").with("binding", seen)
          .with("lastResult", "ready"), true, "none")
      else if (s.stage == "before")
        record(input, s.with("stage", "detail"), true, "detail")
      else
        record(input, retire(s).with("detail", s.candidate).with("lastResult", "success"), true, "none"),
    }
  }

  // A complete, bounded and decoded reply still needs the exact result key.
  // Its value stays private until the postflight returns on the same ticket.
  // checkTicket is false only in the named negative control.
  action completeWithTicket(ticket: str, target: int, checkTicket: bool): bool = {
    val input = noInput.with("op", "complete").with("ticket", ticket).with("target", target)
    all {
      arrives(s, ticket),
      if ((checkTicket and ticket != "current") or s.stage != "detail") ignore(input)
      else if (target != s.target)
        record(input, reset(s, "interrupted", "wrong_target"), true, "none")
      else
        record(input, s.with("stage", "after").with("candidate", { binding: s.binding, target: target }),
          true, "bootstrap"),
    }
  }

  action complete(ticket: str, target: int): bool = completeWithTicket(ticket, target, true)

  action failRead(ticket: str, reason: str): bool = {
    val input = noInput.with("op", "fail").with("ticket", ticket).with("result", reason)
    all {
      arrives(s, ticket),
      if (ticket != "current") ignore(input)
      else if (refusals.contains(reason) and s.stage == "detail")
        record(input, retire(s).with("phase", "ready").with("target", 0)
          .with("detail", noDetail).with("lastResult", reason), true, "none")
      else record(input, reset(s, "interrupted", reason), true, "none"),
    }
  }

  action deny(ticket: str, reason: str): bool = {
    val input = noInput.with("op", "deny").with("ticket", ticket).with("result", reason)
    all {
      arrives(s, ticket),
      if (ticket != "current") ignore(input)
      else record(input, reset(s, "blocked", reason), true, "none"),
    }
  }

  // An external observation of revocation or sign-out is not a reply to a
  // read. Unlike an obsolete 401/403 it clears the whole view immediately.
  action revokeWithErase(erase: bool): bool =
    record(noInput.with("op", "revoke"), reset(s, "blocked", "revoked")
      .with("detail", if (erase) noDetail else s.detail), true, "none")

  action revoke: bool = revokeWithErase(true)

  // Tear down in-memory work on disconnect, pagehide and restoration. The
  // same document cannot self-authorize after a denial. A new document has
  // its own init, and callbacks from a destroyed document cannot enter it.
  action teardown(op: str): bool =
    if (s.phase == "blocked") ignore(noInput.with("op", op))
    else record(noInput.with("op", op), reset(s, "cold", "none"), true, "none")

  action disconnect: bool = teardown("disconnect")
  action restore: bool = teardown("restore")

  action step: bool = any {
    connect,
    refresh,
    nondet op = Set("select", "switch").oneOf()
    nondet target = Set(0, 1, 2).oneOf()
    choose(op, target),
    nondet ticket = Set("current", "obsolete").oneOf()
    nondet seen = bindings.oneOf()
    bootstrap(ticket, seen),
    nondet ticket = Set("current", "obsolete").oneOf()
    nondet target = targets.oneOf()
    complete(ticket, target),
    nondet ticket = Set("current", "obsolete").oneOf()
    nondet reason = refusals.union(failures).oneOf()
    failRead(ticket, reason),
    nondet ticket = Set("current", "obsolete").oneOf()
    nondet reason = Set("unauthenticated", "forbidden").oneOf()
    deny(ticket, reason),
    revoke,
    disconnect,
    restore,
  }

  // Independent postconditions on the recorded state. In particular, an
  // obsolete delivery may neither be consumed nor schedule another read.
  val bindingSafe: bool = all {
    s.detail != noDetail implies
      (s.phase == "selected" and s.target != 0 and s.detail.target == s.target and
       s.detail.binding == s.binding and s.binding.workflows and
       s.stage == "none" and s.lastResult == "success"),
    s.stage == "after" implies
      (s.candidate != noDetail and s.candidate.target == s.target and s.candidate.binding == s.binding),
    s.stage != "after" implies s.candidate == noDetail,
    s.phase == "selected" implies (targets.contains(s.target) and s.binding.workflows),
    s.phase != "selected" implies s.target == 0,
    s.phase == "ready" implies (s.binding != noBinding and s.stage == "none"),
    s.phase == "loading" implies s.stage == "bootstrap",
    Set("before", "detail", "after").contains(s.stage) implies s.phase == "selected",
    s.lastResult == "success" implies s.detail != noDetail,
    (handled and inp.op == "complete" and s.stage == "after") implies
      (s.detail == noDetail and s.candidate.target == inp.target),
    (handled and inp.op == "bootstrap" and s.detail != noDetail) implies
      (s.detail.binding == inp.seen and s.stage == "none"),
  }

  val blockedSafe: bool = all {
    Set("cold", "blocked", "interrupted").contains(s.phase) implies
      (s.binding == noBinding and s.detail == noDetail and s.candidate == noDetail and
       s.target == 0 and s.stage == "none" and dispatch == "none"),
    inp.op == "revoke" implies s.phase == "blocked",
    (inp.op == "deny" and inp.ticket == "current") implies s.phase == "blocked",
  }

  val ticketSafe: bool = inp.ticket == "obsolete" implies
    (s == previousOnObsolete and not(handled) and dispatch == "none")

  val readOnly: bool = all {
    Set("none", "bootstrap", "detail").contains(dispatch),
    dispatch == "detail" implies
      (inp.op == "bootstrap" and inp.ticket == "current" and handled and
       s.phase == "selected" and s.stage == "detail" and s.binding.workflows and s.binding == inp.seen),
    dispatch == "bootstrap" implies
      (handled and Set("bootstrap", "before", "after").contains(s.stage)),
  }

  val safe: bool = bindingSafe and blockedSafe and ticketSafe and readOnly

  action ready: bool = init.then(connect).then(bootstrap("current", primary))
  action reading: bool = ready.then(choose("select", 1)).then(bootstrap("current", primary))
  action shown: bool = reading.then(complete("current", 1)).then(bootstrap("current", primary))

  run selection_run = init
    .expect(s == cold and inp.op == "init" and dispatch == "none" and safe)
    .then(choose("select", 1)).expect(s == cold and not(handled))
    .then(refresh).expect(s == cold and dispatch == "none")
    .then(connect).expect(s.phase == "loading" and s.stage == "bootstrap" and dispatch == "bootstrap")
    .then(bootstrap("current", primary)).expect(s.phase == "ready" and s.binding == primary and dispatch == "none")
    .then(choose("select", 0)).expect(s.phase == "ready" and not(handled))
    .then(choose("select", 1)).expect(s.phase == "selected" and s.target == 1 and dispatch == "bootstrap")
    .then(bootstrap("current", primary)).expect(s.stage == "detail" and dispatch == "detail")
    .then(complete("current", 1)).expect(s.stage == "after" and s.candidate.target == 1 and s.detail == noDetail)
    .then(bootstrap("current", primary)).expect(s.detail == { binding: primary, target: 1 } and safe)
    .then(choose("switch", 1)).expect(not(handled) and s.detail.target == 1)
    .then(choose("switch", 2)).expect(s.target == 2 and s.detail == noDetail and s.stage == "before")
    .then(bootstrap("current", primary)).expect(dispatch == "detail")
    .then(complete("current", 2)).expect(s.detail == noDetail and s.candidate.target == 2)
    .then(bootstrap("current", primary)).expect(s.detail == { binding: primary, target: 2 } and safe)
    .then(refresh).expect(s.target == 2 and s.detail == noDetail and s.stage == "before" and dispatch == "bootstrap")
    .then(bootstrap("current", primary)).expect(s.stage == "detail" and dispatch == "detail")
    .then(complete("current", 2)).then(bootstrap("current", primary))
    .expect(s.detail == { binding: primary, target: 2 } and safe)

  run bindingChanges_run = ready
    .then(refresh).expect(s.phase == "loading" and s.binding == primary)
    .then(bootstrap("current", otherHost)).expect(s.phase == "interrupted" and s.lastResult == "binding_changed" and safe)
    .then(connect).then(bootstrap("current", otherHost)).expect(s.binding == otherHost and s.phase == "ready")
    .then(connect).then(bootstrap("current", primary)).then(choose("select", 1))
    .then(bootstrap("current", otherProfile)).expect(s.phase == "interrupted" and s.lastResult == "binding_changed" and safe)
    .then(connect).then(bootstrap("current", primary)).then(choose("select", 1))
    .then(bootstrap("current", primary)).then(complete("current", 1))
    .then(bootstrap("current", otherPort)).expect(s.phase == "interrupted" and s.lastResult == "binding_changed" and safe)
    .then(connect).then(bootstrap("current", primary)).then(choose("select", 1))
    .then(bootstrap("current", primary)).then(complete("current", 1))
    .then(bootstrap("current", withoutWorkers)).expect(s.phase == "interrupted" and s.lastResult == "binding_changed" and safe)
    .then(connect).then(bootstrap("current", withoutWorkflows))
    .expect(s.phase == "ready" and s.binding == withoutWorkflows)
    .then(choose("select", 1)).expect(s.phase == "ready" and not(handled) and dispatch == "none" and safe)

  run wrongTarget_run = reading
    .then(complete("current", 2))
    .expect(s.phase == "interrupted" and s.lastResult == "wrong_target" and safe)
    .then(bootstrap("obsolete", primary))
    .expect(s.phase == "interrupted" and s.lastResult == "wrong_target" and not(handled) and safe)

  run refusals_run = reading
    .then(failRead("current", "invalid_request"))
    .expect(s.phase == "ready" and s.binding == primary and s.lastResult == "invalid_request" and dispatch == "none" and safe)
    .then(choose("select", 1)).then(bootstrap("current", primary)).then(failRead("current", "missing"))
    .expect(s.phase == "ready" and s.lastResult == "missing" and s.detail == noDetail and dispatch == "none" and safe)
    .then(choose("select", 1)).then(bootstrap("current", primary)).then(failRead("current", "conflict"))
    .expect(s.phase == "ready" and s.lastResult == "conflict" and s.detail == noDetail and dispatch == "none" and safe)
    .then(choose("select", 1)).then(bootstrap("current", primary)).then(failRead("current", "too_large"))
    .expect(s.phase == "ready" and s.lastResult == "too_large" and s.detail == noDetail and dispatch == "none" and safe)
    .then(choose("select", 1)).then(bootstrap("current", primary)).then(failRead("current", "unavailable"))
    .expect(s.phase == "ready" and s.lastResult == "unavailable" and s.detail == noDetail and dispatch == "none" and safe)

  run interruptions_run = init.then(connect).then(failRead("current", "malformed"))
    .expect(s.phase == "interrupted" and s.lastResult == "malformed" and safe)
    .then(connect).then(failRead("current", "wrong_origin"))
    .expect(s.phase == "interrupted" and s.lastResult == "wrong_origin" and safe)
    .then(connect).then(failRead("current", "redirect"))
    .expect(s.phase == "interrupted" and s.lastResult == "redirect" and safe)
    .then(connect).then(bootstrap("current", primary)).then(choose("select", 1))
    .then(bootstrap("current", primary)).then(complete("current", 1))
    .then(failRead("current", "deadline"))
    .expect(s.phase == "interrupted" and s.lastResult == "deadline" and safe)
    .then(connect).then(bootstrap("current", primary)).then(choose("select", 1))
    .then(bootstrap("current", primary)).then(failRead("current", "interrupted"))
    .expect(s.phase == "interrupted" and s.lastResult == "interrupted" and safe)

  run denial401_run = init.then(connect).then(deny("current", "unauthenticated"))
    .expect(s.phase == "blocked" and s.lastResult == "unauthenticated" and safe)
    .then(connect).expect(s.phase == "blocked" and not(handled) and safe)
    .then(refresh).expect(s.phase == "blocked" and not(handled) and safe)
    .then(choose("select", 1)).expect(s.phase == "blocked" and not(handled) and safe)
    .then(disconnect).then(restore).expect(s.phase == "blocked" and not(handled) and safe)

  run denial403_run = reading.then(complete("current", 1)).then(deny("current", "forbidden"))
    .expect(s.phase == "blocked" and s.lastResult == "forbidden" and s.candidate == noDetail and safe)
    .then(bootstrap("obsolete", primary)).expect(s.phase == "blocked" and not(handled) and safe)

  run staleTicket_run = reading.then(refresh).then(bootstrap("current", primary))
    .expect(s.target == 1 and s.stage == "detail" and s.retired and s.lastResult == "pending")
    .then(complete("obsolete", 1))
    .expect(s.candidate == noDetail and s.detail == noDetail and s.stage == "detail" and not(handled) and safe)
    .then(bootstrap("obsolete", otherHost)).expect(s.binding == primary and s.stage == "detail" and not(handled) and safe)
    .then(failRead("obsolete", "deadline")).expect(s.stage == "detail" and s.lastResult == "pending" and not(handled) and safe)
    .then(deny("obsolete", "forbidden")).expect(s.phase == "selected" and s.stage == "detail" and not(handled) and safe)
    .then(complete("current", 1)).then(bootstrap("current", primary))
    .expect(s.detail.target == 1 and s.lastResult == "success" and safe)
    .then(complete("obsolete", 2)).then(failRead("obsolete", "malformed"))
    .expect(s.detail.target == 1 and s.lastResult == "success" and not(handled) and safe)

  // Replay holds the same obsolete callback across both target changes.
  run ticketAcrossChanges_run = reading.then(refresh).then(bootstrap("current", primary))
    .then(complete("obsolete", 1)).expect(s.target == 1 and s.stage == "detail" and not(handled) and safe)
    .then(choose("switch", 2)).then(bootstrap("current", primary))
    .expect(s.target == 2 and s.stage == "detail" and dispatch == "detail")
    .then(choose("switch", 1)).then(bootstrap("current", primary))
    .then(complete("obsolete", 1))
    .expect(s.target == 1 and s.stage == "detail" and s.candidate == noDetail and not(handled) and safe)
    .then(complete("current", 1)).then(bootstrap("current", primary))
    .expect(s.detail == { binding: primary, target: 1 } and safe)

  run revocation_run = shown
    .expect(s.detail == { binding: primary, target: 1 } and safe)
    .then(revoke).expect(s.phase == "blocked" and s.detail == noDetail and safe)
    .then(complete("obsolete", 1)).expect(s.phase == "blocked" and not(handled) and safe)

  run revokePending_run = reading.then(complete("current", 1))
    .expect(s.candidate.target == 1 and s.detail == noDetail and safe)
    .then(revoke).expect(s.phase == "blocked" and s.candidate == noDetail and safe)
    .then(bootstrap("obsolete", primary)).expect(s.phase == "blocked" and not(handled) and safe)

  run lifecycle_run = reading.then(disconnect)
    .expect(s.phase == "cold" and s.stage == "none" and safe)
    .then(complete("obsolete", 1)).expect(s.phase == "cold" and not(handled) and safe)
    .then(connect).then(restore).expect(s.phase == "cold" and dispatch == "none" and safe)
    .then(connect)
    .then(bootstrap("obsolete", primary)).expect(s.phase == "loading" and s.binding == noBinding and not(handled) and safe)
    .then(bootstrap("current", otherProfile)).expect(s.phase == "ready" and s.binding == otherProfile and safe)
    .then(restore).expect(s.phase == "cold" and safe)

  // Opt-in negative steps for model refutation. The normal step never uses
  // either mutation. Directed witnesses pin the precise violating transition.
  action droppedTicketStep: bool = any {
    step,
    completeWithTicket("obsolete", s.target, false),
  }

  action retainedRevokedDetailStep: bool = any {
    step,
    revokeWithErase(false),
  }

  run droppedTicket_counterexample_run = reading.then(refresh).then(bootstrap("current", primary))
    .expect(s.stage == "detail" and s.candidate == noDetail and safe)
    .then(completeWithTicket("obsolete", 1, false))
    .expect(handled and s.candidate.target == 1 and s.stage == "after" and not(ticketSafe))

  run retainedRevokedDetail_counterexample_run = shown
    .expect(s.detail.target == 1 and safe)
    .then(revokeWithErase(false))
    .expect(s.phase == "blocked" and s.detail.target == 1 and not(blockedSafe))
}
