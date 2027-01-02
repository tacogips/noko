// The public workflow worker checks the same live attempt on lookup, send,
// and publication. A receipt and an uncertain dispatched attempt both
// prevent another send on reopen. TLS and owning process lifetime are tested
// by the executable loopback consumer.
module authority {
  type State = {
    route: int, grant: int, epoch: int, bound: int, owner: bool,
    admitted: bool, ticket: bool, stopped: bool, uncertain: bool, settled: bool,
    lookups: int, sends: int, receipts: int, op: str
  }
  var s: State

  action init = s' = {
    route: 0, grant: 0, epoch: 0, bound: 0, owner: true,
    admitted: false, ticket: false, stopped: false, uncertain: false,
    settled: false, lookups: 0, sends: 0, receipts: 0, op: "init"
  }

  pure def live(v: State): bool =
    v.admitted and v.ticket and v.owner and v.epoch == v.bound and
    v.route == v.grant and not(v.stopped or v.uncertain or v.settled)

  action admit(route: int, grant: int): bool = {
    val admitted = route == grant
    s' = { ...s, route: route, grant: grant, admitted: admitted,
      ticket: admitted, bound: s.epoch, op: "admit" }
  }

  action lookup = s' = { ...s,
    lookups: s.lookups + (if (live(s) and s.route == 1) 1 else 0), op: "lookup" }

  action send = s' = { ...s,
    sends: s.sends + (if (live(s) and s.sends == 0) 1 else 0), op: "send" }

  action publish = {
    val complete = live(s) and s.sends == 1
    s' = { ...s, settled: s.settled or complete,
      receipts: s.receipts + (if (complete) 1 else 0), op: "publish" }
  }

  action revoke = s' = { ...s, epoch: s.epoch + 1, op: "revoke" }
  action stop = s' = { ...s, stopped: true, op: "stop" }
  action crash = s' = { ...s, owner: false, ticket: false,
    uncertain: s.uncertain or (s.sends > 0 and not(s.settled)), op: "crash" }
  action reopen = s' = { ...s, owner: true,
    ticket: s.admitted and not(s.uncertain or s.settled), op: "reopen" }

  action step = any {
    all { s.op == "init", admit(1, 1) },
    all { s.op == "init", admit(2, 2) },
    all { s.op == "init", admit(1, 2) },
    all { s.op == "init", admit(2, 1) },
    all { s.op != "init", any { lookup, send, publish, revoke, stop, crash, reopen } }
  }

  val safe = and {
    s.lookups > 0 implies s.route == 1 and s.admitted,
    s.sends > 0 implies s.route == s.grant and s.admitted,
    s.receipts <= s.sends,
    s.sends <= 1,
    s.uncertain implies s.receipts == 0
  }

  run revoked_run = init.then(admit(1, 1)).then(lookup).then(revoke).then(send)
    .then(publish).expect(s.lookups == 1 and s.sends == 0 and s.receipts == 0)
  run page_run = init.then(admit(2, 2)).then(lookup).then(send).then(publish)
    .then(crash).then(reopen).then(send).expect(s.lookups == 0 and s.sends == 1 and s.receipts == 1)
  run uncertain_run = init.then(admit(1, 1)).then(send).then(crash)
    .then(reopen).then(send).then(publish).expect(s.uncertain and s.sends == 1 and s.receipts == 0)
  run stopped_run = init.then(admit(2, 2)).then(send).then(stop)
    .then(publish).expect(s.sends == 1 and s.receipts == 0)
}
