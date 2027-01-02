// Durable sliding window cursor model (docs/migration/noko-window-durable.md).
//
// Written from the contract, not extracted from window.odin. The model folds
// committed window records over one cursor. Each pure function is one record
// the host may append and returns the next state and the reply the production
// fold gives. A rejected record changes nothing, which matches the live
// proposal discipline where a scratch cursor is swapped in only on acceptance.
//
// Scope of this evidence. The model and its production replay cover the
// runstate fold kernel (window_apply, window_fold and window_next) over the
// flowcore window decisions, plus the host rules around it that the kernel does
// not own and the replay consumer keeps outside the kernel, which are the
// per-index start count, the volatile start rights, the result references and
// the ordered join array. Prepare, the runstore image, runhost consume_start,
// the driver and the CLI do not exist in this stage and are not claimed here.
//
// Model bounds. MAXN is 9 so exploration stays small and the 196633 byte
// ceiling is still reachable (2 + 8 * 24578 + 7). The 254 item bound and the
// general inductive claims belong to proofs/Window.lean. A start record after a
// stop is not proposed. The contract closes remaining reserved attempts as
// unlaunched and the kernel has no record for that yet, so it is left open.
//
// Commands
//   quint typecheck odin/runstate/window.qnt
//   quint run odin/runstate/window.qnt --main=window --invariant=safe \
//     --seed=12345 --max-samples=2000 --max-steps=40
//   quint test odin/runstate/window.qnt --main=window --match 'Test$' --seed=12345
// tests/durable_window/model_check.py runs every stage and the mutants.

module window {
  type Tk = { runId: int, wave: int, step: int, serial: int, item: int }
  type Slot = { busy: bool, started: bool, right: bool, tk: Tk }
  type State = {
    phase: str, cause: str, wave: int, n: int, c: int, next: int, base: int,
    used: int, limit: int, spent: int, bytes: int, joined: bool, claim: int,
    slots: int -> Slot, status: int -> str, results: int -> int, escs: int -> int,
    starts: int -> int, out: List[int], logLen: int, acq: int, nxt: str,
    stopNext: int, stopUsed: int, stopDone: int, stopJoined: bool, lastRel: Tk
  }
  type Out = { after: State, reply: str }
  type Input = {
    op: str, slot: int, tk: Tk, ok: bool, escaped: int, cause: str,
    n: int, c: int, limit: int, used: int
  }

  pure val MAXN = 9
  pure val CEIL = 196633
  pure val BUDGET = 256
  pure val RUN = 7
  pure val WORKER = 5
  pure val JOIN = 6
  pure val SLOTS = Set(0, 1)
  pure val KEYS = 0.to(MAXN - 1)
  pure val noTk: Tk = { runId: 0, wave: 0, step: 0, serial: 0, item: 0 }
  pure val noSlot: Slot = { busy: false, started: false, right: false, tk: noTk }
  pure val empty: Input = {
    op: "init", slot: 0, tk: noTk, ok: false, escaped: 0, cause: "",
    n: 0, c: 0, limit: 0, used: 0
  }

  var st: State
  var rep: str
  var inp: Input

  pure def tkw(serial: int, itemIdx: int): Tk =
    { runId: RUN, wave: 1, step: WORKER, serial: serial, item: itemIdx }
  pure def jt(serial: int): Tk =
    { runId: RUN, wave: 1, step: JOIN, serial: serial, item: 0 }

  pure def lim(s: State): int = if (s.limit < BUDGET) s.limit else BUDGET
  pure def cnt(s: State, v: str): int = KEYS.filter(k => s.status.get(k) == v).size()
  pure def busyN(s: State): int = SLOTS.filter(i => s.slots.get(i).busy).size()
  pure def startedN(s: State): int =
    SLOTS.filter(i => s.slots.get(i).busy and s.slots.get(i).started).size()
  pure def rightsOf(s: State): int = SLOTS.filter(i => s.slots.get(i).right).size()
  pure def freeSlot(s: State): int = if (s.slots.get(0).busy) 1 else 0

  // The decision after a restart. A started attempt is never repeated.
  pure def nextOf(s: State): str =
    if (s.phase == "idle") "Open_Window"
    else if (s.phase == "stopped") "Stopped"
    else if (s.joined) "Join_Claimed"
    else if (startedN(s) > 0) "Ambiguous"
    else if (busyN(s) > 0) "Replace"
    else if (cnt(s, "committed") == s.n) "Claim_Join"
    else "Issue"

  pure def fin(s: State): State = { ...s, nxt: nextOf(s) }

  pure def fresh(l: int, u: int): State = fin({
    phase: "idle", cause: "", wave: 1, n: 0, c: 1, next: 0, base: u, used: u,
    limit: l, spent: 0, bytes: 0, joined: false, claim: 0,
    slots: SLOTS.mapBy(i => noSlot), status: KEYS.mapBy(k => "pending"),
    results: KEYS.mapBy(k => 0), escs: KEYS.mapBy(k => 0), starts: KEYS.mapBy(k => 0),
    out: [], logLen: 0, acq: 0, nxt: "", stopNext: 0, stopUsed: 0, stopDone: 0,
    stopJoined: false, lastRel: noTk
  })

  pure def refuse(s: State): Out = { after: s, reply: "Rejected" }
  pure def accept(s: State): Out = { after: fin({ ...s, logLen: s.logLen + 1 }), reply: "Applied" }

  pure def expIssue(s: State): Tk =
    { runId: RUN, wave: s.wave, step: WORKER, serial: s.used + 1, item: s.next }
  pure def expClaim(s: State): Tk =
    { runId: RUN, wave: s.wave, step: JOIN, serial: s.used + 1, item: 0 }

  // Open. Source serial one is the wave. N workers and one join must fit.
  pure def openE(s: State, nn: int, cc: int): Out =
    if (s.phase != "idle" or nn > 254 or cc < 1 or cc > 2 or s.used < s.wave
        or s.used > lim(s) or nn + 1 > lim(s) - s.used)
      refuse(s)
    else accept({
      ...s, phase: "running", cause: "", n: nn, c: cc, next: 0, base: s.used,
      spent: 0, bytes: 2, joined: false, claim: 0, slots: SLOTS.mapBy(i => noSlot),
      status: KEYS.mapBy(k => "pending"), results: KEYS.mapBy(k => 0),
      escs: KEYS.mapBy(k => 0), starts: KEYS.mapBy(k => 0), out: []
    })

  // Issue. Only into the lowest free slot, one debit, the recorded ticket must
  // equal the recomputed one.
  pure def issueE(s: State, i: int, tk: Tk): Out =
    if (s.phase != "running" or s.next >= s.n or cnt(s, "live") >= s.c
        or s.spent >= s.n + 1 or s.used >= lim(s) or i != freeSlot(s) or i >= s.c
        or tk != expIssue(s))
      refuse(s)
    else accept({
      ...s, used: s.used + 1, spent: s.spent + 1, next: s.next + 1,
      slots: s.slots.set(i, { busy: true, started: false, right: false, tk: tk }),
      status: s.status.set(s.next, "live")
    })

  // Dispatch. The logical start is consumed once per attempt. Only a fresh
  // confirmed dispatch mints a volatile right in this acquisition. No debit.
  pure def dispatchE(s: State, i: int, tk: Tk): Out =
    if (s.phase != "running" or not(s.slots.get(i).busy) or s.slots.get(i).tk != tk
        or s.slots.get(i).started)
      refuse(s)
    else accept({
      ...s,
      slots: s.slots.set(i, { ...s.slots.get(i), started: true, right: true }),
      starts: s.starts.set(tk.item, s.starts.get(tk.item) + 1)
    })

  // The first terminal cause wins. A stop revokes every right.
  pure def stopS(s: State, cause: str): State =
    if (s.phase == "running" and cause != "")
      {
        ...s, phase: "stopped", cause: cause, stopNext: s.next, stopUsed: s.used,
        stopDone: cnt(s, "committed"), stopJoined: s.joined,
        slots: SLOTS.mapBy(i => { ...s.slots.get(i), right: false })
      }
    else s

  pure def release(s: State, i: int, v: str): State = {
    ...s, slots: s.slots.set(i, noSlot),
    status: s.status.set(s.slots.get(i).tk.item, v), lastRel: s.slots.get(i).tk
  }

  pure def accepts(s: State, i: int, tk: Tk): bool =
    s.phase != "idle" and s.slots.get(i).busy and s.slots.get(i).started and
    s.slots.get(i).tk == tk and tk.runId == RUN and tk.wave == s.wave and
    tk.step == WORKER and tk.item < s.n

  pure def addB(s: State, esc: int): int = esc + (if (cnt(s, "committed") > 0) 1 else 0)

  // Settle. Stale, forged, repeated, unstarted and late replies are rejected.
  // A valid receipt after a stop drains its slot and keeps nothing.
  pure def settleE(s: State, i: int, tk: Tk, ok: bool, esc: int): Out =
    if (not(accepts(s, i, tk))) refuse(s)
    else if (s.phase == "stopped") accept(release(s, i, "dropped"))
    else if (not(ok)) accept(release(stopS(s, "failed"), i, "dropped"))
    else if (addB(s, esc) > CEIL - s.bytes) accept(release(stopS(s, "limit"), i, "dropped"))
    else if (s.status.get(tk.item) == "committed") refuse(s)
    else accept({
      ...release(s, i, "committed"),
      results: s.results.set(tk.item, tk.serial),
      escs: s.escs.set(tk.item, esc),
      bytes: s.bytes + addB(s, esc)
    })

  pure def ready(s: State): bool =
    s.phase == "running" and not(s.joined) and cnt(s, "committed") == s.n and busyN(s) == 0

  // Claim. The join is reserved once, only with full coverage, and the array is
  // assembled by index, never by completion order.
  pure def claimE(s: State, tk: Tk): Out =
    if (not(ready(s)) or s.spent >= s.n + 1 or s.used >= lim(s) or tk != expClaim(s))
      refuse(s)
    else accept({
      ...s, used: s.used + 1, spent: s.spent + 1, joined: true, claim: s.used + 1,
      out: range(0, s.n).foldl([], (acc, k) => acc.append(s.results.get(k)))
    })

  pure def stopE(s: State, cause: str): Out =
    if (s.phase == "running" and cause != "") accept(stopS(s, cause)) else refuse(s)

  // A cut. The prefix refolds to the same cursor. The new acquisition holds no
  // volatile right, so a start can only follow a fresh confirmed dispatch.
  pure def restartE(s: State): Out = {
    after: fin({
      ...s, acq: s.acq + 1, slots: SLOTS.mapBy(i => { ...s.slots.get(i), right: false })
    }),
    reply: "Restarted"
  }

  // Ticket inputs are the true ticket with one wrong field, or a released one.
  pure def perturb(b: Tk, mode: str, rel: Tk): Tk =
    if (mode == "run") { ...b, runId: b.runId + 1 }
    else if (mode == "wave") { ...b, wave: b.wave + 1 }
    else if (mode == "step") { ...b, step: b.step + 1 }
    else if (mode == "serial") { ...b, serial: b.serial + 1 }
    else if (mode == "item") { ...b, item: b.item + 1 }
    else if (mode == "released") rel
    else b

  pure val MODES = Set("exact", "exact", "run", "wave", "step", "serial", "item", "released")

  action begin(l: int, u: int): bool = all {
    st' = fresh(l, u), rep' = "", inp' = { ...empty, limit: l, used: u },
  }
  action init = {
    nondet l = oneOf(Set(2, 4, 6, 8, 14, 20, 256))
    nondet u = oneOf(Set(1, 2, 3))
    begin(l, u)
  }
  action applyA(o: Out, i: Input): bool = all {
    st' = o.after, rep' = o.reply, inp' = i,
  }
  action openA(nn: int, cc: int): bool =
    applyA(openE(st, nn, cc), { ...empty, op: "open", n: nn, c: cc })
  action issueA(i: int, tk: Tk): bool =
    applyA(issueE(st, i, tk), { ...empty, op: "issue", slot: i, tk: tk })
  action dispatchA(i: int, tk: Tk): bool =
    applyA(dispatchE(st, i, tk), { ...empty, op: "dispatch", slot: i, tk: tk })
  action settleA(i: int, tk: Tk, ok: bool, esc: int): bool =
    applyA(settleE(st, i, tk, ok, esc),
           { ...empty, op: "settle", slot: i, tk: tk, ok: ok, escaped: esc })
  action claimA(tk: Tk): bool =
    applyA(claimE(st, tk), { ...empty, op: "claim", tk: tk })
  action stopA(cause: str): bool =
    applyA(stopE(st, cause), { ...empty, op: "stop", cause: cause })
  action restartA: bool =
    applyA(restartE(st), { ...empty, op: "restart" })

  action step = any {
    {
      nondet nn = oneOf(Set(0, 1, 2, 3, 4, 9))
      nondet cc = oneOf(Set(1, 2))
      openA(nn, cc)
    },
    issueA(freeSlot(st), expIssue(st)),
    {
      nondet i = oneOf(SLOTS)
      nondet m = oneOf(MODES)
      issueA(i, perturb(expIssue(st), m, st.lastRel))
    },
    {
      nondet i = oneOf(SLOTS)
      all { st.phase == "running", dispatchA(i, st.slots.get(i).tk) }
    },
    {
      nondet i = oneOf(SLOTS)
      nondet j = oneOf(SLOTS)
      nondet m = oneOf(MODES)
      all { st.phase == "running", dispatchA(i, perturb(st.slots.get(j).tk, m, st.lastRel)) }
    },
    {
      nondet i = oneOf(SLOTS)
      nondet ok = oneOf(Set(true, true, false))
      nondet esc = oneOf(Set(3, 24578))
      settleA(i, st.slots.get(i).tk, ok, esc)
    },
    {
      nondet i = oneOf(SLOTS)
      nondet j = oneOf(SLOTS)
      nondet m = oneOf(MODES)
      nondet ok = oneOf(Set(true, false))
      nondet esc = oneOf(Set(3, 24578))
      settleA(i, perturb(st.slots.get(j).tk, m, st.lastRel), ok, esc)
    },
    claimA(expClaim(st)),
    {
      nondet m = oneOf(MODES)
      claimA(perturb(expClaim(st), m, st.lastRel))
    },
    {
      nondet cause = oneOf(Set("cancelled", "timeout", "oom", ""))
      stopA(cause)
    },
    restartA,
  }

  // Invariants, independent of window.odin.
  val partitionOk = (st.phase != "idle") implies and {
    st.next <= st.n,
    st.n <= MAXN,
    KEYS.forall(k => (k < st.next) == (st.status.get(k) != "pending")),
    cnt(st, "committed") + cnt(st, "live") + cnt(st, "dropped") == st.next,
    (st.phase == "running") implies (cnt(st, "dropped") == 0),
  }

  val capacityOk = (st.phase != "idle") implies and {
    cnt(st, "live") <= st.c,
    st.c <= 2,
    busyN(st) == cnt(st, "live"),
    SLOTS.forall(i => st.slots.get(i).busy implies and {
      i < st.c,
      st.slots.get(i).tk.item < st.next,
      st.status.get(st.slots.get(i).tk.item) == "live",
    }),
    SLOTS.forall(i => SLOTS.forall(j =>
      (i != j and st.slots.get(i).busy and st.slots.get(j).busy)
        implies (st.slots.get(i).tk.item != st.slots.get(j).tk.item))),
  }

  // One ticket per index, one serial per ticket, all inside this run and wave.
  val identityOk = (st.phase != "idle") implies SLOTS.forall(i =>
    st.slots.get(i).busy implies and {
      st.slots.get(i).tk.runId == RUN,
      st.slots.get(i).tk.wave == st.wave,
      st.slots.get(i).tk.step == WORKER,
      st.slots.get(i).tk.serial == st.base + st.slots.get(i).tk.item + 1,
    })

  // Every reserved serial is debited once. Dispatch and restart never debit.
  val creditOk = (st.phase != "idle") implies and {
    st.spent <= st.n + 1,
    st.used == st.base + st.spent,
    st.spent == st.next + (if (st.joined) 1 else 0),
    st.base + st.n + 1 <= lim(st),
  }

  val startsOk = and {
    KEYS.forall(k => st.starts.get(k) <= 1),
    KEYS.forall(k => (st.status.get(k) == "pending") implies (st.starts.get(k) == 0)),
    KEYS.forall(k => (st.status.get(k) == "committed" or st.status.get(k) == "dropped")
                     implies (st.starts.get(k) == 1)),
    SLOTS.forall(i => st.slots.get(i).busy implies
      ((st.starts.get(st.slots.get(i).tk.item) == 1) == st.slots.get(i).started)),
  }

  val rightsOk = and {
    SLOTS.forall(i => st.slots.get(i).right implies
      (st.slots.get(i).busy and st.slots.get(i).started)),
    (st.phase != "running") implies (rightsOf(st) == 0),
  }

  val bytesOk = (st.phase != "idle") implies and {
    st.bytes <= CEIL,
    st.bytes == 2 + KEYS.fold(0, (a, k) => a + st.escs.get(k))
                + (if (cnt(st, "committed") > 0) cnt(st, "committed") - 1 else 0),
  }

  val joinOk = (st.phase != "idle") implies and {
    KEYS.forall(k => (st.status.get(k) == "committed") == (st.results.get(k) != 0)),
    st.joined implies and {
      cnt(st, "committed") == st.n,
      cnt(st, "live") == 0,
      st.claim == st.base + st.n + 1,
      st.out.length() == st.n,
      KEYS.forall(k => k < st.n implies (st.out.nth(k) == st.results.get(k))),
      KEYS.forall(k => k < st.n implies (st.results.get(k) == st.base + k + 1)),
    },
    (not(st.joined)) implies and { st.out == [], st.claim == 0 },
  }

  val stoppedOk = and {
    (st.phase == "stopped") implies and {
      st.cause != "",
      st.next == st.stopNext,
      st.used == st.stopUsed,
      cnt(st, "committed") == st.stopDone,
      st.joined == st.stopJoined,
    },
    (st.phase == "running") implies (st.cause == ""),
    (st.phase == "idle") implies (busyN(st) == 0 and st.logLen == 0),
  }

  val safe = and {
    partitionOk, capacityOk, identityOk, creditOk, startsOk, rightsOk, bytesOk,
    joinOk, stoppedOk,
  }

  // --- named witnesses --------------------------------------------------------

  action job(serial: int, itemIdx: int, slot: int, esc: int): bool =
    issueA(slot, tkw(serial, itemIdx)).expect(rep == "Applied")
      .then(dispatchA(slot, tkw(serial, itemIdx)).expect(rep == "Applied"))
      .then(settleA(slot, tkw(serial, itemIdx), true, esc).expect(rep == "Applied"))

  // Empty list. The join is the only step after open and it is claimed once.
  run emptyTest = begin(8, 1)
    .then(restartA.expect(rep == "Restarted" and st.nxt == "Open_Window" and st.acq == 1))
    .then(openA(0, 1).expect(rep == "Applied" and st.n == 0 and st.nxt == "Claim_Join"))
    .then(issueA(0, tkw(2, 0)).expect(rep == "Rejected" and st.used == 1))
    .then(claimA(jt(2)).expect(rep == "Applied" and st.out == [] and st.used == 2 and
                               st.joined and st.claim == 2 and st.nxt == "Join_Claimed"))
    .then(restartA.expect(st.nxt == "Join_Claimed" and st.joined and st.acq == 2))
    .then(claimA(jt(3)).expect(rep == "Rejected" and st.used == 2))

  // Refill. Item 0 stays blocked while 2 and 3 start and the join keeps input order.
  run refillTest = begin(20, 1)
    .then(openA(4, 2).expect(rep == "Applied" and st.wave == 1 and st.nxt == "Issue"))
    .then(issueA(0, tkw(2, 0)).expect(rep == "Applied" and st.next == 1 and
                                      st.nxt == "Replace" and rightsOf(st) == 0))
    .then(issueA(1, tkw(3, 1)).expect(rep == "Applied" and st.next == 2 and st.used == 3))
    .then(issueA(0, tkw(4, 2)).expect(rep == "Rejected" and st.used == 3))
    .then(dispatchA(0, tkw(2, 0)).expect(rep == "Applied" and st.starts.get(0) == 1 and
                                         rightsOf(st) == 1 and st.nxt == "Ambiguous"))
    .then(dispatchA(1, tkw(3, 1)).expect(rep == "Applied" and rightsOf(st) == 2 and st.used == 3))
    .then(settleA(1, tkw(3, 1), true, 3).expect(
      rep == "Applied" and cnt(st, "committed") == 1 and cnt(st, "live") == 1 and
      st.bytes == 5 and rightsOf(st) == 1))
    .then(issueA(1, tkw(4, 2)).expect(rep == "Applied" and st.status.get(0) == "live" and st.next == 3))
    .then(dispatchA(1, tkw(4, 2)))
    .then(settleA(1, tkw(4, 2), true, 3))
    .then(issueA(1, tkw(5, 3)).expect(rep == "Applied" and st.next == 4))
    .then(dispatchA(1, tkw(5, 3)))
    .then(settleA(1, tkw(5, 3), true, 3).expect(cnt(st, "committed") == 3 and st.bytes == 13))
    .then(claimA(jt(6)).expect(rep == "Rejected" and not(st.joined) and st.nxt == "Ambiguous"))
    .then(settleA(0, tkw(2, 0), true, 3).expect(
      rep == "Applied" and cnt(st, "committed") == 4 and st.nxt == "Claim_Join"))
    .then(claimA(jt(6)).expect(rep == "Applied" and st.out == [2, 3, 4, 5] and
                               st.used == 6 and st.claim == 6))

  // Reverse completion order gives the same ordered references. Equal escaped
  // values stay distinct because the commit is by index.
  run reverseTest = begin(20, 1)
    .then(openA(2, 2))
    .then(issueA(0, tkw(2, 0))).then(issueA(1, tkw(3, 1)))
    .then(dispatchA(0, tkw(2, 0))).then(dispatchA(1, tkw(3, 1)))
    .then(settleA(1, tkw(3, 1), true, 3).expect(rep == "Applied" and st.status.get(1) == "committed"))
    .then(settleA(0, tkw(2, 0), true, 3).expect(rep == "Applied" and st.bytes == 9))
    .then(claimA(jt(4)).expect(rep == "Applied" and st.out == [2, 3] and st.used == 4))

  // Capacity one is serial.
  run capacityOneTest = begin(20, 1)
    .then(openA(3, 1).expect(rep == "Applied"))
    .then(issueA(0, tkw(2, 0)).expect(rep == "Applied"))
    .then(issueA(0, tkw(3, 1)).expect(rep == "Rejected" and st.next == 1))
    .then(issueA(1, tkw(3, 1)).expect(rep == "Rejected" and st.next == 1))
    .then(dispatchA(0, tkw(2, 0)))
    .then(settleA(0, tkw(2, 0), true, 3).expect(rep == "Applied"))
    .then(issueA(0, tkw(3, 1)).expect(rep == "Applied" and st.slots.get(0).tk == tkw(3, 1)))

  // Forged issue records. A wrong slot, item, serial or run never opens a slot.
  run forgedIssueTest = begin(20, 1)
    .then(openA(3, 2))
    .then(issueA(1, tkw(2, 0)).expect(rep == "Rejected" and st.next == 0))
    .then(issueA(0, tkw(2, 1)).expect(rep == "Rejected" and st.next == 0))
    .then(issueA(0, tkw(3, 0)).expect(rep == "Rejected" and st.next == 0))
    .then(issueA(0, { ...tkw(2, 0), runId: RUN + 1 }).expect(rep == "Rejected" and st.next == 0))
    .then(issueA(0, tkw(2, 0)).expect(rep == "Applied" and st.used == 2 and st.logLen == 2))

  // Stale, forged, repeated, unstarted and reused receipts change nothing.
  run staleTest = begin(20, 1)
    .then(openA(3, 2))
    .then(issueA(0, tkw(2, 0))).then(issueA(1, tkw(3, 1)))
    .then(settleA(0, tkw(2, 0), true, 3).expect(rep == "Rejected" and cnt(st, "live") == 2))
    .then(dispatchA(0, tkw(2, 0)).expect(rep == "Applied"))
    .then(dispatchA(0, tkw(2, 0)).expect(rep == "Rejected" and st.starts.get(0) == 1))
    .then(dispatchA(1, tkw(2, 0)).expect(rep == "Rejected" and not(st.slots.get(1).started)))
    .then(dispatchA(1, tkw(3, 1)).expect(rep == "Applied"))
    .then(settleA(1, tkw(2, 0), true, 3).expect(rep == "Rejected"))
    .then(settleA(0, tkw(3, 1), true, 3).expect(rep == "Rejected"))
    .then(settleA(0, { ...tkw(2, 0), runId: RUN + 1 }, true, 3).expect(rep == "Rejected"))
    .then(settleA(0, { ...tkw(2, 0), wave: 2 }, true, 3).expect(rep == "Rejected"))
    .then(settleA(0, { ...tkw(2, 0), step: WORKER + 1 }, true, 3).expect(rep == "Rejected"))
    .then(settleA(0, tkw(3, 0), true, 3).expect(rep == "Rejected"))
    .then(settleA(0, tkw(2, 1), true, 3).expect(rep == "Rejected"))
    .then(settleA(0, tkw(2, 0), true, 3).expect(rep == "Applied" and st.bytes == 5))
    .then(settleA(0, tkw(2, 0), true, 3).expect(rep == "Rejected" and st.bytes == 5))
    .then(issueA(0, tkw(4, 2)).expect(rep == "Applied"))
    .then(dispatchA(0, tkw(4, 2)))
    .then(settleA(0, tkw(2, 0), true, 3).expect(rep == "Rejected" and cnt(st, "committed") == 1))

  // Crash cuts. Every cut refolds to the same cursor with no right. A started
  // attempt is never started again and a committed completion survives.
  run crashCutsTest = begin(20, 1)
    .then(restartA.expect(st.nxt == "Open_Window"))
    .then(openA(2, 1).expect(st.nxt == "Issue"))
    .then(restartA.expect(rep == "Restarted" and st.nxt == "Issue"))
    .then(issueA(0, tkw(2, 0)).expect(rep == "Applied" and st.nxt == "Replace"))
    .then(restartA.expect(st.nxt == "Replace" and rightsOf(st) == 0 and st.used == 2))
    .then(dispatchA(0, tkw(2, 0)).expect(rep == "Applied" and st.nxt == "Ambiguous" and rightsOf(st) == 1))
    .then(restartA.expect(st.nxt == "Ambiguous" and rightsOf(st) == 0 and st.starts.get(0) == 1))
    .then(dispatchA(0, tkw(2, 0)).expect(rep == "Rejected" and st.starts.get(0) == 1 and rightsOf(st) == 0))
    .then(settleA(0, tkw(2, 0), true, 3).expect(rep == "Applied" and cnt(st, "committed") == 1 and st.nxt == "Issue"))
    .then(restartA.expect(st.nxt == "Issue" and st.results.get(0) == 2))
    .then(job(3, 1, 0, 3))
    .then(restartA.expect(st.nxt == "Claim_Join" and st.out == []))
    .then(claimA(jt(4)).expect(rep == "Applied" and st.nxt == "Join_Claimed"))
    .then(restartA.expect(st.nxt == "Join_Claimed" and st.out == [2, 3] and st.claim == 4))

  // Takeover. Refill after a committed settlement with a dispatched sibling
  // is ambiguous. The sibling's completion still commits without a new start.
  run takeoverTest = begin(20, 1)
    .then(openA(3, 2))
    .then(issueA(0, tkw(2, 0))).then(issueA(1, tkw(3, 1)))
    .then(dispatchA(0, tkw(2, 0))).then(dispatchA(1, tkw(3, 1)))
    .then(settleA(1, tkw(3, 1), true, 3))
    .then(restartA.expect(st.nxt == "Ambiguous" and rightsOf(st) == 0 and st.acq == 1))
    .then(dispatchA(0, tkw(2, 0)).expect(rep == "Rejected" and st.starts.get(0) == 1))
    .then(settleA(0, tkw(2, 0), true, 3).expect(rep == "Applied" and cnt(st, "committed") == 2 and st.nxt == "Issue"))
    .then(restartA.expect(st.nxt == "Issue" and rightsOf(st) == 0))
    .then(issueA(0, tkw(4, 2)).expect(rep == "Applied" and st.used == 4))

  // Budget. The exact budget passes and the join debits the last credit.
  run budgetExactTest = begin(5, 1)
    .then(openA(3, 1).expect(rep == "Applied"))
    .then(job(2, 0, 0, 3)).then(job(3, 1, 0, 3)).then(job(4, 2, 0, 3))
    .then(claimA(jt(5)).expect(rep == "Applied" and st.used == 5 and st.out == [2, 3, 4]))
    .then(claimA(jt(6)).expect(rep == "Rejected" and st.used == 5))

  run budgetShortTest = begin(4, 1)
    .then(openA(3, 1).expect(rep == "Rejected" and st.phase == "idle" and st.used == 1))

  run budgetEmptyTest = begin(2, 1)
    .then(openA(0, 1).expect(rep == "Applied"))
    .then(claimA(jt(2)).expect(rep == "Applied" and st.used == 2))

  run budgetEmptyShortTest = begin(1, 1)
    .then(openA(0, 1).expect(rep == "Rejected" and st.phase == "idle"))

  // Failure with a blocked sibling. No refill, no join, late result discarded.
  run failureDrainTest = begin(20, 1)
    .then(openA(4, 2))
    .then(issueA(0, tkw(2, 0))).then(issueA(1, tkw(3, 1)))
    .then(dispatchA(0, tkw(2, 0))).then(dispatchA(1, tkw(3, 1)))
    .then(settleA(1, tkw(3, 1), false, 0).expect(
      rep == "Applied" and st.phase == "stopped" and st.cause == "failed" and
      st.status.get(1) == "dropped" and cnt(st, "live") == 1 and rightsOf(st) == 0))
    .then(issueA(1, tkw(4, 2)).expect(rep == "Rejected" and st.next == 2 and st.used == 3))
    .then(claimA(jt(4)).expect(rep == "Rejected" and st.out == []))
    .then(settleA(0, tkw(2, 0), true, 3).expect(
      rep == "Applied" and st.status.get(0) == "dropped" and cnt(st, "committed") == 0 and st.bytes == 2))
    .then(restartA.expect(st.nxt == "Stopped" and st.cause == "failed"))

  // Equal-time cancellation. The first cause stays and nothing refills or joins.
  run cancelTieTest = begin(20, 1)
    .then(openA(2, 2))
    .then(issueA(0, tkw(2, 0))).then(dispatchA(0, tkw(2, 0)))
    .then(stopA("cancelled").expect(
      rep == "Applied" and st.cause == "cancelled" and rightsOf(st) == 0 and st.nxt == "Stopped"))
    .then(stopA("timeout").expect(rep == "Rejected" and st.cause == "cancelled"))
    .then(stopA("").expect(rep == "Rejected"))
    .then(issueA(1, tkw(3, 1)).expect(rep == "Rejected" and st.used == 2))
    .then(claimA(jt(3)).expect(rep == "Rejected"))
    .then(settleA(0, tkw(2, 0), true, 3).expect(
      rep == "Applied" and st.status.get(0) == "dropped" and cnt(st, "committed") == 0 and st.bytes == 2))

  // An exact reserved unstarted ticket gets no start after cancel or failure,
  // and a repeated or restarted attempt cannot grant one either.
  run stoppedReservedNoStartTest = begin(20, 1)
    .then(openA(3, 2))
    .then(issueA(0, tkw(2, 0))).then(issueA(1, tkw(3, 1)))
    .then(dispatchA(0, tkw(2, 0)))
    .then(stopA("cancelled").expect(rep == "Applied" and st.phase == "stopped"))
    .then(dispatchA(1, tkw(3, 1)).expect(
      rep == "Rejected" and st.starts.get(1) == 0 and not(st.slots.get(1).started) and
      rightsOf(st) == 0 and st.used == 3))
    .then(dispatchA(1, tkw(3, 1)).expect(rep == "Rejected" and st.starts.get(1) == 0))
    .then(restartA.expect(st.nxt == "Stopped" and rightsOf(st) == 0))
    .then(dispatchA(1, tkw(3, 1)).expect(rep == "Rejected" and st.starts.get(1) == 0))

  run failedReservedNoStartTest = begin(20, 1)
    .then(openA(3, 2))
    .then(issueA(0, tkw(2, 0))).then(issueA(1, tkw(3, 1)))
    .then(dispatchA(0, tkw(2, 0)))
    .then(settleA(0, tkw(2, 0), false, 0).expect(rep == "Applied" and st.cause == "failed"))
    .then(dispatchA(1, tkw(3, 1)).expect(
      rep == "Rejected" and st.starts.get(1) == 0 and rightsOf(st) == 0 and st.used == 3))
    .then(claimA(jt(4)).expect(rep == "Rejected"))
    .then(dispatchA(1, tkw(3, 1)).expect(rep == "Rejected" and st.starts.get(1) == 0))

  // Cancellation after the last success but before the join claim is not a join.
  run cancelFinalRaceTest = begin(20, 1)
    .then(openA(2, 2))
    .then(issueA(0, tkw(2, 0))).then(issueA(1, tkw(3, 1)))
    .then(dispatchA(0, tkw(2, 0))).then(dispatchA(1, tkw(3, 1)))
    .then(settleA(0, tkw(2, 0), true, 3))
    .then(settleA(1, tkw(3, 1), true, 3).expect(cnt(st, "committed") == 2 and st.nxt == "Claim_Join"))
    .then(stopA("cancelled").expect(rep == "Applied" and st.cause == "cancelled"))
    .then(claimA(jt(4)).expect(rep == "Rejected" and not(st.joined) and st.out == []))
    .then(restartA.expect(st.nxt == "Stopped" and not(st.joined)))

  // A stop after the claim keeps the one join, and a second claim is refused.
  run cancelAfterClaimTest = begin(20, 1)
    .then(openA(0, 1))
    .then(claimA(jt(2)).expect(rep == "Applied" and st.joined))
    .then(stopA("cancelled").expect(rep == "Applied" and st.phase == "stopped" and st.joined))
    .then(claimA(jt(3)).expect(rep == "Rejected" and st.used == 2))
    .then(restartA.expect(st.nxt == "Stopped" and st.joined and st.claim == 2))

  run doubleJoinTest = begin(20, 1)
    .then(openA(1, 1))
    .then(job(2, 0, 0, 3))
    .then(claimA(jt(3)).expect(rep == "Applied" and st.out == [2] and st.used == 3))
    .then(claimA(jt(4)).expect(rep == "Rejected" and st.used == 3 and st.joined))
    .then(claimA(jt(3)).expect(rep == "Rejected" and st.used == 3))

  // The escaped join ceiling. Eight items reach it exactly, the ninth is a limit.
  run limitTest = begin(40, 1)
    .then(openA(9, 1).expect(rep == "Applied"))
    .then(job(2, 0, 0, 24578)).then(job(3, 1, 0, 24578)).then(job(4, 2, 0, 24578))
    .then(job(5, 3, 0, 24578)).then(job(6, 4, 0, 24578)).then(job(7, 5, 0, 24578))
    .then(job(8, 6, 0, 24578)).then(job(9, 7, 0, 24578).expect(st.bytes == 196633))
    .then(issueA(0, tkw(10, 8)).expect(rep == "Applied"))
    .then(dispatchA(0, tkw(10, 8)))
    .then(settleA(0, tkw(10, 8), true, 24578).expect(
      rep == "Applied" and st.phase == "stopped" and st.cause == "limit" and
      st.bytes == 196633 and cnt(st, "committed") == 8 and st.status.get(8) == "dropped"))
    .then(claimA(jt(11)).expect(rep == "Rejected" and st.out == []))
}
