// Sliding fanout window model (docs/migration/noko-fanout-window.md).
//
// Written from the contract, not extracted from window.odin. Each pure
// function matches one public decision (window_open, window_issue,
// window_start, window_stop, window_start_refused, window_settle,
// window_claim_join, window_close) and returns the next state and the reply
// name the Odin enum uses. The replay adapter decodes `inp` and compares
// every var with the production result.
//
// The model bound MAXN is 9 so exploration stays small and the 196633 byte
// ceiling is still reachable (2 + 8 * 24578 + 7). The 254 item bound and the
// general inductive claims live in proofs/Window.lean.
//
// Commands
//   quint typecheck odin/flowrun/window.qnt
//   quint run odin/flowrun/window.qnt --main window --invariant safe \
//     --seed 0x5eed --max-samples 2000 --max-steps 40
//   quint test odin/flowrun/window.qnt --main window --seed 0x5eed
// Each named run below is a deterministic witness. Export its ITF trace with
// `quint test ... --out-dir` and replay it through the production decisions.

module window {
  type Tk = { runId: int, wave: int, step: int, serial: int, item: int }
  type Slot = { busy: bool, started: bool, tk: Tk }
  type State = {
    phase: str, cause: str, runId: int, wave: int, worker: int, joinStep: int,
    n: int, c: int, next: int, reserve: int, spent: int, base: int, used: int,
    limit: int, bytes: int, joined: bool, joins: int, joinSerial: int,
    slots: int -> Slot, status: int -> str, results: int -> int, commits: int -> int,
    out: List[int], stopNext: int, stopDone: int, stopUsed: int, stopJoins: int,
    lastRel: Tk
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
  pure val noSlot: Slot = { busy: false, started: false, tk: noTk }
  pure val empty: Input = {
    op: "init", slot: 0, tk: noTk, ok: false, escaped: 0, cause: "",
    n: 0, c: 0, limit: 0, used: 0
  }

  var st: State
  var rep: str
  var inp: Input

  pure def fresh(l: int, u: int): State = {
    phase: "idle", cause: "", runId: RUN, wave: 0, worker: WORKER, joinStep: JOIN,
    n: 0, c: 1, next: 0, reserve: 0, spent: 0, base: u, used: u, limit: l,
    bytes: 0, joined: false, joins: 0, joinSerial: 0,
    slots: SLOTS.mapBy(i => noSlot), status: KEYS.mapBy(k => "pending"),
    results: KEYS.mapBy(k => 0), commits: KEYS.mapBy(k => 0), out: [],
    stopNext: 0, stopDone: 0, stopUsed: 0, stopJoins: 0, lastRel: noTk
  }

  pure def lim(s: State): int = if (s.limit < BUDGET) s.limit else BUDGET
  pure def count(s: State, v: str): int = KEYS.filter(k => s.status.get(k) == v).size()
  pure def busyCount(s: State): int = SLOTS.filter(i => s.slots.get(i).busy).size()
  pure def active(s: State): bool = s.phase == "running" or s.phase == "stopped"
  pure def sameTk(a: Tk, b: Tk): bool =
    a.runId == b.runId and a.wave == b.wave and a.step == b.step and a.serial == b.serial and a.item == b.item
  pure def tkw(w: int, serial: int, itemIdx: int): Tk =
    { runId: RUN, wave: w, step: WORKER, serial: serial, item: itemIdx }

  // An ordinary source step between waves debits one credit.
  pure def sourceW(s: State): Out =
    if ((s.phase == "idle" or s.phase == "closed") and s.used < lim(s))
      { after: { ...s, used: s.used + 1 }, reply: "Source" }
    else { after: s, reply: "No_Source" }

  // window_open, called after the source step succeeded.
  pure def openW(s: State, nn: int, cc: int): Out =
    if (s.phase == "running" or s.phase == "stopped" or s.used == 0 or nn > MAXN or cc < 1 or cc > 2)
      { after: s, reply: "Invalid" }
    else if (s.used > lim(s) or nn + 1 > lim(s) - s.used)
      { after: s, reply: "Step_Limit" }
    else {
      after: {
        ...s, phase: "running", cause: "", wave: s.used, n: nn, c: cc, next: 0,
        reserve: nn + 1, spent: 0, base: s.used, bytes: 2, joined: false, joins: 0,
        joinSerial: 0, slots: SLOTS.mapBy(i => noSlot), status: KEYS.mapBy(k => "pending"),
        results: KEYS.mapBy(k => 0), commits: KEYS.mapBy(k => 0), out: [],
        stopNext: 0, stopDone: 0, stopUsed: 0, stopJoins: 0
      },
      reply: "Opened"
    }

  pure def freeSlot(s: State): int = if (s.slots.get(0).busy) 1 else 0

  pure def issued(s: State, i: int): Out = {
    after: {
      ...s, used: s.used + 1, spent: s.spent + 1, next: s.next + 1,
      slots: s.slots.set(i, {
        busy: true, started: false,
        tk: { runId: s.runId, wave: s.wave, step: s.worker, serial: s.used + 1, item: s.next }
      }),
      status: s.status.set(s.next, "live")
    },
    reply: "Issued"
  }

  // window_issue
  pure def issueW(s: State): Out =
    if (s.phase == "idle" or s.phase == "closed") { after: s, reply: "Not_Running" }
    else if (s.phase == "stopped") { after: s, reply: "Stopped" }
    else if (s.next >= s.n) { after: s, reply: "Exhausted" }
    else if (count(s, "live") >= s.c) { after: s, reply: "Full" }
    else if (s.spent >= s.reserve or s.used >= lim(s)) { after: s, reply: "No_Credit" }
    else issued(s, freeSlot(s))

  // window_start consumes start authority once.
  pure def startW(s: State, i: int, tk: Tk): Out =
    if (not(s.slots.get(i).busy) or not(sameTk(s.slots.get(i).tk, tk)))
      { after: s, reply: "Unknown" }
    else if (s.slots.get(i).started) { after: s, reply: "Duplicate" }
    else {
      after: { ...s, slots: s.slots.set(i, { ...s.slots.get(i), started: true }) },
      reply: "Authorized"
    }

  // window_stop, the first terminal claim wins.
  pure def stopS(s: State, cause: str): State =
    if (s.phase == "running" and cause != "")
      {
        ...s, phase: "stopped", cause: cause, stopNext: s.next,
        stopDone: count(s, "committed"), stopUsed: s.used, stopJoins: s.joins
      }
    else s

  pure def release(s: State, i: int, v: str): State = {
    ...s, slots: s.slots.set(i, noSlot),
    status: s.status.set(s.slots.get(i).tk.item, v), lastRel: s.slots.get(i).tk
  }

  // window_start_refused
  pure def refusedW(s: State, i: int, tk: Tk, cause: str): Out =
    if (not(s.slots.get(i).busy) or not(sameTk(s.slots.get(i).tk, tk)))
      { after: s, reply: "Unknown" }
    else { after: release(stopS(s, cause), i, "dropped"), reply: "Refused" }

  pure def accepts(s: State, i: int, tk: Tk): bool =
    active(s) and s.slots.get(i).busy and s.slots.get(i).started and
    sameTk(s.slots.get(i).tk, tk) and tk.runId == s.runId and tk.wave == s.wave and
    tk.step == s.worker and tk.item < s.n

  pure def addBytes(s: State, esc: int): int = esc + (if (count(s, "committed") > 0) 1 else 0)

  pure def commitS(s: State, i: int, tk: Tk, esc: int): State = {
    ...release(s, i, "committed"),
    results: s.results.set(tk.item, tk.serial),
    commits: s.commits.set(tk.item, s.commits.get(tk.item) + 1),
    bytes: s.bytes + addBytes(s, esc)
  }

  // window_settle
  pure def settleW(s: State, i: int, tk: Tk, ok: bool, esc: int): Out =
    if (not(accepts(s, i, tk))) { after: s, reply: "Ignored" }
    else if (s.phase == "stopped") { after: release(s, i, "dropped"), reply: "Drained" }
    else if (not(ok)) { after: release(stopS(s, "failed"), i, "dropped"), reply: "Failed" }
    else if (addBytes(s, esc) > CEIL - s.bytes)
      { after: release(stopS(s, "limit"), i, "dropped"), reply: "Limit" }
    else if (s.status.get(tk.item) == "committed") { after: s, reply: "Ignored" }
    else { after: commitS(s, i, tk, esc), reply: "Committed" }

  pure def ready(s: State): bool =
    s.phase == "running" and not(s.joined) and count(s, "committed") == s.n and count(s, "live") == 0

  // window_claim_join. The array is published only here, in input order.
  pure def claimW(s: State): Out =
    if (not(ready(s))) { after: s, reply: "Not_Ready" }
    else if (s.spent >= s.reserve or s.used >= lim(s)) { after: s, reply: "No_Credit" }
    else {
      after: {
        ...s, used: s.used + 1, spent: s.spent + 1, joined: true, joins: s.joins + 1,
        joinSerial: s.used + 1,
        out: range(0, s.n).foldl([], (acc, k) => acc.append(s.results.get(k)))
      },
      reply: "Claimed"
    }

  // window_close
  pure def closeW(s: State): Out =
    if ((s.phase == "running" and s.joined) or (s.phase == "stopped" and count(s, "live") == 0))
      {
        after: {
          ...s, phase: "closed", slots: SLOTS.mapBy(i => noSlot),
          status: KEYS.mapBy(k => "pending")
        },
        reply: "Closed"
      }
    else { after: s, reply: "Busy" }

  // Ticket inputs are the live ticket with one wrong field, or a released one.
  pure def perturb(b: Tk, mode: str, rel: Tk): Tk =
    if (mode == "run") { ...b, runId: b.runId + 1 }
    else if (mode == "wave") { ...b, wave: b.wave + 1 }
    else if (mode == "step") { ...b, step: b.step + 1 }
    else if (mode == "serial") { ...b, serial: b.serial + 1 }
    else if (mode == "item") { ...b, item: b.item + 1 }
    else if (mode == "released") rel
    else b

  pure val MODES = Set("exact", "same", "again", "run", "wave", "step", "serial", "item", "released")

  action begin(l: int, u: int): bool = all {
    st' = fresh(l, u), rep' = "", inp' = { ...empty, limit: l, used: u },
  }
  action init = {
    nondet l = oneOf(0.to(12))
    nondet u = oneOf(Set(1, 2, 3))
    begin(l, u)
  }
  action sourceA: bool = all {
    st' = sourceW(st).after, rep' = sourceW(st).reply, inp' = { ...empty, op: "source" },
  }
  action openA(nn: int, cc: int): bool = all {
    st' = openW(st, nn, cc).after, rep' = openW(st, nn, cc).reply,
    inp' = { ...empty, op: "open", n: nn, c: cc },
  }
  action issueA: bool = all {
    st' = issueW(st).after, rep' = issueW(st).reply, inp' = { ...empty, op: "issue" },
  }
  action startA(i: int, tk: Tk): bool = all {
    st' = startW(st, i, tk).after, rep' = startW(st, i, tk).reply,
    inp' = { ...empty, op: "start", slot: i, tk: tk },
  }
  action stopA(cause: str): bool = all {
    st' = stopS(st, cause),
    rep' = if (st.phase == "running" and cause != "") "Stopped" else "Noop",
    inp' = { ...empty, op: "stop", cause: cause },
  }
  action refuseA(i: int, tk: Tk, cause: str): bool = all {
    st' = refusedW(st, i, tk, cause).after, rep' = refusedW(st, i, tk, cause).reply,
    inp' = { ...empty, op: "refuse", slot: i, tk: tk, cause: cause },
  }
  action settleA(i: int, tk: Tk, ok: bool, esc: int): bool = all {
    st' = settleW(st, i, tk, ok, esc).after, rep' = settleW(st, i, tk, ok, esc).reply,
    inp' = { ...empty, op: "settle", slot: i, tk: tk, ok: ok, escaped: esc },
  }
  action claimA: bool = all {
    st' = claimW(st).after, rep' = claimW(st).reply, inp' = { ...empty, op: "claim" },
  }
  action closeA: bool = all {
    st' = closeW(st).after, rep' = closeW(st).reply, inp' = { ...empty, op: "close" },
  }

  action step = any {
    {
      nondet nn = oneOf(0.to(MAXN))
      nondet cc = oneOf(Set(1, 2))
      openA(nn, cc)
    },
    sourceA,
    issueA,
    {
      nondet i = oneOf(SLOTS)
      nondet j = oneOf(SLOTS)
      nondet m = oneOf(MODES)
      startA(i, perturb(st.slots.get(j).tk, m, st.lastRel))
    },
    {
      nondet i = oneOf(SLOTS)
      nondet j = oneOf(SLOTS)
      nondet m = oneOf(MODES)
      nondet ok = oneOf(Set(true, false))
      nondet esc = oneOf(Set(3, 24578))
      settleA(i, perturb(st.slots.get(j).tk, m, st.lastRel), ok, esc)
    },
    {
      // The same two actions with the slot's own live ticket, so random runs
      // reach an authorized start and a committed settle before a stop.
      nondet i = oneOf(SLOTS)
      startA(i, st.slots.get(i).tk)
    },
    {
      nondet i = oneOf(SLOTS)
      nondet ok = oneOf(Set(true, false))
      nondet esc = oneOf(Set(3, 24578))
      settleA(i, st.slots.get(i).tk, ok, esc)
    },
    {
      nondet cause = oneOf(Set("cancelled", "timeout", "oom", ""))
      stopA(cause)
    },
    {
      nondet i = oneOf(SLOTS)
      nondet cause = oneOf(Set("oom", "cancelled"))
      refuseA(i, st.slots.get(i).tk, cause)
    },
    claimA,
    closeA,
  }

  // Invariants, independent of window.odin.
  val partitionOk = active(st) implies and {
    st.next <= st.n,
    st.n <= MAXN,
    KEYS.forall(k => (k < st.next) == (st.status.get(k) != "pending")),
    count(st, "committed") + count(st, "live") + count(st, "dropped") == st.next,
    (st.phase == "running") implies (count(st, "dropped") == 0),
  }

  val capacityOk = active(st) implies and {
    count(st, "live") <= st.c,
    st.c <= 2,
    busyCount(st) == count(st, "live"),
    SLOTS.forall(i => st.slots.get(i).busy implies and {
      i < st.c,
      st.slots.get(i).tk.item < st.next,
      st.status.get(st.slots.get(i).tk.item) == "live",
    }),
    SLOTS.forall(i => SLOTS.forall(j =>
      (i != j and st.slots.get(i).busy and st.slots.get(j).busy)
        implies (st.slots.get(i).tk.item != st.slots.get(j).tk.item))),
  }

  val identityOk = active(st) implies SLOTS.forall(i => st.slots.get(i).busy implies and {
    st.slots.get(i).tk.runId == st.runId,
    st.slots.get(i).tk.wave == st.wave,
    st.slots.get(i).tk.step == st.worker,
    st.slots.get(i).tk.serial > st.base,
    st.slots.get(i).tk.serial <= st.used,
  })

  val creditOk = active(st) implies and {
    st.spent <= st.reserve,
    st.used == st.base + st.spent,
    st.spent == st.next + st.joins,
    st.base + st.reserve <= lim(st),
    st.joins <= 1,
    (st.joins == 1) == st.joined,
  }

  val joinOk = active(st) implies and {
    KEYS.forall(k => st.commits.get(k) <= 1),
    KEYS.forall(k => (st.status.get(k) == "committed") == (st.commits.get(k) == 1)),
    st.joined implies and {
      count(st, "committed") == st.n,
      count(st, "live") == 0,
      st.out.length() == st.n,
      KEYS.forall(k => k < st.n implies (k < st.out.length() and st.out.nth(k) == st.results.get(k))),
      KEYS.forall(k => k < st.n implies (st.commits.get(k) == 1)),
    },
    (not(st.joined)) implies (st.out == []),
  }

  val stoppedOk = and {
    (st.phase == "stopped") implies and {
      st.cause != "",
      st.next == st.stopNext,
      st.used == st.stopUsed,
      st.joins == st.stopJoins,
      count(st, "committed") == st.stopDone,
      (not(st.joined)) implies (st.out == []),
    },
    (st.phase == "running") implies (st.cause == ""),
  }

  val safe = and {
    partitionOk, capacityOk, identityOk, creditOk, joinOk, stoppedOk,
  }

  // --- named witnesses --------------------------------------------------------

  action job(w: int, serial: int, itemIdx: int, slot: int, esc: int): bool =
    issueA.expect(rep == "Issued" and st.slots.get(slot).tk == tkw(w, serial, itemIdx))
      .then(startA(slot, tkw(w, serial, itemIdx)).expect(rep == "Authorized"))
      .then(settleA(slot, tkw(w, serial, itemIdx), true, esc).expect(rep == "Committed"))

  // Empty wave. No worker issue and the join is counted.
  run emptyJoinTest = begin(8, 1)
    .then(openA(0, 1).expect(rep == "Opened" and st.n == 0 and st.reserve == 1))
    .then(issueA.expect(rep == "Exhausted" and st.used == 1))
    .then(claimA.expect(rep == "Claimed" and st.out == [] and st.used == 2 and st.joined))
    .then(closeA.expect(rep == "Closed"))

  // Refill. Item 0 stays blocked while 2 and 3 start. The join keeps input order.
  run refillTest = begin(20, 1)
    .then(openA(4, 2).expect(rep == "Opened" and st.wave == 1 and st.reserve == 5))
    .then(issueA.expect(rep == "Issued" and st.next == 1 and st.slots.get(0).tk == tkw(1, 2, 0)))
    .then(issueA.expect(rep == "Issued" and st.next == 2 and st.slots.get(1).tk == tkw(1, 3, 1)))
    .then(issueA.expect(rep == "Full" and st.used == 3))
    .then(startA(0, tkw(1, 2, 0)).expect(rep == "Authorized"))
    .then(startA(1, tkw(1, 3, 1)).expect(rep == "Authorized"))
    .then(settleA(1, tkw(1, 3, 1), true, 3).expect(rep == "Committed" and count(st, "live") == 1))
    .then(issueA.expect(rep == "Issued" and st.next == 3 and st.slots.get(1).tk == tkw(1, 4, 2) and st.status.get(0) == "live"))
    .then(startA(1, tkw(1, 4, 2)).expect(rep == "Authorized"))
    .then(settleA(1, tkw(1, 4, 2), true, 3).expect(rep == "Committed"))
    .then(issueA.expect(rep == "Issued" and st.next == 4 and st.slots.get(1).tk == tkw(1, 5, 3)))
    .then(startA(1, tkw(1, 5, 3)).expect(rep == "Authorized"))
    .then(settleA(1, tkw(1, 5, 3), true, 3).expect(rep == "Committed" and count(st, "committed") == 3))
    .then(issueA.expect(rep == "Exhausted"))
    .then(claimA.expect(rep == "Not_Ready" and st.used == 5))
    .then(settleA(0, tkw(1, 2, 0), true, 3).expect(rep == "Committed" and count(st, "committed") == 4))
    .then(claimA.expect(rep == "Claimed" and st.out == [2, 3, 4, 5] and st.used == 6 and st.joins == 1))
    .then(closeA.expect(rep == "Closed" and st.phase == "closed"))

  // Reverse completion order gives the same ordered bytes.
  run completionOrderTest = begin(20, 1)
    .then(openA(2, 2))
    .then(issueA).then(issueA)
    .then(startA(0, tkw(1, 2, 0))).then(startA(1, tkw(1, 3, 1)))
    .then(settleA(1, tkw(1, 3, 1), true, 3).expect(rep == "Committed"))
    .then(settleA(0, tkw(1, 2, 0), true, 3).expect(rep == "Committed"))
    .then(claimA.expect(rep == "Claimed" and st.out == [2, 3]))

  // Capacity one is serial.
  run capacityOneTest = begin(20, 1)
    .then(openA(3, 1).expect(rep == "Opened"))
    .then(issueA.expect(rep == "Issued"))
    .then(issueA.expect(rep == "Full" and st.next == 1))
    .then(startA(0, tkw(1, 2, 0)))
    .then(settleA(0, tkw(1, 2, 0), true, 3).expect(rep == "Committed"))
    .then(issueA.expect(rep == "Issued" and st.slots.get(0).tk == tkw(1, 3, 1)))

  // Stale, forged, repeated, unstarted and reused receipts change nothing.
  run staleTest = begin(20, 1)
    .then(openA(3, 2))
    .then(issueA).then(issueA)
    .then(settleA(0, tkw(1, 2, 0), true, 3).expect(rep == "Ignored" and count(st, "live") == 2))
    .then(startA(0, tkw(1, 2, 0)).expect(rep == "Authorized"))
    .then(startA(0, tkw(1, 2, 0)).expect(rep == "Duplicate"))
    .then(startA(1, tkw(1, 3, 1)).expect(rep == "Authorized"))
    .then(startA(0, tkw(1, 3, 1)).expect(rep == "Unknown"))
    .then(settleA(1, tkw(1, 2, 0), true, 3).expect(rep == "Ignored"))
    .then(settleA(0, tkw(1, 3, 1), true, 3).expect(rep == "Ignored"))
    .then(settleA(0, { ...tkw(1, 2, 0), runId: RUN + 1 }, true, 3).expect(rep == "Ignored"))
    .then(settleA(0, tkw(2, 2, 0), true, 3).expect(rep == "Ignored"))
    .then(settleA(0, { ...tkw(1, 2, 0), step: WORKER + 1 }, true, 3).expect(rep == "Ignored"))
    .then(settleA(0, tkw(1, 3, 0), true, 3).expect(rep == "Ignored"))
    .then(settleA(0, tkw(1, 2, 1), true, 3).expect(rep == "Ignored"))
    .then(settleA(0, tkw(1, 2, 0), true, 3).expect(rep == "Committed" and st.bytes == 5))
    .then(settleA(0, tkw(1, 2, 0), true, 3).expect(rep == "Ignored" and st.bytes == 5))
    .then(issueA.expect(rep == "Issued" and st.slots.get(0).tk == tkw(1, 4, 2)))
    .then(startA(0, tkw(1, 4, 2)).expect(rep == "Authorized"))
    .then(settleA(0, tkw(1, 2, 0), true, 3).expect(rep == "Ignored" and count(st, "committed") == 1))

  // A ticket of a closed wave never settles in the next wave.
  run priorWaveTest = begin(30, 1)
    .then(openA(1, 1).expect(rep == "Opened"))
    .then(job(1, 2, 0, 0, 3))
    .then(claimA.expect(rep == "Claimed" and st.used == 3))
    .then(closeA.expect(rep == "Closed"))
    .then(sourceA.expect(rep == "Source" and st.used == 4))
    .then(openA(2, 2).expect(rep == "Opened" and st.wave == 4))
    .then(issueA.expect(rep == "Issued" and st.slots.get(0).tk == tkw(4, 5, 0)))
    .then(startA(0, tkw(4, 5, 0)))
    .then(settleA(0, tkw(1, 2, 0), true, 3).expect(rep == "Ignored" and count(st, "committed") == 0))
    .then(settleA(0, tkw(4, 5, 0), true, 3).expect(rep == "Committed"))

  // Budget. The exact budget passes and the join debits the last credit.
  run budgetExactTest = begin(5, 1)
    .then(openA(3, 1).expect(rep == "Opened" and st.reserve == 4))
    .then(job(1, 2, 0, 0, 3))
    .then(job(1, 3, 1, 0, 3))
    .then(job(1, 4, 2, 0, 3))
    .then(claimA.expect(rep == "Claimed" and st.used == 5 and st.out == [2, 3, 4]))
    .then(claimA.expect(rep == "Not_Ready" and st.used == 5 and st.joins == 1))

  // One credit short fails at entry with no state change.
  run budgetShortTest = begin(4, 1)
    .then(openA(3, 1).expect(rep == "Step_Limit" and st.phase == "idle" and st.used == 1))

  run budgetEmptyTest = begin(2, 1)
    .then(openA(0, 1).expect(rep == "Opened"))
    .then(claimA.expect(rep == "Claimed" and st.used == 2))

  run budgetEmptyShortTest = begin(1, 1)
    .then(openA(0, 1).expect(rep == "Step_Limit" and st.phase == "idle"))

  // Failure with a blocked sibling. No refill, no join, late result discarded.
  run failureDrainTest = begin(20, 1)
    .then(openA(4, 2))
    .then(issueA).then(issueA)
    .then(startA(0, tkw(1, 2, 0))).then(startA(1, tkw(1, 3, 1)))
    .then(settleA(1, tkw(1, 3, 1), false, 0).expect(
      rep == "Failed" and st.phase == "stopped" and st.cause == "failed" and
      st.status.get(1) == "dropped" and count(st, "live") == 1))
    .then(issueA.expect(rep == "Stopped" and st.next == 2 and st.used == 3))
    .then(claimA.expect(rep == "Not_Ready" and st.out == []))
    .then(closeA.expect(rep == "Busy" and st.phase == "stopped"))
    .then(settleA(0, tkw(1, 2, 0), true, 3).expect(
      rep == "Drained" and st.status.get(0) == "dropped" and count(st, "committed") == 0 and st.bytes == 2))
    .then(closeA.expect(rep == "Closed"))

  // Cancellation after the last success but before the join claim is not a join.
  run cancelFinalRaceTest = begin(20, 1)
    .then(openA(2, 2))
    .then(issueA).then(issueA)
    .then(startA(0, tkw(1, 2, 0))).then(startA(1, tkw(1, 3, 1)))
    .then(settleA(0, tkw(1, 2, 0), true, 3))
    .then(settleA(1, tkw(1, 3, 1), true, 3).expect(count(st, "committed") == 2))
    .then(stopA("cancelled").expect(rep == "Stopped" and st.cause == "cancelled"))
    .then(stopA("timeout").expect(rep == "Noop" and st.cause == "cancelled"))
    .then(claimA.expect(rep == "Not_Ready" and st.out == [] and st.joins == 0))
    .then(closeA.expect(rep == "Closed"))

  // A stop after the claim keeps the one join.
  run cancelAfterClaimTest = begin(20, 1)
    .then(openA(0, 1))
    .then(claimA.expect(rep == "Claimed"))
    .then(stopA("cancelled").expect(rep == "Stopped"))
    .then(claimA.expect(rep == "Not_Ready" and st.joins == 1))
    .then(closeA.expect(rep == "Closed"))

  // A refused start stops the wave and leaves no phantom join.
  run refusedStartTest = begin(20, 1)
    .then(openA(2, 2))
    .then(issueA.expect(rep == "Issued"))
    .then(refuseA(0, tkw(1, 2, 0), "oom").expect(
      rep == "Refused" and st.phase == "stopped" and st.cause == "oom" and count(st, "live") == 0))
    .then(claimA.expect(rep == "Not_Ready" and st.joins == 0))
    .then(issueA.expect(rep == "Stopped" and st.next == 1))
    .then(closeA.expect(rep == "Closed"))

  // The escaped join ceiling. Eight items reach it exactly, the ninth is a limit.
  run limitTest = begin(40, 1)
    .then(openA(9, 1).expect(rep == "Opened" and st.reserve == 10))
    .then(job(1, 2, 0, 0, 24578))
    .then(job(1, 3, 1, 0, 24578))
    .then(job(1, 4, 2, 0, 24578))
    .then(job(1, 5, 3, 0, 24578))
    .then(job(1, 6, 4, 0, 24578))
    .then(job(1, 7, 5, 0, 24578))
    .then(job(1, 8, 6, 0, 24578))
    .then(job(1, 9, 7, 0, 24578).expect(st.bytes == 196633))
    .then(issueA.expect(rep == "Issued" and st.slots.get(0).tk == tkw(1, 10, 8)))
    .then(startA(0, tkw(1, 10, 8)))
    .then(settleA(0, tkw(1, 10, 8), true, 24578).expect(
      rep == "Limit" and st.phase == "stopped" and st.cause == "limit" and st.bytes == 196633))
    .then(claimA.expect(rep == "Not_Ready" and st.out == []))
}
