// Two channels over scoped record heads (docs/migration/noko-service-records.md,
// Acceptance and integration). The model covers admission denial, the checked
// decision against the scoped head, one pending write per channel, commit that
// selects only on the exact scope and parent, crash that revokes pending work
// and reopen. Every state keeps the decoded input of the action that produced
// it, so a replay can drive the production decisions from inputs alone.
//
// One key "k" is modelled per scope. A head is live or deleted and carries its
// revision. Revision zero is absence. MAXV is the signed 64 bit maximum.
module service_records {
  pure val MAXV = 9223372036854775807

  type Head = { live: bool, rev: int }
  type Pend = { active: bool, scope: str, parent: int, rev: int, live: bool }
  type Input = { op: str, ch: int, scope: str, verb: str, expected: int, key: str, at: str }

  var inp: Input
  var ha: Head
  var hb: Head
  var p1: Pend
  var p2: Pend
  var up: bool
  var out: str
  var adv: int

  // Built by pure helpers so action parameters are not record fields (QNT200).
  pure def mkInp(o: str, c: int, s: str, v: str, e: int, k: str, a: str): Input =
    { op: o, ch: c, scope: s, verb: v, expected: e, key: k, at: a }
  pure def mkHead(l: bool, r: int): Head = { live: l, rev: r }
  pure def mkPend(s: str, parent: int, l: bool): Pend =
    { active: true, scope: s, parent: parent, rev: parent + 1, live: l }

  pure val NOHEAD = mkHead(false, 0)
  pure val NOPEND: Pend = { active: false, scope: "", parent: 0, rev: 0, live: false }

  pure def headOf(x: Head, y: Head, scope: str): Head = if (scope == "a") x else y
  pure def pendOf(x: Pend, y: Pend, c: int): Pend = if (c == 1) x else y

  // records.decide over memory.decide with an empty receipt. A matching delete
  // of a missing or deleted head is a noop. Otherwise the expectation, the
  // state and the signed maximum are checked in that order.
  pure def decide(verb: str, h: Head, e: int): str =
    if (verb == "del" and h.rev == e and not(h.live)) "Noop"
    else if (e != h.rev) "Conflict"
    else if (verb == "del" and not(h.live)) "Conflict"
    else if (h.rev >= MAXV) "Overflow"
    else "Append"

  // memory.select: the exact scope and the exact parent, never a lookalike.
  pure def selected(p: Pend, at: str, h: Head): bool =
    p.active and p.scope == at and h.rev == p.parent

  action init = all {
    inp' = mkInp("init", 0, "", "", 0, "", ""),
    ha' = NOHEAD,
    hb' = NOHEAD,
    p1' = NOPEND,
    p2' = NOPEND,
    up' = true,
    out' = "Init",
    adv' = 0,
  }

  // Admission and the checked decision. Only an accepted change stages.
  action submit(c: int, s: str, v: str, e: int, k: str): bool = {
    val h = headOf(ha, hb, s)
    val d = if (k != "ok") "Denied" else decide(v, h, e)
    val cur = pendOf(p1, p2, c)
    val np = if (d == "Append") mkPend(s, h.rev, v == "set") else NOPEND
    all {
      up,
      not(cur.active),
      inp' = mkInp("submit", c, s, v, e, k, ""),
      out' = if (d == "Append") "Staged" else d,
      p1' = if (c == 1) np else p1,
      p2' = if (c == 2) np else p2,
      ha' = ha,
      hb' = hb,
      up' = up,
      adv' = 0,
    }
  }

  // Commit at a scope. The pending write is discarded either way.
  action commit(c: int, at: str): bool = {
    val cur = pendOf(p1, p2, c)
    val ok = selected(cur, at, headOf(ha, hb, at))
    val na = if (ok and cur.scope == "a") mkHead(cur.live, cur.rev) else ha
    val nb = if (ok and cur.scope == "b") mkHead(cur.live, cur.rev) else hb
    all {
      up,
      cur.active,
      inp' = mkInp("commit", c, "", "", 0, "", at),
      out' = if (ok) "Committed" else "Unselected",
      ha' = na,
      hb' = nb,
      p1' = if (c == 1) NOPEND else p1,
      p2' = if (c == 2) NOPEND else p2,
      up' = up,
      adv' = (na.rev + nb.rev) - (ha.rev + hb.rev),
    }
  }

  // Restore a fresh stream at the signed maximum, as after a long history.
  action seed(s: str): bool = {
    val h = headOf(ha, hb, s)
    all {
      up,
      h.rev == 0,
      inp' = mkInp("seed", 0, s, "", 0, "", ""),
      out' = "Seeded",
      ha' = if (s == "a") mkHead(true, MAXV) else ha,
      hb' = if (s == "b") mkHead(true, MAXV) else hb,
      p1' = p1,
      p2' = p2,
      up' = up,
      adv' = 0,
    }
  }

  // A crash revokes every pending write. Committed heads stay as they are.
  action crash: bool = all {
    up,
    inp' = mkInp("crash", 0, "", "", 0, "", ""),
    up' = false,
    out' = "Crashed",
    p1' = NOPEND,
    p2' = NOPEND,
    ha' = ha,
    hb' = hb,
    adv' = 0,
  }

  action reopen: bool = all {
    not(up),
    inp' = mkInp("reopen", 0, "", "", 0, "", ""),
    up' = true,
    out' = "Reopened",
    p1' = p1,
    p2' = p2,
    ha' = ha,
    hb' = hb,
    adv' = 0,
  }

  action step = any {
    all {
      nondet c = Set(1, 2).oneOf()
      nondet s = Set("a", "b").oneOf()
      nondet v = Set("set", "del").oneOf()
      nondet e = Set(0, 1, 2, 3, MAXV).oneOf()
      nondet k = Set("ok", "page", "gateway", "blank").oneOf()
      submit(c, s, v, e, k)
    },
    all {
      nondet c = Set(1, 2).oneOf()
      nondet at = Set("a", "b").oneOf()
      commit(c, at)
    },
    all {
      nondet s = Set("a", "b").oneOf()
      seed(s)
    },
    crash,
    reopen,
  }

  pure def pendOk(p: Pend): bool = p.active implies (p.rev == p.parent + 1 and p.parent < MAXV)
  pure def headOk(h: Head): bool = h.rev >= 0 and h.rev <= MAXV and (h.rev == 0 implies not(h.live))

  // An accepted change advances one stream by exactly one. Everything else
  // leaves every head equal. Revisions stay within the signed maximum.
  val advanceOnlyByCommit = (out == "Committed") implies adv == 1
  val refusalKeepsHeads = (out != "Committed") implies adv == 0
  val boundedHeads = headOk(ha) and headOk(hb)
  val boundedPending = pendOk(p1) and pendOk(p2)
  val crashRevokes = not(up) implies (not(p1.active) and not(p2.active))
  val inv = advanceOnlyByCommit and refusalKeepsHeads and boundedHeads and boundedPending and crashRevokes

  // Deterministic witnesses.
  // Two channels at one parent, one winner, both orders.
  run raceWriteWriteTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(submit(2, "a", "set", 0, "ok"))
      .then(commit(1, "a")).then(commit(2, "a"))
      .expect(ha.rev == 1 and ha.live and out == "Unselected" and not(p1.active) and not(p2.active))
  run raceWriteWriteReverseTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(submit(2, "a", "set", 0, "ok"))
      .then(commit(2, "a")).then(commit(1, "a"))
      .expect(ha.rev == 1 and ha.live and out == "Unselected" and not(p1.active) and not(p2.active))
  run raceWriteDeleteTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(commit(1, "a"))
      .then(submit(1, "a", "set", 1, "ok")).then(submit(2, "a", "del", 1, "ok"))
      .then(commit(1, "a")).then(commit(2, "a"))
      .expect(ha.rev == 2 and ha.live and out == "Unselected")
  run raceDeleteWriteTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(commit(1, "a"))
      .then(submit(1, "a", "set", 1, "ok")).then(submit(2, "a", "del", 1, "ok"))
      .then(commit(2, "a")).then(commit(1, "a"))
      .expect(ha.rev == 2 and not(ha.live) and out == "Unselected")

  // A stale writer on a live head conflicts. A kill target for stale acceptance.
  run staleUpdateTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(commit(1, "a"))
      .then(submit(1, "a", "set", 0, "ok"))
      .expect(out == "Conflict" and ha.rev == 1 and not(p1.active))

  // Recreation after a delete keeps the fence. Stale and zero fail, the exact fence wins.
  run staleZeroRecreationTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(commit(1, "a"))
      .then(submit(1, "a", "del", 1, "ok")).then(commit(1, "a"))
      .then(submit(1, "a", "set", 0, "ok"))
      .expect(out == "Conflict" and ha.rev == 2 and not(ha.live) and not(p1.active))
  run staleLowRecreationTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(commit(1, "a"))
      .then(submit(1, "a", "del", 1, "ok")).then(commit(1, "a"))
      .then(submit(1, "a", "set", 1, "ok"))
      .expect(out == "Conflict" and ha.rev == 2 and not(ha.live) and not(p1.active))
  run exactFenceRecreationTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(commit(1, "a"))
      .then(submit(1, "a", "del", 1, "ok")).then(commit(1, "a"))
      .then(submit(1, "a", "set", 2, "ok")).then(commit(1, "a"))
      .expect(out == "Committed" and ha.rev == 3 and ha.live)

  // Denial of reserved and blank keys stages nothing.
  run deniedReservedTest =
    init.then(submit(1, "a", "set", 0, "page"))
      .expect(out == "Denied" and not(p1.active) and ha.rev == 0)
  run deniedBlankTest =
    init.then(submit(2, "b", "set", 0, "blank"))
      .expect(out == "Denied" and not(p2.active) and hb.rev == 0)

  // A missing stream: a matching delete is a noop, a stale delete conflicts.
  run deleteMissingNoopTest =
    init.then(submit(1, "a", "del", 0, "ok"))
      .expect(out == "Noop" and ha.rev == 0 and not(p1.active))
  run deleteMissingStaleTest =
    init.then(submit(1, "a", "del", 1, "ok"))
      .expect(out == "Conflict" and ha.rev == 0 and not(p1.active))

  // Scopes keep separate heads. A commit at another scope selects nothing.
  run scopeIsolationTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(commit(1, "a"))
      .expect(ha.rev == 1 and hb.rev == 0 and not(hb.live))
  run misdirectedCommitTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(commit(1, "b"))
      .expect(out == "Unselected" and ha.rev == 0 and hb.rev == 0 and not(p1.active))

  // Recovery: the old state before commit, the whole successor after commit.
  run crashPrecommitTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(crash).then(reopen)
      .expect(ha.rev == 0 and not(ha.live) and not(p1.active) and up)
  run crashPostcommitTest =
    init.then(submit(1, "a", "set", 0, "ok")).then(commit(1, "a")).then(crash).then(reopen)
      .expect(ha.rev == 1 and ha.live and not(p1.active) and up)

  // The signed maximum: set and delete are refused and the head is unchanged.
  run maxExhaustionSetTest =
    init.then(seed("a")).then(submit(1, "a", "set", MAXV, "ok"))
      .expect(out == "Overflow" and ha.rev == MAXV and not(p1.active))
  run maxExhaustionDeleteTest =
    init.then(seed("b")).then(submit(2, "b", "del", MAXV, "ok"))
      .expect(out == "Overflow" and hb.rev == MAXV and not(p2.active))
}
