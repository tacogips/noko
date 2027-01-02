// Offline worker placement model (docs/migration/noko-worker-placement.md).
//
// Written from the contract, not extracted from placement.odin. Each pure
// function matches one event of the production `step` and returns the next
// state, the decision name, the effect name and the binding the Odin enums
// use. Two slots, two jobs and two attempts per job. The replay adapter
// decodes `inp` and compares every var with the production result.
//
// Commands
//   quint typecheck odin/placement/model.qnt
//   quint run odin/placement/model.qnt --main placement --invariant safe \
//     --seed 0x5eed --max-samples 2000 --max-steps 40
//   quint test odin/placement/model.qnt --main placement --match Test$ --seed 0x5eed
// Each named run below is a deterministic witness. Export its ITF trace with
// `quint test ... --out-itf` and replay it through the production decisions.

module placement {
  type Bd = { idx: int, slot: int, epoch: int, attempt: int, gen: int, deadline: int }
  type Job = { phase: str, b: Bd, charged: int, published: int, code: int, digest: int }
  type State = {
    cancel: bool, epoch: int, nextGen: int, launches: int, charges: int,
    jobs: int -> Job, owner: int -> int
  }
  type Out = { after: State, rep: str, eff: str, bnd: Bd }
  type Input = { op: str, b: Bd, now: int, code: int, digest: int, n: int, epoch: int }

  pure val N = 2
  pure val MAXA = 2
  pure val MAXC = 32
  pure val MAXL = 32
  pure val ATT = 5000
  pure val JOBS = 0.to(N - 1)
  pure val SLOTS = Set(0, 1)
  pure val noBd: Bd = { idx: 0, slot: 0, epoch: 0, attempt: 0, gen: 0, deadline: 0 }
  pure val job0: Job = { phase: "queued", b: noBd, charged: 0, published: 0, code: 0, digest: 0 }
  pure val empty: Input = { op: "init", b: noBd, now: 0, code: 0, digest: 0, n: N, epoch: 1 }

  var st: State
  var prev: State
  var rep: str
  var eff: str
  var bnd: Bd
  var inp: Input

  pure def fresh(e: int): State = {
    cancel: false, epoch: e, nextGen: 0, launches: 0, charges: 0,
    jobs: JOBS.mapBy(i => job0), owner: SLOTS.mapBy(k => -1)
  }

  pure def mk(s: State, r: str, e: str, b: Bd): Out = { after: s, rep: r, eff: e, bnd: b }

  pure def isActive(p: str): bool = p == "reserved" or p == "ready" or p == "charged"

  pure def current(s: State, b: Bd): bool =
    if (b.idx < 0 or b.idx >= N or b.attempt <= 0) false else s.jobs.get(b.idx).b == b

  pure def minOf(xs: Set[int]): int = xs.fold(99, (m, x) => if (x < m) x else m)

  pure def schedule(s: State, now: int): Out = {
    val qs = JOBS.filter(i => s.jobs.get(i).phase == "queued")
    val fs = SLOTS.filter(k => s.owner.get(k) == -1)
    if (s.cancel or qs.size() == 0 or fs.size() == 0) mk(s, "Idle", "None", noBd)
    else {
      val i = minOf(qs)
      val k = minOf(fs)
      val j = s.jobs.get(i)
      if (s.launches >= MAXL or j.b.attempt >= MAXA) mk(s, "Refused_Limit", "None", noBd)
      else {
        val g = s.nextGen + 1
        val b = { idx: i, slot: k, epoch: s.epoch, attempt: j.b.attempt + 1, gen: g, deadline: now + ATT }
        mk({ ...s, nextGen: g, launches: s.launches + 1,
             jobs: s.jobs.set(i, { ...j, phase: "reserved", b: b }), owner: s.owner.set(k, i) },
           "Reserved", "Launch", b)
      }
    }
  }

  pure def ready(s: State, b: Bd): Out =
    if (not(current(s, b))) mk(s, "Fenced", "None", noBd)
    else {
      val j = s.jobs.get(b.idx)
      if (j.phase == "reserved")
        mk({ ...s, jobs: s.jobs.set(b.idx, { ...j, phase: "ready" }) }, "Accepted", "None", b)
      else if (j.phase == "ready" or j.phase == "charged" or j.phase == "done")
        mk(s, "Duplicate", "None", b)
      else mk(s, "Refused_State", "None", b)
    }

  pure def authorize(s: State, b: Bd, now: int): Out =
    if (not(current(s, b))) mk(s, "Fenced", "None", noBd)
    else {
      val j = s.jobs.get(b.idx)
      if (j.phase == "ready")
        (if (s.cancel) mk(s, "Refused_Cancelled", "None", b)
         else if (now >= j.b.deadline) mk(s, "Refused_Late", "None", b)
         else if (s.charges >= MAXC) mk(s, "Refused_Limit", "None", b)
         else mk({ ...s, charges: s.charges + 1,
                   jobs: s.jobs.set(b.idx, { ...j, phase: "charged", charged: j.charged + 1 }) },
                 "Authorized", "Send_Go", b))
      else if (j.phase == "charged" or j.phase == "done") mk(s, "Duplicate", "None", b)
      else mk(s, "Refused_State", "None", b)
    }

  pure def result(s: State, b: Bd, now: int, code: int, digest: int): Out =
    if (not(current(s, b))) mk(s, "Fenced", "None", noBd)
    else {
      val j = s.jobs.get(b.idx)
      if (j.phase == "done")
        (if (j.code == code and j.digest == digest) mk(s, "Duplicate", "Ack", b)
         else mk(s, "Conflict", "None", b))
      else if (j.phase == "charged")
        (if (s.cancel) mk(s, "Rejected_Cancelled", "Send_Stop", b)
         else if (now >= j.b.deadline) mk(s, "Rejected_Late", "None", b)
         else mk({ ...s, jobs: s.jobs.set(b.idx, { ...j, phase: "done", published: 1, code: code, digest: digest }) },
                 "Published", "Ack", b))
      else mk(s, "Refused_State", "None", b)
    }

  pure def lost(s: State, b: Bd): Out =
    if (not(current(s, b))) mk(s, "Fenced", "None", noBd)
    else {
      val j = s.jobs.get(b.idx)
      if (isActive(j.phase))
        mk({ ...s, jobs: s.jobs.set(b.idx, { ...j, phase: "lost" }) }, "Marked_Lost", "Send_Stop", b)
      else mk(s, "Refused_State", "None", b)
    }

  pure def stopped(s: State, b: Bd): Out =
    if (not(current(s, b)) or s.owner.get(b.slot) != b.idx) mk(s, "Fenced", "None", noBd)
    else {
      val j = s.jobs.get(b.idx)
      val freed = { ...s, owner: s.owner.set(b.slot, -1) }
      if (j.phase == "done") mk(freed, "Stop_Freed", "None", b)
      else if (s.cancel)
        mk({ ...freed, jobs: s.jobs.set(b.idx, { ...j, phase: "cancelled" }) }, "Cancelled_Job", "None", b)
      else if (j.b.attempt < MAXA)
        mk({ ...freed, jobs: s.jobs.set(b.idx, { ...j, phase: "queued" }) }, "Retry_Queued", "None", b)
      else
        mk({ ...freed, jobs: s.jobs.set(b.idx, { ...j, phase: "exhausted" }) }, "Exhausted_Job", "None", b)
    }

  pure def cancel(s: State): Out =
    if (s.cancel) mk(s, "Cancel_Repeat", "Send_Stop", noBd)
    else mk({ ...s, cancel: true,
              jobs: JOBS.mapBy(i => if (s.jobs.get(i).phase == "queued") { ...s.jobs.get(i), phase: "cancelled" } else s.jobs.get(i)) },
            "Cancel_Recorded", "Send_Stop", noBd)

  pure def takeover(s: State, e: int): Out =
    if (e <= s.epoch) mk(s, "Invalid", "None", noBd)
    else mk({ ...s, epoch: e,
              jobs: JOBS.mapBy(i => if (isActive(s.jobs.get(i).phase)) { ...s.jobs.get(i), phase: "lost" } else s.jobs.get(i)) },
            "Epoch_Advanced", "Send_Stop", noBd)

  // A binding of job j, exact or altered in one field.
  pure def altered(b: Bd, mode: str): Bd =
    if (mode == "gen") { ...b, gen: b.gen + 1 }
    else if (mode == "epoch") { ...b, epoch: b.epoch + 1 }
    else if (mode == "slot") { ...b, slot: 1 - b.slot }
    else if (mode == "attempt") { ...b, attempt: b.attempt + 1 }
    else if (mode == "deadline") { ...b, deadline: b.deadline + 1 }
    else b

  pure val MODES = Set("exact", "exact", "gen", "epoch", "slot", "attempt", "deadline")
  pure val TIMES = Set(0, 4999, 5000, 5001, 9000)

  action applyA(o: Out, i: Input): bool = all {
    st' = o.after, prev' = st, rep' = o.rep, eff' = o.eff, bnd' = o.bnd, inp' = i,
  }
  action begin(e: int): bool = all {
    st' = fresh(e), prev' = fresh(e), rep' = "Opened", eff' = "None", bnd' = noBd,
    inp' = { ...empty, epoch: e },
  }
  action init = begin(1)

  action scheduleA(now: int): bool = applyA(schedule(st, now), { ...empty, op: "schedule", now: now })
  action readyA(b: Bd): bool = applyA(ready(st, b), { ...empty, op: "ready", b: b })
  action authorizeA(b: Bd, now: int): bool =
    applyA(authorize(st, b, now), { ...empty, op: "authorize", b: b, now: now })
  action resultA(b: Bd, now: int, code: int, digest: int): bool =
    applyA(result(st, b, now, code, digest), { ...empty, op: "result", b: b, now: now, code: code, digest: digest })
  action lostA(b: Bd): bool = applyA(lost(st, b), { ...empty, op: "lost", b: b })
  action stoppedA(b: Bd): bool = applyA(stopped(st, b), { ...empty, op: "stopped", b: b })
  action cancelA: bool = applyA(cancel(st), { ...empty, op: "cancel" })
  action takeoverA(e: int): bool = applyA(takeover(st, e), { ...empty, op: "takeover", epoch: e })

  action step = {
    nondet j = oneOf(JOBS)
    nondet m = oneOf(MODES)
    nondet now = oneOf(TIMES)
    nondet c = oneOf(Set(1, 2))
    nondet d = oneOf(Set(1, 2))
    nondet rare = oneOf(Set(0, 1, 2, 3, 4, 5, 6, 7))
    val b = altered(st.jobs.get(j).b, m)
    val x = st.jobs.get(j).b
    // Exact bindings at time zero walk a job through its normal lifecycle.
    // Cancel and takeover are rare, so random runs reach publish and verified stop.
    any {
      scheduleA(now),
      scheduleA(0),
      readyA(b),
      readyA(x),
      authorizeA(b, now),
      authorizeA(x, 0),
      resultA(b, now, c, d),
      resultA(x, 0, c, d),
      lostA(b),
      stoppedA(b),
      stoppedA(x),
      all { rare == 0, cancelA },
      all { rare == 1, takeoverA(st.epoch + 1) },
      all { rare == 2, takeoverA(st.epoch) },
    }
  }

  // --- invariants, independent of placement.odin ------------------------------

  val uniqueOk = JOBS.forall(i => and {
    st.jobs.get(i).published <= 1,
    (st.jobs.get(i).phase == "done") == (st.jobs.get(i).published == 1),
  })

  val chargeOk = and {
    JOBS.fold(0, (a, i) => a + st.jobs.get(i).charged) == st.charges,
    st.charges <= MAXC,
    JOBS.forall(i => st.jobs.get(i).charged <= st.jobs.get(i).b.attempt),
    JOBS.forall(i => st.jobs.get(i).b.attempt <= MAXA),
    JOBS.fold(0, (a, i) => a + st.jobs.get(i).b.attempt) == st.launches,
  }

  // A slot is reused only after a verified stop. Every job that holds work owns its slot.
  val slotOk = and {
    JOBS.forall(i => (isActive(st.jobs.get(i).phase) or st.jobs.get(i).phase == "lost") implies
      st.owner.get(st.jobs.get(i).b.slot) == i),
    SLOTS.forall(k => if (st.owner.get(k) == -1) true else st.jobs.get(st.owner.get(k)).b.slot == k),
    JOBS.forall(i => st.jobs.get(i).phase == "queued" implies SLOTS.forall(k => st.owner.get(k) != i)),
  }

  val cancelOk = st.cancel implies JOBS.forall(i => st.jobs.get(i).phase != "queued")

  // Across one step. Charges only grow and a terminal row never changes.
  val stepOk = and {
    st.charges >= prev.charges,
    st.launches >= prev.launches,
    st.epoch >= prev.epoch,
    JOBS.forall(i => prev.jobs.get(i).phase == "done" implies and {
      st.jobs.get(i).phase == "done",
      st.jobs.get(i).code == prev.jobs.get(i).code,
      st.jobs.get(i).digest == prev.jobs.get(i).digest,
    }),
    JOBS.forall(i => (prev.jobs.get(i).phase == "cancelled" or prev.jobs.get(i).phase == "exhausted")
      implies st.jobs.get(i).phase == prev.jobs.get(i).phase),
    JOBS.forall(i => st.jobs.get(i).charged >= prev.jobs.get(i).charged),
    // Cancel priority. A published result never follows a recorded cancellation.
    JOBS.forall(i => (prev.cancel and prev.jobs.get(i).phase == "charged") implies st.jobs.get(i).phase != "done"),
    // A rejected event never changes the batch.
    (rep == "Fenced" or rep == "Conflict" or rep == "Duplicate" or rep == "Rejected_Late" or
     rep == "Rejected_Cancelled" or rep == "Refused_State" or rep == "Refused_Late" or
     rep == "Refused_Cancelled" or rep == "Refused_Limit" or rep == "Idle" or rep == "Invalid") implies st == prev,
  }

  val safe = and { uniqueOk, chargeOk, slotOk, cancelOk, stepOk }

  // --- named witnesses --------------------------------------------------------

  // The binding of job j at this point of a run.
  pure def bd(s: State, j: int): Bd = s.jobs.get(j).b

  // Reserve and charge job 0 in slot 0 at time 0.
  action charged0: bool =
    scheduleA(0).expect(rep == "Reserved" and bnd.idx == 0 and bnd.slot == 0 and bnd.gen == 1)
      .then(readyA(bd(st, 0)).expect(rep == "Accepted"))
      .then(authorizeA(bd(st, 0), 1).expect(rep == "Authorized" and eff == "Send_Go" and st.charges == 1))

  // Duplicate assignment and duplicate go charge once and never resend go.
  run dupAssignTest = begin(1)
    .then(charged0)
    .then(readyA(bd(st, 0)).expect(rep == "Duplicate"))
    .then(authorizeA(bd(st, 0), 2).expect(rep == "Duplicate" and eff == "None" and st.charges == 1))
    .then(scheduleA(2).expect(rep == "Reserved" and bnd.idx == 1 and bnd.slot == 1))
    .then(scheduleA(2).expect(rep == "Idle"))

  // A dropped acknowledgement. The same result returns the same receipt, a changed one conflicts.
  run lostAckTest = begin(1)
    .then(charged0)
    .then(resultA(bd(st, 0), 5, 1, 7).expect(rep == "Published" and eff == "Ack"))
    .then(resultA(bd(st, 0), 9000, 1, 7).expect(rep == "Duplicate" and eff == "Ack"))
    .then(resultA(bd(st, 0), 6, 2, 7).expect(rep == "Conflict"))
    .then(resultA(bd(st, 0), 6, 1, 8).expect(rep == "Conflict" and st.jobs.get(0).digest == 7))

  // Cancellation outranks staged success. The charge stands and the slot is held until a stop.
  run cancelRaceTest = begin(1)
    .then(charged0)
    .then(cancelA.expect(rep == "Cancel_Recorded" and eff == "Send_Stop"))
    .then(resultA(bd(st, 0), 5, 1, 7).expect(rep == "Rejected_Cancelled" and st.jobs.get(0).published == 0))
    .then(scheduleA(6).expect(rep == "Idle"))
    .then(stoppedA(bd(st, 0)).expect(rep == "Cancelled_Job" and st.charges == 1))
    .then(cancelA.expect(rep == "Cancel_Repeat"))

  // Queued work is cancelled immediately and active work only after a verified stop.
  run cancelQueuedTest = begin(1)
    .then(scheduleA(0).expect(rep == "Reserved"))
    .then(cancelA.expect(rep == "Cancel_Recorded" and st.jobs.get(1).phase == "cancelled"))
    .then(scheduleA(0).expect(rep == "Idle"))
    .then(lostA(bd(st, 0)).expect(rep == "Marked_Lost"))
    .then(stoppedA(bd(st, 0)).expect(rep == "Cancelled_Job" and st.jobs.get(0).phase == "cancelled"))

  // A killed charged worker. No retry before a verified stop, the charge is kept and the old
  // attempt is fenced after the replacement.
  run killRetryTest = begin(1)
    .then(charged0)
    .then(lostA(bd(st, 0)).expect(rep == "Marked_Lost" and eff == "Send_Stop"))
    .then(resultA(bd(st, 0), 1, 1, 7).expect(rep == "Refused_State"))
    .then(stoppedA({ ...bd(st, 0), gen: 9 }).expect(rep == "Fenced"))
    .then(stoppedA(bd(st, 0)).expect(rep == "Retry_Queued" and st.charges == 1))
    .then(scheduleA(100).expect(rep == "Reserved" and bnd.idx == 0 and bnd.attempt == 2 and bnd.gen == 2))
    .then(readyA(bd(st, 0)).expect(rep == "Accepted"))
    .then(authorizeA(bd(st, 0), 101).expect(rep == "Authorized" and st.charges == 2))
    .then(resultA(bd(st, 0), 102, 1, 7).expect(rep == "Published"))

  // A controller restart before go. The old binding is fenced and its slot is held until the stop.
  run restartBeforeGoTest = begin(1)
    .then(scheduleA(0).expect(rep == "Reserved"))
    .then(readyA(bd(st, 0)).expect(rep == "Accepted"))
    .then(takeoverA(1).expect(rep == "Invalid"))
    .then(takeoverA(2).expect(rep == "Epoch_Advanced" and st.jobs.get(0).phase == "lost"))
    .then(authorizeA(bd(st, 0), 1).expect(rep == "Refused_State" and st.charges == 0))
    .then(scheduleA(2).expect(rep == "Reserved" and bnd.idx == 1 and bnd.slot == 1 and bnd.epoch == 2))
    .then(scheduleA(2).expect(rep == "Idle"))
    .then(stoppedA(bd(st, 0)).expect(rep == "Retry_Queued"))
    .then(scheduleA(3).expect(rep == "Reserved" and bnd.idx == 0 and bnd.slot == 0 and bnd.epoch == 2 and bnd.attempt == 2))

  // A restart after the commit but before the acknowledgement. The receipt stands and replays.
  run restartAfterCommitTest = begin(1)
    .then(charged0)
    .then(resultA(bd(st, 0), 5, 1, 7).expect(rep == "Published"))
    .then(takeoverA(2).expect(rep == "Epoch_Advanced" and st.jobs.get(0).phase == "done"))
    .then(resultA(bd(st, 0), 9000, 1, 7).expect(rep == "Duplicate" and eff == "Ack"))
    .then(stoppedA(bd(st, 0)).expect(rep == "Stop_Freed"))
    .then(stoppedA(bd(st, 0)).expect(rep == "Fenced"))

  // The old slot lock stays held across takeover. Nothing is reassigned until the stop is verified.
  run slotHeldTest = begin(1)
    .then(charged0)
    .then(takeoverA(2).expect(rep == "Epoch_Advanced" and st.jobs.get(0).phase == "lost"))
    .then(scheduleA(10).expect(rep == "Reserved" and bnd.idx == 1 and bnd.slot == 1))
    .then(lostA(bd(st, 1)).expect(rep == "Marked_Lost"))
    .then(stoppedA(bd(st, 1)).expect(rep == "Retry_Queued"))
    .then(scheduleA(11).expect(rep == "Reserved" and bnd.idx == 1 and bnd.slot == 1 and bnd.attempt == 2))
    .then(stoppedA(bd(st, 0)).expect(rep == "Retry_Queued"))

  // Exact expiry. A result at the deadline is late and one a millisecond earlier publishes.
  run expiryTest = begin(1)
    .then(charged0)
    .then(scheduleA(0).expect(rep == "Reserved"))
    .then(readyA(bd(st, 1)).expect(rep == "Accepted"))
    .then(authorizeA(bd(st, 1), 4999).expect(rep == "Authorized"))
    .then(resultA(bd(st, 0), 5000, 1, 7).expect(rep == "Rejected_Late" and eff == "None"))
    .then(resultA(bd(st, 1), 4999, 1, 8).expect(rep == "Published"))
    .then(lostA(bd(st, 0)).expect(rep == "Marked_Lost"))

  // A late authorization is refused and never charged.
  run lateGoTest = begin(1)
    .then(scheduleA(0))
    .then(readyA(bd(st, 0)))
    .then(authorizeA(bd(st, 0), 5000).expect(rep == "Refused_Late" and st.charges == 0))

  // Retry exhaustion. Two charged losses end the job and keep both charges.
  run exhaustTest = begin(1)
    .then(charged0)
    .then(lostA(bd(st, 0)))
    .then(stoppedA(bd(st, 0)).expect(rep == "Retry_Queued"))
    .then(scheduleA(20).expect(rep == "Reserved" and bnd.attempt == 2))
    .then(readyA(bd(st, 0)))
    .then(authorizeA(bd(st, 0), 21).expect(rep == "Authorized" and st.charges == 2))
    .then(lostA(bd(st, 0)))
    .then(stoppedA(bd(st, 0)).expect(rep == "Exhausted_Job" and st.jobs.get(0).phase == "exhausted" and st.charges == 2))
    .then(scheduleA(30).expect(rep == "Reserved" and bnd.idx == 1))

  // Stale generation, epoch, slot and attempt, each fenced with no change.
  run staleTest = begin(1)
    .then(charged0)
    .then(readyA(altered(bd(st, 0), "gen")).expect(rep == "Fenced"))
    .then(authorizeA(altered(bd(st, 0), "epoch"), 2).expect(rep == "Fenced"))
    .then(resultA(altered(bd(st, 0), "slot"), 2, 1, 7).expect(rep == "Fenced"))
    .then(resultA(altered(bd(st, 0), "attempt"), 2, 1, 7).expect(rep == "Fenced"))
    .then(lostA(altered(bd(st, 0), "deadline")).expect(rep == "Fenced"))
    .then(stoppedA(altered(bd(st, 0), "gen")).expect(rep == "Fenced"))
    .then(resultA(bd(st, 0), 2, 1, 7).expect(rep == "Published"))

  // Receipts join in input order whatever the reply order.
  run replyOrderTest = begin(1)
    .then(charged0)
    .then(scheduleA(0).expect(rep == "Reserved" and bnd.idx == 1))
    .then(readyA(bd(st, 1)))
    .then(authorizeA(bd(st, 1), 1))
    .then(resultA(bd(st, 1), 2, 1, 8).expect(rep == "Published" and st.jobs.get(0).phase == "charged"))
    .then(resultA(bd(st, 0), 3, 1, 7).expect(rep == "Published"))
    .then(stoppedA(bd(st, 1)).expect(rep == "Stop_Freed"))
    .then(stoppedA(bd(st, 0)).expect(rep == "Stop_Freed" and st.owner.get(0) == -1 and st.owner.get(1) == -1))
}
