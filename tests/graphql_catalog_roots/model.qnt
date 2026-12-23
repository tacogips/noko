module registry_roots {
  // One workflow under the public registry roots. Grants can be lost and
  // restored, a fence can be pinned and a client can present any generation.
  // `inp` records every input so the production replay needs nothing else.
  type State = {
    present: bool, live: bool, seq: int, writes: int,
    author: bool, deleter: bool, visible: bool, outcome: str
  }
  type Inp = { op: str, expected: int, valid: bool, room: bool, principal: bool, pinned: bool }
  var s: State
  var inp: Inp
  var prev: State

  pure val START: State = {
    present: false, live: false, seq: 0, writes: 0,
    author: true, deleter: true, visible: false, outcome: "init"
  }
  pure def plain(o: str): Inp =
    { op: o, expected: 0, valid: true, room: true, principal: true, pinned: false }

  action init = all { s' = START, prev' = START, inp' = plain("init") }

  pure def judge(x: State, i: Inp): str =
    if (not(i.principal) or not(x.author)) "forbidden"
    else if (i.op == "delete" and not(x.deleter)) "forbidden"
    else if (not(i.valid)) "invalid"
    else if (not(i.room)) "full"
    else if (i.op == "register") (if (x.present) "duplicate" else "publish")
    else if (not(x.present)) "missing"
    else if (i.expected != x.seq) "conflict"
    else if (not(x.live)) "missing"
    else if (i.op == "delete" and i.pinned) "pinned"
    else "publish"

  pure def apply_publication(x: State, o: str): State = {
    ...x, present: true, live: o != "delete", visible: o != "delete",
    seq: x.seq + 1, writes: x.writes + 1, outcome: "publish"
  }

  action mutate_wf(i: Inp): bool = {
    val verdict = judge(s, i)
    all {
      inp' = i,
      prev' = s,
      s' = if (verdict == "publish") apply_publication(s, i.op)
           else { ...s, outcome: verdict }
    }
  }

  action register_wf = mutate_wf(plain("register"))
  action update_wf(expected: int): bool = mutate_wf({ ...plain("update"), expected: expected })
  action delete_wf(expected: int): bool = mutate_wf({ ...plain("delete"), expected: expected })

  action read_wf = all {
    inp' = plain("read"),
    prev' = s,
    s' = { ...s, outcome: if (s.present and s.live) "read" else "hidden" }
  }
  action toggle_author = all {
    inp' = plain("author"),
    prev' = s,
    s' = { ...s, author: not(s.author), outcome: "grant" }
  }
  action toggle_deleter = all {
    inp' = plain("deleter"),
    prev' = s,
    s' = { ...s, deleter: not(s.deleter), outcome: "grant" }
  }
  action reopen_wf = all {
    inp' = plain("reopen"),
    prev' = s,
    s' = { ...s, outcome: "reopened" }
  }

  action step = {
    nondet expected = oneOf(Set(0, 1, 2, 3))
    nondet valid = oneOf(Set(false, true))
    nondet room = oneOf(Set(false, true))
    nondet principal = oneOf(Set(false, true))
    nondet pinned = oneOf(Set(false, true))
    nondet op = oneOf(Set("register", "update", "delete"))
    any {
      mutate_wf({ op: op, expected: expected, valid: valid, room: room, principal: principal, pinned: pinned }),
      register_wf,
      update_wf(expected),
      delete_wf(expected),
      read_wf,
      toggle_author,
      toggle_deleter,
      reopen_wf
    }
  }

  def refusal_stable = (s.outcome != "publish") implies
    (s.present == prev.present and s.live == prev.live and s.seq == prev.seq and s.writes == prev.writes)
  def publication_authorized = (s.outcome == "publish") implies (
    inp.principal and prev.author and (inp.op != "delete" or prev.deleter) and inp.valid and inp.room
  )
  def publication_fresh = (s.outcome == "publish") implies (
    if (inp.op == "register") not(prev.present)
    else prev.present and prev.live and inp.expected == prev.seq
  )
  def one_transition = (s.outcome == "publish") implies
    (s.writes == prev.writes + 1 and s.seq == prev.seq + 1)
  def visibility = s.visible == (s.present and s.live)

  def safe = and {
    refusal_stable, publication_authorized, publication_fresh, one_transition, visibility
  }

  run lifecycle_run = init
    .then(register_wf)
    .expect(s.outcome == "publish" and s.seq == 1 and safe)
    .then(read_wf)
    .then(update_wf(1))
    .expect(s.seq == 2 and safe)
    .then(update_wf(1))
    .expect(s.outcome == "conflict" and s.writes == 2 and safe)
    .then(delete_wf(1))
    .expect(s.outcome == "conflict" and s.live and safe)
    .then(delete_wf(2))
    .expect(s.outcome == "publish" and not(s.visible) and safe)
    .then(reopen_wf)
    .then(read_wf)
    .expect(s.outcome == "hidden" and safe)
    .then(register_wf)
    .expect(s.outcome == "duplicate" and safe)
    .then(update_wf(3))
    .expect(s.outcome == "missing" and s.writes == 3 and safe)

  run grant_run = init
    .then(toggle_author)
    .then(register_wf)
    .expect(s.outcome == "forbidden" and s.writes == 0 and safe)
    .then(toggle_author)
    .then(register_wf)
    .then(toggle_deleter)
    .then(delete_wf(1))
    .expect(s.outcome == "forbidden" and s.live and safe)
    .then(mutate_wf({ ...plain("update"), expected: 1, principal: false }))
    .expect(s.outcome == "forbidden" and s.writes == 1 and safe)

  run refusal_run = init
    .then(update_wf(1))
    .expect(s.outcome == "missing" and safe)
    .then(mutate_wf({ ...plain("register"), valid: false }))
    .expect(s.outcome == "invalid" and safe)
    .then(mutate_wf({ ...plain("register"), room: false }))
    .expect(s.outcome == "full" and safe)
    .then(register_wf)
    .then(mutate_wf({ ...plain("delete"), expected: 1, pinned: true }))
    .expect(s.outcome == "pinned" and s.live and s.writes == 1 and safe)
}
