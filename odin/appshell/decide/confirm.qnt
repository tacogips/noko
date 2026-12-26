// One confirmation, one cancel: the confirmation of odin/appshell/decide/confirm.odin
// in the world around it. Runs 1 and 2; a run can end and run 2 can start again.
// The hub accepts or refuses, and outcomes can arrive late.
//
// odin/appshell/decide/replay feeds the event of every step to confirm_step and
// compares the whole record and the send decision.
module confirm {
  type Confirm = { phase: str, runId: int, ticket: int }
  type Event = { kind: str, runId: int, ticket: int, live: bool }

  var c: Confirm            // phase "Idle", "Armed", "Ready" or "Sent"
  var ev: Event             // the event of the last step
  var sent: bool            // its send decision
  var live: Set[int]        // runs that have not ended
  var shown: int            // run of the prompt drawn since the last Arm, or 0
  var confirms: int
  var sends: int
  var outstanding: Set[int] // tickets the hub accepted and has not answered
  var answered: Set[int]
  var nextTicket: int
  var bad: bool             // a send named a run that was not shown or not live

  pure val idle: Confirm = { phase: "Idle", runId: 0, ticket: 0 }

  pure def armed(x: Confirm): bool = x.phase == "Armed" or x.phase == "Ready"

  // The table of section 6.3.
  pure def transition(x: Confirm, e: Event): { c: Confirm, send: bool } = {
    val same = { c: x, send: false }
    if (e.kind == "arm") {
      if (e.live and e.runId != 0 and x.phase != "Sent")
        { c: { phase: "Armed", runId: e.runId, ticket: 0 }, send: false }
      else same
    } else if (e.kind == "shown") {
      if (x.phase == "Armed" and e.runId == x.runId) { c: { ...x, phase: "Ready" }, send: false } else same
    } else if (e.kind == "confirm") {
      if (x.phase == "Ready") {
        if (e.live) { c: { phase: "Sent", runId: x.runId, ticket: 0 }, send: true }
        else { c: idle, send: false }
      } else same
    } else if (e.kind == "back") {
      if (armed(x)) { c: idle, send: false } else same
    } else if (e.kind == "data") {
      if (armed(x) and not(e.live)) { c: idle, send: false } else same
    } else if (e.kind == "posted") {
      if (x.phase == "Sent" and x.ticket == 0 and e.ticket != 0) { c: { ...x, ticket: e.ticket }, send: false } else same
    } else if (e.kind == "refused") {
      if (x.phase == "Sent" and x.ticket == 0) { c: idle, send: false } else same
    } else {
      if (x.phase == "Sent" and x.ticket != 0 and e.ticket == x.ticket) { c: idle, send: false } else same
    }
  }

  action init = all {
    c' = idle, ev' = { kind: "init", runId: 0, ticket: 0, live: false }, sent' = false,
    live' = Set(1, 2), shown' = 0, confirms' = 0, sends' = 0,
    outstanding' = Set(), answered' = Set(), nextTicket' = 1, bad' = false,
  }

  // One event with the set of live runs after it.
  action emit(e: Event, after: Set[int]): bool = {
    val r = transition(c, e)
    val rearmed = e.kind == "arm" and e.live and e.runId != 0 and c.phase != "Sent"
    val drawn = e.kind == "shown" and e.runId == c.runId and armed(c)
    all {
      c' = r.c, ev' = e, sent' = r.send, live' = after,
      shown' = if (rearmed) 0 else if (drawn) e.runId else shown,
      confirms' = if (e.kind == "confirm") confirms + 1 else confirms,
      sends' = if (r.send) sends + 1 else sends,
      bad' = (bad or (r.send and (r.c.runId != shown or not(live.contains(r.c.runId))))),
      outstanding' = if (e.kind == "posted") outstanding.union(Set(e.ticket))
                     else if (e.kind == "outcome") outstanding.exclude(Set(e.ticket))
                     else outstanding,
      answered' = if (e.kind == "outcome" and outstanding.contains(e.ticket)) answered.union(Set(e.ticket))
                  else answered,
      nextTicket' = if (e.kind == "posted") nextTicket + 1 else nextTicket,
    }
  }

  action arm(r: int): bool = emit({ kind: "arm", runId: r, ticket: 0, live: live.contains(r) }, live)
  // A frame was drawn that contains the prompt of the current run.
  action draw: bool = all {
    armed(c),
    emit({ kind: "shown", runId: c.runId, ticket: 0, live: false }, live),
  }
  action staleShown(r: int): bool = emit({ kind: "shown", runId: r, ticket: 0, live: false }, live)
  action confirm: bool = emit({ kind: "confirm", runId: 0, ticket: 0, live: live.contains(c.runId) }, live)
  action back: bool = emit({ kind: "back", runId: 0, ticket: 0, live: false }, live)
  action end(r: int): bool = {
    val after = live.exclude(Set(r))
    emit({ kind: "data", runId: 0, ticket: 0, live: after.contains(c.runId) }, after)
  }
  action revive: bool = {
    val after = live.union(Set(2))
    emit({ kind: "data", runId: 0, ticket: 0, live: after.contains(c.runId) }, after)
  }
  // The app posts right after a send, so both answers need a Sent without ticket.
  action posted: bool = all {
    c.phase == "Sent", c.ticket == 0,
    emit({ kind: "posted", runId: 0, ticket: nextTicket, live: false }, live),
  }
  action refused: bool = all {
    c.phase == "Sent", c.ticket == 0,
    emit({ kind: "refused", runId: 0, ticket: 0, live: false }, live),
  }
  action outcome(t: int): bool = emit({ kind: "outcome", runId: 0, ticket: t, live: false }, live)

  action step = {
    nondet r = oneOf(Set(1, 2))
    nondet t = oneOf(outstanding.union(answered).union(Set(0)))
    any {
      arm(r), draw, staleShown(r), confirm, back, end(r), revive, posted, refused, outcome(t),
    }
  }

  val safe = and {
    not(bad),
    sends <= confirms,
    outstanding.size() <= 1,
  }

  run cancel_run =
    init.then(arm(1)).then(draw).then(confirm).then(posted).then(outcome(1))
      .expect(c == idle and sends == 1)

  // The second click of a double click lands before the prompt was drawn.
  run double_click_run =
    init.then(arm(1)).then(confirm).expect(c.phase == "Armed" and sends == 0)

  run gone_run =
    init.then(arm(1)).then(draw).then(end(1)).then(confirm)
      .expect(c == idle and sends == 0)

  run refused_run =
    init.then(arm(1)).then(draw).then(confirm).then(refused).expect(c == idle and sends == 1)

  run old_ticket_run =
    init.then(arm(1)).then(draw).then(confirm).then(posted).then(outcome(1))
      .then(arm(2)).then(draw).then(confirm).then(posted).then(outcome(1))
      .expect(c.phase == "Sent" and c.ticket == 2)

  run rearm_run =
    init.then(arm(1)).then(draw).then(arm(2)).then(confirm).expect(sends == 0)
      .then(draw).then(confirm).expect(sends == 1 and c.runId == 2)
}
