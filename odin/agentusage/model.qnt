// Quint model of the agentusage single-writer ledger (design.md §2).
// Two slots, two owners (claude/codex) plus mutated keys, additive fields
// [input,output,cached,total,reasoning,costNano] and gauges
// [contextUsed,contextWindow]; -1 means absent, 0 is an explicit zero.
// Bound: at most ~3 observations per slot in directed runs (seq <= 4).
// The production sequence cap (2^24), USD binary64 conversion and
// rendering are native-test obligations, not modeled here; every sample
// preset is valid canonical usage. Last-event samples are stored as
// preset indices (sampleAdd/sampleGauge reconstruct them) and the
// refusal-stuttering ghost is a bounded slot fingerprint (prevChk), so
// 1000x60 simulated traces stay within the JS simulator heap.
// Owner codes (mirrored exactly by replay/main.odin):
//   0 invalid provider, 1 claude/gen1, 2 codex/gen1, 3 claude/gen2,
//   4 claude+codex transport (bad pair), 5 codex wave1/item1/step3/route9
module agentusage {
  type Last = { present: bool, fin: bool, seq: int, epoch: int, kind: str,
    disp: str, mode: str, sample: int }
  type Slot = { phase: str, kOwner: int, kRun: int, kSerial: int,
    epoch: int, seq: int, curAdd: List[int], bankSum: List[int],
    bankKnown: List[int], curGauge: List[int], disp: str, last: Last }
  type Sum = { pending: int, sealed: int, inSum: int, inKnown: int,
    inTotal: int, costSum: int, costKnown: int, costTotal: int }
  type St = { initialized: bool, runId: int, slots: List[Slot], sum: Sum }
  type Inp = { op: str, runId: int, keyRun: int, serial: int, owner: int,
    seq: int, epoch: int, kind: str, disp: str, mode: str, sample: int }
  type Res = { st: St, status: str }

  var inp: Inp
  var st: St
  var status: str
  var prevChk: int
  var histOwners: List[int]
  var acceptedEvents: List[Inp]
  var prevSlots: List[Slot]
  type FieldRef = { sum: int, known: int, total: int, fullRows: int, classification: str }
  type SummaryRef = { pending: int, sealed: int, dispositions: List[int], fields: List[FieldRef] }
  type Reference = { slots: List[Slot], rows: List[Slot], allSummary: SummaryRef, claudeSummary: SummaryRef, codexSummary: SummaryRef }
  var reference: Reference

  pure val emptyAdd: List[int] = List(-1, -1, -1, -1, -1, -1)
  pure val emptyGauge: List[int] = List(-1, -1)
  pure val noLast: Last = { present: false, fin: false, seq: 0, epoch: 0,
    kind: "Invalid", disp: "Invalid", mode: "Invalid", sample: -1 }
  pure def emptySlot: Slot = { phase: "Empty", kOwner: 0, kRun: 0, kSerial: 0,
    epoch: 0, seq: 0, curAdd: emptyAdd, bankSum: List(0, 0, 0, 0, 0, 0),
    bankKnown: List(0, 0, 0, 0, 0, 0), curGauge: emptyGauge, disp: "Invalid", last: noLast }
  pure val noInp: Inp = { op: "init", runId: 0, keyRun: 0, serial: 0, owner: 0,
    seq: 0, epoch: 0, kind: "Invalid", disp: "Invalid", mode: "Invalid", sample: 0 }
  pure val zeroSum: Sum = { pending: 0, sealed: 0, inSum: 0, inKnown: 0,
    inTotal: 0, costSum: 0, costKnown: 0, costTotal: 0 }

  pure def sampleAdd(i: int): List[int] =
    if (i == 1) List(10, -1, -1, -1, -1, 250000000)
    else if (i == 2) List(7, -1, -1, -1, -1, -1)
    else if (i == 3) List(2, 0, -1, -1, -1, -1)
    else if (i == 4) List(0, 0, -1, -1, -1, 0)
    else if (i == 5) List(4, -1, 3, -1, -1, 0)
    else if (i == 6) List(-1, -1, -1, -1, -1, -1)
    else if (i == 7) List(9, -1, -1, -1, -1, -1)
    else if (i == 8) List(10, 5, 2, 15, 3, 250000000)
    else emptyAdd

  pure def sampleGauge(i: int): List[int] =
    if (i == 6) List(-1, 200000)
    else if (i == 7) List(5, 100)
    else emptyGauge

  pure def optV(v: int): int = if (v < 0) 0 else v
  pure def optK(v: int): int = if (v < 0) 0 else 1
  pure def patchList(cur: List[int], delta: List[int]): List[int] =
    range(0, cur.length()).foldl(List(), (acc, i) =>
      acc.append(if (delta[i] >= 0) delta[i] else cur[i]))
  pure def rowSumAt(s: Slot, i: int): int = s.bankSum[i] + optV(s.curAdd[i])
  pure def rowKnownAt(s: Slot, i: int): int = s.bankKnown[i] + optK(s.curAdd[i])

  // Bounded fingerprint of the slot list for the refusal-stuttering
  // ghost (prevChk). Written from the slot fields directly, not by
  // calling the transition guards; collisions only weaken the random
  // invariant, never the directed witnesses.
  pure def strCode(s: str): int =
    if (s == "Empty") 1
    else if (s == "Open") 2
    else if (s == "Sealed") 3
    else if (s == "Patch") 4
    else if (s == "Replace") 5
    else if (s == "Reset") 6
    else if (s == "None") 7
    else if (s == "Discard") 8
    else if (s == "Success") 9
    else if (s == "Failed") 10
    else if (s == "Cancelled") 11
    else if (s == "Timed_Out") 12
    else if (s == "Unknown") 13
    else 0
  pure def chkList(c: int, xs: List[int]): int =
    xs.foldl(c, (acc, v) => (acc * 257 + v + 3) % 1000000007)
  pure def slotsChk(slots: List[Slot]): int =
    slots.foldl(7, (acc, s) =>
      (chkList(chkList(chkList(chkList(chkList(
        (acc * 257 + strCode(s.phase)) % 1000000007,
        List(s.kOwner, s.kRun, s.kSerial, s.epoch, s.seq)), s.curAdd), s.bankSum),
        s.bankKnown), s.curGauge) +
      strCode(s.disp) + 100 * strCode(s.last.kind) + 10000 * strCode(s.last.disp) +
      1000000 * strCode(s.last.mode) + 100 * (s.last.sample + 1) + 10 * s.last.seq +
      s.last.epoch + (if (s.last.present) 1000 else 0) +
      (if (s.last.fin) 100000000 else 0)) % 1000000007)

  pure def summarize(slots: List[Slot]): Sum =
    slots.foldl(zeroSum, (acc, s) =>
      if (s.phase == "Open") { ...acc, pending: acc.pending + 1 }
      else if (s.phase == "Sealed") { ...acc, sealed: acc.sealed + 1,
        inSum: acc.inSum + rowSumAt(s, 0), inKnown: acc.inKnown + rowKnownAt(s, 0),
        inTotal: acc.inTotal + s.epoch,
        costSum: acc.costSum + rowSumAt(s, 5), costKnown: acc.costKnown + rowKnownAt(s, 5),
        costTotal: acc.costTotal + s.epoch }
      else acc)

  pure def withSlots(s: St, slots: List[Slot]): St =
    { ...s, slots: slots, sum: summarize(slots) }
  pure def refuse(s: St, status: str): Res = { st: s, status: status }
  pure def apply(s: St, slots: List[Slot]): Res =
    { st: withSlots(s, slots), status: "Applied" }

  pure def slotAt(s: St, serial: int): Slot = s.slots[serial - 1]
  pure def keyMatches(s: Slot, i: Inp): bool =
    s.kOwner == i.owner and s.kRun == i.keyRun and s.kSerial == i.serial
  pure def dimsValid(i: Inp): bool =
    // owner 0 (invalid provider) and 4 (bad pair) are the invalid routes;
    // owner 5 wave/item is valid only because serial 2 > wave 1.
    if (i.owner == 0 or i.owner == 4) false
    else if (i.owner == 5) i.serial > 1
    else true
  pure def modeLegal(d: str, m: str): bool =
    if (d == "Invalid" or m == "Invalid") false
    else if (d == "Success" and m == "Discard") false
    else if (d == "Unknown") m == "Discard"
    else true

  pure def bankSlot(s: Slot): Slot = { ...s,
    bankSum: range(0, s.bankSum.length()).foldl(List(), (acc, j) =>
      acc.append(s.bankSum[j] + optV(s.curAdd[j]))),
    bankKnown: range(0, s.bankKnown.length()).foldl(List(), (acc, j) =>
      acc.append(s.bankKnown[j] + optK(s.curAdd[j]))) }

  pure def stage1(s: St, i: Inp): str =
    if (not(s.initialized) or i.serial < 1 or i.serial > 2) "Invalid_Argument"
    else if (i.keyRun != s.runId) "Wrong_Run"
    else if (not(dimsValid(i))) "Invalid_Key"
    else "Applied"

  pure def doReserve(s: St, i: Inp): Res =
    if (stage1(s, i) != "Applied") refuse(s, stage1(s, i))
    else if (slotAt(s, i.serial).phase == "Empty")
      apply(s, s.slots.replaceAt(i.serial - 1,
        { ...emptySlot, phase: "Open", kOwner: i.owner, kRun: i.keyRun,
          kSerial: i.serial, epoch: 1 }))
    else if (keyMatches(slotAt(s, i.serial), i)) refuse(s, "Duplicate")
    else refuse(s, "Wrong_Owner")

  pure def lastObsEq(s: Slot, i: Inp): bool =
    s.last.present and not(s.last.fin) and s.last.seq == i.seq and
    s.last.epoch == i.epoch and s.last.kind == i.kind and
    s.last.sample == i.sample
  pure def lastFinEq(s: Slot, i: Inp): bool =
    s.last.present and s.last.fin and s.last.seq == i.seq and
    s.last.epoch == i.epoch and s.last.disp == i.disp and s.last.mode == i.mode and
    s.last.sample == (if (i.mode == "None" or i.mode == "Discard") -1
                      else i.sample)

  pure def doObserve(s: St, i: Inp): Res =
    if (stage1(s, i) != "Applied") refuse(s, stage1(s, i))
    else if (slotAt(s, i.serial).phase == "Empty") refuse(s, "Empty")
    else if (slotAt(s, i.serial).phase == "Sealed")
      if (not(keyMatches(slotAt(s, i.serial), i))) refuse(s, "Wrong_Owner")
      else refuse(s, "Closed")
    else if (not(keyMatches(slotAt(s, i.serial), i))) refuse(s, "Wrong_Owner")
    else if (i.seq < slotAt(s, i.serial).seq) refuse(s, "Stale")
    else if (i.seq == slotAt(s, i.serial).seq)
      if (i.seq > 0 and i.kind != "Invalid" and lastObsEq(slotAt(s, i.serial), i))
        refuse(s, "Duplicate")
      else refuse(s, "Conflict")
    else if (i.seq > slotAt(s, i.serial).seq + 1) refuse(s, "Gap")
    else if (i.kind == "Invalid") refuse(s, "Invalid_Event")
    else if (i.epoch != (if (i.kind == "Reset") slotAt(s, i.serial).epoch + 1
                         else slotAt(s, i.serial).epoch)) refuse(s, "Bad_Epoch")
    else apply(s, s.slots.replaceAt(i.serial - 1, {
      ...slotAt(s, i.serial), seq: i.seq,
      epoch: if (i.kind == "Reset") slotAt(s, i.serial).epoch + 1
             else slotAt(s, i.serial).epoch,
      bankSum: if (i.kind == "Reset") bankSlot(slotAt(s, i.serial)).bankSum
               else slotAt(s, i.serial).bankSum,
      bankKnown: if (i.kind == "Reset") bankSlot(slotAt(s, i.serial)).bankKnown
                 else slotAt(s, i.serial).bankKnown,
      curAdd: if (i.kind == "Patch") patchList(slotAt(s, i.serial).curAdd, sampleAdd(i.sample))
              else sampleAdd(i.sample),
      curGauge: if (i.kind == "Patch") patchList(slotAt(s, i.serial).curGauge, sampleGauge(i.sample))
                else sampleGauge(i.sample),
      last: { present: true, fin: false, seq: i.seq, epoch: i.epoch, kind: i.kind,
        disp: "Invalid", mode: "Invalid", sample: i.sample } }))

  pure def doFinish(s: St, i: Inp): Res =
    if (stage1(s, i) != "Applied") refuse(s, stage1(s, i))
    else if (slotAt(s, i.serial).phase == "Empty") refuse(s, "Empty")
    else if (slotAt(s, i.serial).phase == "Sealed")
      if (not(keyMatches(slotAt(s, i.serial), i))) refuse(s, "Wrong_Owner")
      else if (i.seq == slotAt(s, i.serial).seq and modeLegal(i.disp, i.mode) and
               ((i.mode != "None" and i.mode != "Discard") or i.sample == 0) and
               lastFinEq(slotAt(s, i.serial), i)) refuse(s, "Duplicate")
      else if (i.seq == slotAt(s, i.serial).seq) refuse(s, "Conflict")
      else refuse(s, "Closed")
    else if (not(keyMatches(slotAt(s, i.serial), i))) refuse(s, "Wrong_Owner")
    else if (i.seq < slotAt(s, i.serial).seq) refuse(s, "Stale")
    else if (i.seq == slotAt(s, i.serial).seq) refuse(s, "Conflict")
    else if (i.seq > slotAt(s, i.serial).seq + 1) refuse(s, "Gap")
    else if (not(modeLegal(i.disp, i.mode))) refuse(s, "Invalid_Event")
    else if ((i.mode == "None" or i.mode == "Discard") and i.sample != 0)
      refuse(s, "Invalid_Event")
    else if (i.epoch != slotAt(s, i.serial).epoch) refuse(s, "Bad_Epoch")
    else apply(s, s.slots.replaceAt(i.serial - 1, {
      ...slotAt(s, i.serial), phase: "Sealed", seq: i.seq, disp: i.disp,
      curAdd: if (i.mode == "Patch") patchList(slotAt(s, i.serial).curAdd, sampleAdd(i.sample))
              else if (i.mode == "Replace") sampleAdd(i.sample)
              else if (i.mode == "Discard") emptyAdd
              else slotAt(s, i.serial).curAdd,
      curGauge: if (i.mode == "Patch") patchList(slotAt(s, i.serial).curGauge, sampleGauge(i.sample))
                else if (i.mode == "Replace") sampleGauge(i.sample)
                else if (i.mode == "Discard") emptyGauge
                else slotAt(s, i.serial).curGauge,
      bankSum: if (i.mode == "Discard") List(0, 0, 0, 0, 0, 0) else slotAt(s, i.serial).bankSum,
      bankKnown: if (i.mode == "Discard") List(0, 0, 0, 0, 0, 0) else slotAt(s, i.serial).bankKnown,
      last: { present: true, fin: true, seq: i.seq, epoch: i.epoch, kind: "Invalid",
        disp: i.disp, mode: i.mode,
        sample: if (i.mode == "None" or i.mode == "Discard") -1 else i.sample } }))

  pure def transition(s: St, i: Inp): Res =
    if (i.op == "init")
      if (s.initialized or i.runId == 0) refuse(s, "Invalid_Argument")
      else { st: { initialized: true, runId: i.runId,
                   slots: List(emptySlot, emptySlot), sum: zeroSum },
             status: "Applied" }
    else if (i.op == "reserve") doReserve(s, i)
    else if (i.op == "observe") doObserve(s, i)
    else doFinish(s, i)

  // Resolve one field within an epoch. Replace erases earlier evidence,
  // while a patch with an absent field leaves the last supplied value.
  pure def evidence(events: List[Inp], serial: int, epoch: int, fieldIndex: int, gauge: bool): int =
    events.foldl(-1, (value, e) => {
      val relevant = e.serial == serial and e.epoch == epoch and e.op != "reserve"
      val supplies = e.op == "observe" or (e.op == "finish" and (e.mode == "Patch" or e.mode == "Replace"))
      val replaces = (e.op == "observe" and (e.kind == "Replace" or e.kind == "Reset")) or
        (e.op == "finish" and e.mode == "Replace")
      val v = if (gauge) sampleGauge(e.sample)[fieldIndex] else sampleAdd(e.sample)[fieldIndex]
      if (not(relevant) or not(supplies)) value
      else if (replaces or v >= 0) v else value
    })

  pure def referenceSlot(events: List[Inp], serial: int): Slot = {
    val metadata = events.foldl(emptySlot, (slot, e) =>
      if (e.serial != serial) slot
      else if (e.op == "reserve")
        { ...emptySlot, phase: "Open", kOwner: e.owner, kRun: e.keyRun, kSerial: e.serial, epoch: 1 }
      else { ...slot, phase: if (e.op == "finish") "Sealed" else slot.phase,
        epoch: e.epoch, seq: e.seq, disp: if (e.op == "finish") e.disp else slot.disp,
        last: if (e.op == "observe")
          { present: true, fin: false, seq: e.seq, epoch: e.epoch, kind: e.kind,
            disp: "Invalid", mode: "Invalid", sample: e.sample }
        else { present: true, fin: true, seq: e.seq, epoch: e.epoch, kind: "Invalid",
          disp: e.disp, mode: e.mode,
          sample: if (e.mode == "None" or e.mode == "Discard") -1 else e.sample } })
    val discarded = metadata.last.fin and metadata.last.mode == "Discard"
    val adds = range(0, 6).foldl(List(), (a, f) =>
      a.append(if (discarded or metadata.epoch == 0) -1 else evidence(events, serial, metadata.epoch, f, false)))
    val gauges = range(0, 2).foldl(List(), (a, f) =>
      a.append(if (discarded or metadata.epoch == 0) -1 else evidence(events, serial, metadata.epoch, f, true)))
    val sums = range(0, 6).foldl(List(), (a, f) => a.append(
      range(1, metadata.epoch).foldl(0, (n, epoch) => {
        val v = evidence(events, serial, epoch, f, false)
        n + (if (discarded or v < 0) 0 else v)
      })))
    val known = range(0, 6).foldl(List(), (a, f) => a.append(
      range(1, metadata.epoch).foldl(0, (n, epoch) =>
        n + (if (discarded or evidence(events, serial, epoch, f, false) < 0) 0 else 1))))
    { ...metadata, curAdd: adds, curGauge: gauges, bankSum: sums, bankKnown: known }
  }

  pure def refSummary(slots: List[Slot], provider: int): SummaryRef = {
    val selected = slots.foldl(List(), (a, s) => if (s.phase != "Empty" and
      (provider == 0 or (provider == 1 and (s.kOwner == 1 or s.kOwner == 3)) or
       (provider == 2 and (s.kOwner == 2 or s.kOwner == 5)))) a.append(s) else a)
    val sealed = selected.foldl(List(), (a, s) => if (s.phase == "Sealed") a.append(s) else a)
    val pending = selected.foldl(0, (a, s) => a + (if (s.phase == "Open") 1 else 0))
    val fieldRefs = List(0, 1, 2, 3, 4, 5).foldl(List(), (acc, f) => {
      val known = sealed.foldl(0, (a, s) => a + (s.bankKnown[f] + (if (s.curAdd[f] < 0) 0 else 1)))
      val total = sealed.foldl(0, (a, s) => a + s.epoch)
      acc.append({ sum: sealed.foldl(0, (a, s) => a + (s.bankSum[f] + (if (s.curAdd[f] < 0) 0 else s.curAdd[f]))), known: known, total: total,
        fullRows: sealed.foldl(0, (a, s) => a + (if ((s.bankKnown[f] + (if (s.curAdd[f] < 0) 0 else 1)) == s.epoch) 1 else 0)),
        classification: if (known == 0) "Absent" else if (known == total and pending == 0) "Complete" else "Partial" })
    })
    { pending: pending, sealed: sealed.length(),
      dispositions: List("Invalid", "Success", "Failed", "Cancelled", "Timed_Out", "Unknown").foldl(List(), (acc, d) => acc.append(sealed.foldl(0, (a, s) => a + (if (s.disp == d) 1 else 0)))), fields: fieldRefs }
  }
  pure def transitionSummary(slots: List[Slot], provider: int): SummaryRef = {
    val selected = slots.foldl(List(), (a, s) => if (s.phase != "Empty" and
      (provider == 0 or (provider == 1 and (s.kOwner == 1 or s.kOwner == 3)) or
       (provider == 2 and (s.kOwner == 2 or s.kOwner == 5)))) a.append(s) else a)
    val sealed = selected.foldl(List(), (a, s) => if (s.phase == "Sealed") a.append(s) else a)
    val pending = selected.foldl(0, (a, s) => a + (if (s.phase == "Open") 1 else 0))
    val fieldRefs = List(0, 1, 2, 3, 4, 5).foldl(List(), (acc, f) => {
      val known = sealed.foldl(0, (a, s) => a + rowKnownAt(s, f))
      val total = sealed.foldl(0, (a, s) => a + s.epoch)
      acc.append({ sum: sealed.foldl(0, (a, s) => a + rowSumAt(s, f)), known: known, total: total,
        fullRows: sealed.foldl(0, (a, s) => a + (if (rowKnownAt(s, f) == s.epoch) 1 else 0)),
        classification: if (known == 0) "Absent" else if (known == total and pending == 0) "Complete" else "Partial" })
    })
    { pending: pending, sealed: sealed.length(),
      dispositions: List("Invalid", "Success", "Failed", "Cancelled", "Timed_Out", "Unknown").foldl(List(), (acc, d) => acc.append(sealed.foldl(0, (a, s) => a + (if (s.disp == d) 1 else 0)))), fields: fieldRefs }
  }
  pure def project(events: List[Inp]): Reference = {
    val slots = List(referenceSlot(events, 1), referenceSlot(events, 2))
    { slots: slots, rows: slots.foldl(List(), (a, s) => if (s.phase == "Sealed") a.append(s) else a),
      allSummary: refSummary(slots, 0), claudeSummary: refSummary(slots, 1), codexSummary: refSummary(slots, 2) }
  }

  val initialSt: St = { initialized: false, runId: 0,
    slots: List(emptySlot, emptySlot), sum: zeroSum }

  action commitWith(i: Inp, r: Res): bool = all {
    reference' = project(if (r.status == "Applied" and i.op != "init") acceptedEvents.append(i) else acceptedEvents),
    inp' = i,
    st' = r.st,
    status' = r.status,
    prevChk' = slotsChk(st.slots),
    prevSlots' = st.slots,
    acceptedEvents' = if (r.status == "Applied" and i.op != "init") acceptedEvents.append(i) else acceptedEvents,
    histOwners' = if (i.op == "reserve" and r.status == "Applied")
      histOwners.replaceAt(i.serial - 1, i.owner) else histOwners,
  }

  action commit(i: Inp): bool = commitWith(i, transition(st, i))

  action initWith(r: int): bool = all {
    inp' = { ...noInp, op: "init", runId: r },
    st' = { initialized: true, runId: r,
            slots: List(emptySlot, emptySlot), sum: zeroSum },
    status' = "Applied",
    prevChk' = slotsChk(List(emptySlot, emptySlot)),
    histOwners' = List(0, 0),
    acceptedEvents' = List(),
    reference' = project(List()),
    prevSlots' = List(emptySlot, emptySlot),
  }

  action init = { nondet r = oneOf(Set(1, 2))
    initWith(r) }

  action step = any {
    all {
      nondet serial = oneOf(Set(1, 2))
      nondet owner = oneOf(Set(1, 2))
      nondet choice = oneOf(Set(0, 1, 2, 3))
      nondet sample = oneOf(1.to(7))
      val slot = st.slots[serial - 1]
      all { slot.seq < 4,
      commit(if (slot.phase == "Empty") { ...noInp, op: "reserve", keyRun: st.runId, serial: serial, owner: owner }
        else if (choice == 3) { ...noInp, op: "finish", keyRun: st.runId, serial: serial, owner: slot.kOwner, seq: slot.seq + 1, epoch: slot.epoch, disp: "Success", mode: "None" }
        else { ...noInp, op: "observe", keyRun: st.runId, serial: serial, owner: slot.kOwner, seq: slot.seq + 1, epoch: slot.epoch + (if (choice == 2) 1 else 0), kind: if (choice == 2) "Reset" else "Patch", sample: sample }) }
    },
    all {
      nondet op = oneOf(Set("reserve", "observe", "finish"))
      nondet keyRun = oneOf(Set(1, 2))
      nondet serial = oneOf(Set(0, 1, 2))
      nondet owner = oneOf(Set(0, 1, 2, 3, 4, 5))
      nondet seq = oneOf(0.to(4))
      nondet epoch = oneOf(0.to(3))
      nondet kind = oneOf(Set("Patch", "Replace", "Reset", "Invalid"))
      nondet disp = oneOf(Set("Success", "Failed", "Cancelled", "Timed_Out", "Unknown", "Invalid"))
      nondet mode = oneOf(Set("None", "Patch", "Replace", "Discard", "Invalid"))
      nondet sample = oneOf(0.to(7))
      commit({ op: op, runId: 0, keyRun: keyRun, serial: serial, owner: owner,
        seq: seq, epoch: epoch, kind: kind, disp: disp, mode: mode, sample: sample })
    },
  }

  // Independent safety: bounds, ownership immutability (ghost histOwners),
  // refusal stuttering (ghost prevChk fingerprint), sealed absorption,
  // summary recomputation, and per-field known <= epoch conservation.
  val safe = and {
    st.slots.length() == 2,
    st.slots.indices().forall(j =>
      st.slots[j].epoch <= st.slots[j].seq + 1 and
      st.slots[j].seq <= 4 and
      st.slots[j].curAdd.indices().forall(f =>
        rowKnownAt(st.slots[j], f) <= st.slots[j].epoch) and
      (st.slots[j].phase == "Empty" implies histOwners[j] == 0) and
      (st.slots[j].phase != "Empty" implies histOwners[j] == st.slots[j].kOwner) and
      (st.slots[j].phase == "Sealed" implies
        st.slots[j].last.fin and st.slots[j].disp != "Invalid")),
    st.sum == summarize(st.slots),
    transitionSummary(st.slots, 0) == reference.allSummary,
    transitionSummary(st.slots, 1) == reference.claudeSummary,
    transitionSummary(st.slots, 2) == reference.codexSummary,
    st.slots == List(referenceSlot(acceptedEvents, 1), referenceSlot(acceptedEvents, 2)),
    (status != "Applied" and inp.op != "init") implies st.slots == prevSlots,
    (status != "Applied" and inp.op != "init") implies slotsChk(st.slots) == prevChk,
    (inp.op == "init" and status == "Applied") implies st.slots == List(emptySlot, emptySlot),
  }

  run mixedRoutesTest =
    initWith(1).expect(safe).then(commit(inRes(1, 1)).expect(safe)).then(commit(inRes(2, 2)).expect(safe))
    .then(commit(inObs(2, 2, 1, 1, "Patch", 7)).expect(safe))
    .then(commit(inObs(2, 2, 2, 1, "Patch", 5)).expect(safe))
    .expect(reference.codexSummary.pending == 1 and reference.codexSummary.fields[0].known == 0)
    .then(commit(inObs(2, 2, 3, 2, "Reset", 3)).expect(safe))
    .then(commit(inFin(2, 2, 4, 2, "Success", "None", 0)).expect(safe))
    .expect(reference.codexSummary.fields[0].sum == 6 and reference.codexSummary.fields[1].sum == 0 and reference.codexSummary.fields[1].known == 1 and reference.codexSummary.fields[1].total == 2 and reference.codexSummary.fields[5].known == 1 and reference.codexSummary.fields[5].total == 2)
    .then(commit(inFin(1, 1, 1, 1, "Success", "Replace", 1)).expect(safe))
    .expect(reference.allSummary.fields[0].sum == 16 and reference.allSummary.fields[5].known == 2 and reference.allSummary.fields[5].total == 3)
    .then(commit(inFin(2, 2, 4, 2, "Success", "None", 0)).expect(safe))
    .expect(status == "Duplicate")
    .then(commit(inObs(2, 2, 4, 2, "Patch", 1)).expect(safe))
    .expect(status == "Closed" and reference.claudeSummary.fields[0].sum == 10)

  // Directed witnesses -------------------------------------------------
  pure def inInit(r: int): Inp = { ...noInp, op: "init", runId: r }
  pure def inRes(serial: int, owner: int): Inp =
    { ...noInp, op: "reserve", keyRun: 1, serial: serial, owner: owner }
  pure def inObs(serial: int, owner: int, seq: int, epoch: int, kind: str, sample: int): Inp =
    { ...noInp, op: "observe", keyRun: 1, serial: serial, owner: owner,
      seq: seq, epoch: epoch, kind: kind, sample: sample }
  pure def inFin(serial: int, owner: int, seq: int, epoch: int, disp: str, mode: str, sample: int): Inp =
    { ...noInp, op: "finish", keyRun: 1, serial: serial, owner: owner,
      seq: seq, epoch: epoch, disp: disp, mode: mode, sample: sample }

  run worked_run =
    initWith(1).expect(safe).then(commit(inRes(1, 1)).expect(safe))
    .then(commit(inObs(1, 1, 1, 1, "Patch", 1)).expect(safe))
    .then(commit(inObs(1, 1, 2, 1, "Patch", 2)).expect(safe))
    .then(commit(inObs(1, 1, 3, 2, "Reset", 3)).expect(safe))
    .then(commit(inFin(1, 1, 4, 2, "Success", "None", 0)).expect(safe))
    .expect(st.slots[0].phase == "Sealed" and
      rowSumAt(st.slots[0], 0) == 9 and rowKnownAt(st.slots[0], 0) == 2 and
      rowSumAt(st.slots[0], 1) == 0 and rowKnownAt(st.slots[0], 1) == 1 and
      rowSumAt(st.slots[0], 5) == 250000000 and rowKnownAt(st.slots[0], 5) == 1)
    .then(commit(inFin(1, 1, 4, 2, "Success", "None", 0)).expect(safe))
    .expect(status == "Duplicate" and st.sum.inSum == 9)

  // RC3: failed attempt cost retained, successful retry explicit zero,
  // sealed in reverse order and replayed twice; charged exactly once.
  run rc3_run =
    initWith(1).expect(safe).then(commit(inRes(2, 1)).expect(safe)).then(commit(inRes(1, 1)).expect(safe))
    .then(commit(inFin(2, 1, 1, 1, "Success", "Replace", 4)).expect(safe))
    .then(commit(inFin(1, 1, 1, 1, "Failed", "Replace", 1)).expect(safe))
    .then(commit(inFin(1, 1, 1, 1, "Failed", "Replace", 1)).expect(safe))
    .then(commit(inFin(2, 1, 1, 1, "Success", "Replace", 4)).expect(safe))
    .expect(st.sum.sealed == 2 and st.sum.costSum == 250000000 and
      st.sum.costKnown == 2 and st.sum.costTotal == 2 and status == "Duplicate")

  run reset_replay_run =
    initWith(1).expect(safe).then(commit(inRes(1, 1)).expect(safe))
    .then(commit(inObs(1, 1, 1, 1, "Patch", 1)).expect(safe))
    .then(commit(inObs(1, 1, 2, 2, "Reset", 3)).expect(safe))
    .then(commit(inObs(1, 1, 2, 2, "Reset", 3)).expect(safe))
    .expect(status == "Duplicate" and st.slots[0].epoch == 2)
    .then(commit(inObs(1, 1, 1, 1, "Patch", 1)).expect(safe))
    .expect(status == "Stale")

  run conflict_run =
    initWith(1).expect(safe).then(commit(inRes(1, 1)).expect(safe))
    .then(commit(inObs(1, 1, 1, 1, "Patch", 2)).expect(safe))
    .then(commit(inObs(1, 1, 1, 1, "Patch", 1)).expect(safe))
    .expect(status == "Conflict" and st.slots[0].curAdd[0] == 7)
    .then(commit(inFin(1, 1, 2, 1, "Success", "None", 0)).expect(safe))
    .then(commit(inFin(1, 1, 2, 1, "Failed", "Discard", 0)).expect(safe))
    .expect(status == "Conflict" and st.slots[0].disp == "Success")

  run discard_run =
    initWith(1).expect(safe).then(commit(inRes(1, 1)).expect(safe))
    .then(commit(inObs(1, 1, 1, 1, "Patch", 1)).expect(safe))
    .then(commit(inFin(1, 1, 2, 1, "Unknown", "Patch", 1)).expect(safe))
    .expect(status == "Invalid_Event")
    .then(commit(inFin(1, 1, 2, 1, "Unknown", "Discard", 0)).expect(safe))
    .expect(status == "Applied" and st.slots[0].epoch == 1 and
      rowKnownAt(st.slots[0], 0) == 0 and st.slots[0].curGauge == emptyGauge)

  run partial_run =
    initWith(1).expect(safe).then(commit(inRes(1, 2)).expect(safe))
    .then(commit(inObs(1, 2, 1, 1, "Patch", 6)).expect(safe))
    .then(commit(inFin(1, 2, 2, 1, "Success", "None", 0)).expect(safe))
    .expect(st.slots[0].curGauge[1] == 200000 and
      rowKnownAt(st.slots[0], 0) == 0 and st.sum.inKnown == 0)

  run bad_key_run =
    initWith(1).expect(safe).then(commit(inRes(1, 1)).expect(safe))
    .then(commit({ ...inObs(1, 1, 1, 1, "Patch", 1), keyRun: 2 })).expect(safe)
    .expect(status == "Wrong_Run" and st.slots[0].seq == 0)
    .then(commit(inObs(1, 4, 1, 1, "Patch", 1)).expect(safe))
    .expect(status == "Invalid_Key")
    .then(commit(inObs(1, 3, 1, 1, "Patch", 1)).expect(safe))
    .expect(status == "Wrong_Owner" and slotsChk(st.slots) == prevChk)
    .then(commit(inRes(1, 1)).expect(safe))
    .expect(status == "Duplicate" and slotsChk(st.slots) == prevChk)

  // Both slots sealed: every further operation is refused (exhaustion).
  run sealed_exhaustion_run =
    initWith(1).expect(safe).then(commit(inRes(1, 1)).expect(safe)).then(commit(inRes(2, 2)).expect(safe))
    .then(commit(inFin(1, 1, 1, 1, "Success", "Replace", 8)).expect(safe))
    .then(commit(inFin(2, 2, 1, 1, "Cancelled", "Replace", 8)).expect(safe))
    .then(commit(inObs(1, 1, 2, 1, "Patch", 1)).expect(safe))
    .expect(status == "Closed")
    .then(commit(inFin(1, 1, 7, 1, "Success", "None", 0)).expect(safe))
    .expect(status == "Closed" and st.sum.sealed == 2 and
      st.sum.inSum == 20 and st.sum.costSum == 500000000)
}
