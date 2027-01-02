module consolidate {
  // Catalog consolidation: two sources, one replacement slot, one request
  // receipt, staged writes that may fail, ordinary edits, claims, selection pins
  // and reopen. The model is independent of production code. Sources are 1 and
  // 2 and the replacement ID is 3. A target of 1 or 2 is an overlap. `inp`
  // records every operation and input so the replay can drive the production
  // decision from a trace alone.
  type Head = { present: bool, seq: int, live: bool, claimed: bool, active: bool }
  type State = {
    one: Head, two: Head, fresh: Head, history: int, commits: int,
    rkey: int, rprint: int, status: str, pinned: int
  }
  type Inp = {
    op: str, granted: bool, count: int, first: int, second: int, target: int,
    expfirst: int, expsecond: int, activate: bool, rkey: int, fault: int
  }
  var s: State
  var inp: Inp

  pure def mk(o: str): Inp = {
    op: o, granted: false, count: 0, first: 0, second: 0, target: 0,
    expfirst: 0, expsecond: 0, activate: false, rkey: 0, fault: 0
  }

  pure val born: Head = { present: true, seq: 1, live: true, claimed: false, active: true }
  pure val absent: Head ={ present: false, seq: 0, live: false, claimed: false, active: false }

  pure def head_of(x: State, k: int): Head =
    if (k == 1) x.one else if (k == 2) x.two else x.fresh

  pure def fingerprint(i: Inp): int =
    (((((i.count * 10 + i.first) * 10 + i.second) * 10 + i.target) * 10 + i.expfirst) * 10
      + i.expsecond) * 10 + (if (i.activate) 1 else 0)

  pure def source_refusal(h: Head, expected: int): str =
    if (not(h.present)) "missing"
    else if (h.claimed) "reserved"
    else if (not(h.live)) "missing"
    else if (h.seq != expected) "conflict"
    else "ok"

  // Production order: grant, count, duplicate, overlap, the request lookup,
  // the fresh ID and each source in submitted order.
  pure def rule(x: State, i: Inp): str =
    if (not(i.granted)) "denied"
    else if (i.count < 2) "count"
    else if (i.first == i.second) "duplicate"
    else if (i.target == i.first or i.target == i.second) "overlap"
    else if (x.rkey == i.rkey and x.rprint == fingerprint(i)) "replay"
    else if (x.rkey == i.rkey) "keyconflict"
    else if (x.fresh.present) "reserved"
    else if (source_refusal(head_of(x, i.first), i.expfirst) != "ok")
      source_refusal(head_of(x, i.first), i.expfirst)
    else source_refusal(head_of(x, i.second), i.expsecond)

  pure def retire(h: Head): Head = { ...h, seq: h.seq + 1, active: false }

  // All staged rows are published together or not at all.
  pure def publish(x: State, i: Inp): State = {
    val outcome = rule(x, i)
    if (outcome != "ok") { ...x, status: outcome }
    else if (i.fault != 0) { ...x, status: "fault" }
    else {
      ...x,
      one: retire(x.one), two: retire(x.two),
      fresh: { present: true, seq: 1, live: true, claimed: false, active: i.activate },
      history: x.history + 3, commits: x.commits + 1,
      rkey: i.rkey, rprint: fingerprint(i), status: "ok"
    }
  }

  action init = all {
    s' = { one: born, two: born, fresh: absent, history: 2, commits: 0,
           rkey: 0, rprint: 0, status: "init", pinned: 0 },
    inp' = mk("init")
  }

  action consolidate_request(granted: bool, count: int, first: int, second: int, target: int,
      expfirst: int, expsecond: int, activate: bool, rkey: int, fault: int): bool = {
    val request = {
      op: "consolidate", granted: granted, count: count, first: first, second: second,
      target: target, expfirst: expfirst, expsecond: expsecond, activate: activate,
      rkey: rkey, fault: fault
    }
    all {
      inp' = request,
      s' = publish(s, request)
    }
  }

  // An ordinary edit advances one source and keeps its activation.
  action edit_source(which: int): bool = {
    val h = head_of(s, which)
    val edited = { ...h, seq: h.seq + 1 }
    all {
      inp' = { ...mk("edit"), first: which },
      s' = { ...s,
        one: if (which == 1) edited else s.one,
        two: if (which == 2) edited else s.two,
        history: s.history + 1, status: "ok" }
    }
  }

  action claim_source(which: int): bool = {
    val h = head_of(s, which)
    all {
      inp' = { ...mk("claim"), first: which },
      s' = { ...s,
        one: if (which == 1) { ...h, claimed: true } else s.one,
        two: if (which == 2) { ...h, claimed: true } else s.two,
        status: "ok" }
    }
  }

  // A new selection is granted only for a live active head.
  action pin_head(which: int): bool = {
    val h = head_of(s, which)
    val allowed = h.present and h.live and h.active
    all {
      inp' = { ...mk("pin"), first: which },
      s' = { ...s, status: if (allowed) "ok" else "missing",
             pinned: if (allowed) s.pinned + 1 else s.pinned }
    }
  }

  action reopen_catalog = all {
    inp' = mk("reopen"),
    s' = { ...s, status: "ok" }
  }

  action step = {
    nondet granted = oneOf(Set(true, true, false))
    nondet count = oneOf(Set(1, 2))
    nondet first = oneOf(Set(1, 2))
    nondet second = oneOf(Set(1, 2))
    nondet target = oneOf(Set(1, 2, 3))
    nondet expfirst = oneOf(Set(1, 2, 3))
    nondet expsecond = oneOf(Set(1, 2, 3))
    nondet activate = oneOf(Set(true, false))
    nondet rkey = oneOf(Set(1, 2))
    nondet fault = oneOf(Set(0, 1, 2, 3))
    nondet which = oneOf(Set(1, 2))
    nondet any_head = oneOf(Set(1, 2, 3))
    any {
      consolidate_request(granted, count, first, second, target, expfirst, expsecond, activate, rkey, fault),
      consolidate_request(true, 2, 1, 2, 3, s.one.seq, s.two.seq, activate, rkey, fault),
      edit_source(which),
      claim_source(which),
      pin_head(any_head),
      reopen_catalog
    }
  }

  // Replacement, receipt and both retirements exist together or not at all.
  def atomic = and {
    s.fresh.present iff (s.rkey != 0),
    s.commits == (if (s.fresh.present) 1 else 0),
    s.history == s.one.seq + s.two.seq + (if (s.fresh.present) 1 else 0)
  }
  def sources_retained = s.one.present and s.one.live and s.two.present and s.two.live
  def retired_inactive = s.fresh.present implies (not(s.one.active) and not(s.two.active))
  def safe = and { atomic, sources_retained, retired_inactive }

  action good_request(activate: bool, rkey: int, fault: int): bool =
    consolidate_request(true, 2, 1, 2, 3, 1, 1, activate, rkey, fault)

  run active_run = init
    .then(pin_head(1))
    .then(good_request(true, 1, 0))
    .expect(s.status == "ok" and s.commits == 1 and safe)
    .then(reopen_catalog)
    .then(pin_head(3))
    .expect(s.status == "ok" and s.pinned == 2)
    .then(pin_head(1))
    .expect(s.status == "missing")
    .then(edit_source(1))
    .then(good_request(true, 1, 0))
    .expect(s.status == "replay" and s.one.seq == 3 and safe)
    .then(good_request(false, 1, 0))
    .expect(s.status == "keyconflict")
    .then(good_request(true, 2, 0))
    .expect(s.status == "reserved" and s.commits == 1 and safe)

  run inactive_run = init
    .then(good_request(false, 1, 0))
    .expect(s.status == "ok" and not(s.fresh.active))
    .then(pin_head(3))
    .expect(s.status == "missing" and s.pinned == 0 and safe)

  run stale_run = init
    .then(edit_source(2))
    .then(good_request(true, 1, 0))
    .expect(s.status == "conflict" and s.commits == 0 and s.one.seq == 1 and safe)
    .then(consolidate_request(true, 2, 1, 2, 3, 1, 2, true, 1, 0))
    .expect(s.status == "ok" and s.two.seq == 3 and safe)

  run refusal_run = init
    .then(consolidate_request(false, 2, 1, 2, 3, 1, 1, true, 1, 0))
    .expect(s.status == "denied")
    .then(consolidate_request(true, 1, 1, 2, 3, 1, 1, true, 1, 0))
    .expect(s.status == "count")
    .then(consolidate_request(true, 2, 1, 1, 3, 1, 1, true, 1, 0))
    .expect(s.status == "duplicate")
    .then(consolidate_request(true, 2, 1, 2, 2, 1, 1, true, 1, 0))
    .expect(s.status == "overlap")
    .then(claim_source(2))
    .then(good_request(true, 1, 0))
    .expect(s.status == "reserved" and s.commits == 0 and s.history == 2 and safe)

  run rollback_run = init
    .then(good_request(true, 1, 1))
    .then(good_request(true, 1, 2))
    .then(good_request(true, 1, 3))
    .expect(s.status == "fault" and s.commits == 0 and s.history == 2 and safe)
    .then(good_request(true, 1, 0))
    .expect(s.status == "ok" and s.history == 5 and safe)
}
