// Quint model of the codexturn single-writer turn machine
// (odin/codexturn/machine.odin, design.md "Production transitions").
// One action per production operation: init, begin, enter, observe, stop,
// seal, finish. Every post-state records the operation and all inputs, the
// acceptance bit (the returned permission for enter) and every observable.
//
// The ticket is bound at init: attempt (run,1,1,1,1,1), serial 1 — the AI
// ticket shape with run in {1,2}. Foreign candidates mutate the run or the
// serial. `finish` takes a symbolic facts mode; classifyFinish below is
// written independently from design item 5/7 (latched stop > inconsistent
// ownership > ambiguous uncertainty > ordered worker errors), never by
// calling production guards. Out of scope: Miko IO, threads, filesystem,
// allocation — covered by native tests and the offline CLI check.
module codexturn {
  type Ticket = { runId: int, generation: int, owner: int, execution: int, step: int, node: int, serial: int }

  type St = {
    runId: int, t: Ticket, phase: str, entries: int, terminals: int,
    events: int, bytes: int, cause: str, code: str,
    published: bool, usageOk: bool, uncertain: bool,
    charged: bool, unresolved: bool
  }

  type Inp = {
    op: str, t: Ticket, adm: bool, denial: str, pending: str,
    ordinal: int, kind: str, bytes: int, sinkOk: bool, cause: str, mode: str, runId: int
  }

  type Frozen = { set: bool, code: str, entries: int, terminals: int, published: bool }

  var inp: Inp
  var st: St
  var acc: bool
  var fz: Frozen

  pure val noT: Ticket = { runId: 0, generation: 0, owner: 0, execution: 0, step: 0, node: 0, serial: 0 }
  pure def tk(r: int): Ticket = { runId: r, generation: 1, owner: 1, execution: 1, step: 1, node: 1, serial: 1 }
  pure val noInp: Inp = { op: "init", t: noT, adm: false, denial: "", pending: "", ordinal: 0, kind: "", bytes: 0, sinkOk: false, cause: "", mode: "", runId: 0 }
  pure val noFz: Frozen = { set: false, code: "", entries: 0, terminals: 0, published: false }

  // Scaled model caps so event/byte overflow is reachable in <=40 steps
  // (production: MAX_EVENTS=4096, MAX_STREAM_BYTES=1048576; design.md
  // requires zero/exact/excess exploration). Byte inputs include values
  // below, equal to, and above MAX_BYTES.
  pure val MAX_BYTES: int = 16
  pure val MAX_EVENTS: int = 4

  pure def initSt(r: int): St = {
    runId: r, t: tk(r), phase: "New", entries: 0, terminals: 0,
    events: 0, bytes: 0, cause: "none", code: "none",
    published: false, usageOk: false, uncertain: false,
    charged: false, unresolved: false
  }

  pure def stopCode(c: str): str =
    if (c == "revoked" or c == "cancelled") "cancelled"
    else if (c == "timeout") "timeout"
    else if (c == "permission_denied") "denied"
    else if (c == "limit") "limit"
    else if (c == "sink_closed") "internal"
    else if (c == "protocol") "protocol"
    else "failed"

  pure def kindOk(k: str): bool =
    k == "text" or k == "thinking" or k == "snapshot" or k == "warning" or k == "usage"

  // Independent failure precedence (design items 5 and 7).
  pure def classifyFinish(s: St, mode: str): str =
    if (s.cause != "none") stopCode(s.cause)
    else if (mode == "badreceipt") "internal"
    else if (mode == "ambiguous") "ambiguous"
    else if (mode == "oom") "out_of_memory"
    else if (mode == "denied") "denied"
    else if (mode == "provider") "provider_error"
    else if (mode == "protocol") "protocol"
    else if (mode == "close") "cleanup_failed"
    else if (mode == "tooluse") "denied"
    else if (mode == "unverified") "unverified"
    else if (mode == "good" or mode == "goodnousage") "none"
    else "failed"

  pure def freeze(f: Frozen, s: St): Frozen =
    if (not(f.set) and s.phase == "Done")
      { set: true, code: s.code, entries: s.entries, terminals: s.terminals, published: s.published }
    else f

  // ---------------------------------------------------------------------
  // Transitions (mirror state_begin/enter/observe/stop/seal/finish)
  // ---------------------------------------------------------------------

  pure def doBegin(s: St, t: Ticket, adm: bool, denial: str): { s: St, acc: bool } =
    if (s.phase != "New") { s: s, acc: false }
    else if (t != s.t) { s: { ...s, phase: "Done", terminals: 1, code: "internal" }, acc: true }
    else if (not(adm)) { s: { ...s, phase: "Done", terminals: 1, code: if (denial == "") "denied" else denial }, acc: true }
    else { s: { ...s, phase: "Ready" }, acc: true }

  pure def doEnter(s: St, t: Ticket, pending: str): { s: St, acc: bool } =
    if (s.phase != "Ready" or t != s.t) { s: s, acc: false }
    else if (pending != "") { s: { ...s, phase: "Done", terminals: 1, cause: pending, code: stopCode(pending) }, acc: false }
    else { s: { ...s, phase: "Active", entries: s.entries + 1 }, acc: true }

  // Mirror Lean observe order: permission, disallowed kind, caps, ordinal,
  // sink. Stopping never sets uncertain (Lean Inv stopping uncertain=false).
  pure def doObserve(s: St, t: Ticket, ordinal: int, kind: str, bytes: int, sinkOk: bool): { s: St, acc: bool } =
    if (s.phase != "Active" or t != s.t) { s: s, acc: false }
    else if (kind == "permission")
      { s: { ...s, phase: "Stopping", cause: "permission_denied" }, acc: false }
    else if (not(kindOk(kind)))
      { s: { ...s, phase: "Stopping", cause: "protocol" }, acc: false }
    else if (s.events >= MAX_EVENTS or s.bytes > MAX_BYTES or bytes > MAX_BYTES - s.bytes)
      { s: { ...s, phase: "Stopping", cause: "limit" }, acc: false }
    else if (ordinal != s.events + 1)
      { s: { ...s, phase: "Stopping", cause: "protocol" }, acc: false }
    else if (not(sinkOk))
      { s: { ...s, phase: "Stopping", cause: "sink_closed" }, acc: false }
    else { s: { ...s, events: s.events + 1, bytes: s.bytes + bytes }, acc: true }

  pure def doStop(s: St, t: Ticket, cause: str): { s: St, acc: bool } =
    if (t != s.t or cause == "") { s: s, acc: false }
    else if (s.phase == "Ready") { s: { ...s, phase: "Done", terminals: 1, cause: cause, code: stopCode(cause) }, acc: true }
    else if (s.phase == "Active") { s: { ...s, phase: "Stopping", cause: cause }, acc: true }
    else { s: s, acc: false }

  pure def doSeal(s: St, t: Ticket, denial: str): { s: St, acc: bool } =
    if (s.phase != "Ready" or t != s.t) { s: s, acc: false }
    else { s: { ...s, phase: "Done", terminals: 1, code: if (denial == "") "internal" else denial }, acc: true }

  pure def doFinish(s: St, t: Ticket, mode: str): { s: St, acc: bool } =
    if (t != s.t or (s.phase != "Active" and s.phase != "Stopping") or mode == "notreturned") { s: s, acc: false }
    else completemode(s, mode)

  pure def completemode(s: St, mode: str): { s: St, acc: bool } =
    val code = classifyFinish(s, mode)
    val ok = code == "none"
    { s: { ...s, phase: "Done", terminals: 1, code: code,
           published: ok, usageOk: ok and mode != "goodnousage",
           uncertain: mode == "ambiguous" and not(ok),
           charged: true,
           unresolved: not(ok) or mode == "ambiguous" or mode == "badreceipt" },
      acc: true }

  pure def candidates(s: St): Set[Ticket] =
    Set(s.t, { ...s.t, runId: s.t.runId + 9 }, { ...s.t, serial: s.t.serial + 1 })

  val causes = Set("revoked", "cancelled", "timeout", "permission_denied", "protocol", "limit", "sink_closed")
  val modes = Set("good", "goodnousage", "ambiguous", "provider", "protocol", "close", "denied", "unverified", "oom", "badreceipt", "tooluse", "notreturned")
  val kinds = Set("text", "thinking", "snapshot", "warning", "usage", "permission", "bogus")

  // ---------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------

  action commit(i: Inp, r: { s: St, acc: bool }): bool = all {
    inp' = i,
    st' = r.s,
    acc' = r.acc,
    fz' = freeze(fz, r.s),
  }

  action initWith(r: int): bool = all {
    inp' = { ...noInp, op: "init", runId: r },
    st' = initSt(r),
    acc' = true,
    fz' = noFz,
  }

  action init = {
    nondet r = oneOf(Set(1, 2))
    initWith(r)
  }

  action beginWith(t: Ticket, adm: bool, denial: str): bool =
    commit({ ...noInp, op: "begin", t: t, adm: adm, denial: denial }, doBegin(st, t, adm, denial))

  action enterWith(t: Ticket, pending: str): bool =
    commit({ ...noInp, op: "enter", t: t, pending: pending }, doEnter(st, t, pending))

  action observeWith(t: Ticket, ordinal: int, kind: str, bytes: int, sinkOk: bool): bool =
    commit({ ...noInp, op: "observe", t: t, ordinal: ordinal, kind: kind, bytes: bytes, sinkOk: sinkOk },
           doObserve(st, t, ordinal, kind, bytes, sinkOk))

  action stopWith(t: Ticket, cause: str): bool =
    commit({ ...noInp, op: "stop", t: t, cause: cause }, doStop(st, t, cause))

  action sealWith(t: Ticket, denial: str): bool =
    commit({ ...noInp, op: "seal", t: t, denial: denial }, doSeal(st, t, denial))

  action finishWith(t: Ticket, mode: str): bool =
    commit({ ...noInp, op: "finish", t: t, mode: mode }, doFinish(st, t, mode))

  action step = any {
    all {
      nondet t = oneOf(candidates(st))
      nondet adm = oneOf(Set(true, false))
      beginWith(t, adm, "denied")
    },
    all {
      nondet t = oneOf(candidates(st))
      nondet p = oneOf(Set("", "cancelled", "timeout"))
      enterWith(t, p)
    },
    all {
      nondet t = oneOf(candidates(st))
      nondet o = oneOf(0.to(6))
      nondet k = oneOf(kinds)
      nondet b = oneOf(Set(0, 1, 5, 8, 16, 17))
      nondet sk = oneOf(Set(true, false))
      observeWith(t, o, k, b, sk)
    },
    all {
      nondet t = oneOf(candidates(st))
      nondet c = oneOf(causes)
      stopWith(t, c)
    },
    all {
      nondet t = oneOf(candidates(st))
      sealWith(t, "internal")
    },
    all {
      nondet t = oneOf(candidates(st))
      nondet m = oneOf(modes)
      finishWith(t, m)
    },
  }

  // ---------------------------------------------------------------------
  // Independent safety predicate (design text + Lean invariants)
  // ---------------------------------------------------------------------

  val safe = and {
    st.entries <= 1,
    st.terminals <= 1,
    st.events <= MAX_EVENTS,
    st.bytes <= MAX_BYTES,
    (st.phase == "Done") iff (st.terminals == 1),
    st.published implies (st.code == "none" and st.phase == "Done"),
    st.usageOk implies st.published,
    st.uncertain implies not(st.published),
    (st.phase == "Done") iff fz.set,
    fz.set implies (st.code == fz.code and st.entries == fz.entries and
                    st.terminals == fz.terminals and st.published == fz.published),
  }

  // ---------------------------------------------------------------------
  // Directed runs for rare paths
  // ---------------------------------------------------------------------

  run success_run =
    initWith(1).then(beginWith(tk(1), true, ""))
      .then(enterWith(tk(1), ""))
      .expect(st.phase == "Active" and st.entries == 1 and acc)
      .then(observeWith(tk(1), 1, "text", 5, true))
      .expect(acc and st.events == 1 and st.bytes == 5)
      .then(finishWith(tk(1), "good"))
      .expect(st.phase == "Done" and st.code == "none" and st.published and st.terminals == 1)

  run denial_run =
    initWith(1).then(beginWith(tk(1), false, "denied"))
      .expect(st.phase == "Done" and st.entries == 0 and st.code == "denied" and st.terminals == 1)
      .then(enterWith(tk(1), ""))
      .expect(not(acc) and st.entries == 0)
      .then(finishWith(tk(1), "good"))
      .expect(not(acc) and st.code == "denied")

  run pending_stop_run =
    initWith(1).then(beginWith(tk(1), true, ""))
      .then(enterWith(tk(1), "cancelled"))
      .expect(st.phase == "Done" and st.entries == 0 and st.code == "cancelled" and not(acc))
      .then(finishWith(tk(1), "good"))
      .expect(not(acc) and st.code == "cancelled")

  run malformed_run =
    initWith(1).then(beginWith(tk(1), true, "")).then(enterWith(tk(1), ""))
      .then(observeWith(tk(1), 3, "text", 5, true))
      .expect(not(acc) and st.events == 0 and st.phase == "Stopping" and not(st.uncertain) and st.cause == "protocol")
      .then(finishWith(tk(1), "good"))
      .expect(st.phase == "Done" and st.code == "protocol" and not(st.published))

  run permission_run =
    initWith(1).then(beginWith(tk(1), true, "")).then(enterWith(tk(1), ""))
      .then(observeWith(tk(1), 1, "permission", 0, true))
      .expect(not(acc) and st.events == 0 and st.phase == "Stopping" and st.cause == "permission_denied" and not(st.uncertain))
      .then(finishWith(tk(1), "good"))
      .expect(st.phase == "Done" and st.code == "denied" and not(st.published) and st.uncertain == false)

  run absent_usage_run =
    initWith(1).then(beginWith(tk(1), true, "")).then(enterWith(tk(1), ""))
      .then(finishWith(tk(1), "goodnousage"))
      .expect(st.phase == "Done" and st.code == "none" and st.published and not(st.usageOk) and not(st.unresolved) and st.charged)

  run premature_run =
    initWith(1).then(beginWith(tk(1), true, "")).then(enterWith(tk(1), ""))
      .then(finishWith(tk(1), "notreturned"))
      .expect(not(acc) and st.phase == "Active" and st.terminals == 0 and st.code == "none")
      .then(finishWith(tk(1), "good"))
      .expect(st.phase == "Done" and st.code == "none" and st.published)

  run tooluse_run =
    initWith(1).then(beginWith(tk(1), true, "")).then(enterWith(tk(1), ""))
      .then(finishWith(tk(1), "tooluse"))
      .expect(st.phase == "Done" and st.code == "denied" and not(st.published) and st.unresolved)

  run limit_run =
    initWith(1).then(beginWith(tk(1), true, "")).then(enterWith(tk(1), ""))
      .then(observeWith(tk(1), 1, "text", 17, true))
      .expect(not(acc) and st.events == 0 and st.bytes == 0 and st.phase == "Stopping" and st.cause == "limit")
      .then(finishWith(tk(1), "good"))
      .expect(st.phase == "Done" and st.code == "limit" and not(st.published))

  run foreign_run =
    initWith(1).then(beginWith(tk(1), true, ""))
      .then(enterWith({ ...tk(1), runId: 10 }, ""))
      .expect(not(acc) and st.phase == "Ready" and st.entries == 0)
      .then(enterWith(tk(1), ""))
      .expect(acc and st.entries == 1)
      .then(observeWith({ ...tk(1), serial: 2 }, 1, "text", 5, true))
      .expect(not(acc) and st.events == 0)
      .then(stopWith({ ...tk(1), runId: 10 }, "cancelled"))
      .expect(not(acc) and st.phase == "Active")
      .then(finishWith(tk(1), "good"))
      .expect(st.code == "none" and st.published)

  run ambiguous_run =
    initWith(1).then(beginWith(tk(1), true, "")).then(enterWith(tk(1), ""))
      .then(observeWith(tk(1), 1, "text", 5, true))
      .then(finishWith(tk(1), "ambiguous"))
      .expect(st.phase == "Done" and st.code == "ambiguous" and not(st.published) and st.uncertain)
      .then(enterWith(tk(1), ""))
      .expect(not(acc) and st.entries == 1 and st.code == "ambiguous")

  run terminal_run =
    initWith(1).then(beginWith(tk(1), true, "")).then(enterWith(tk(1), ""))
      .then(finishWith(tk(1), "good"))
      .expect(st.phase == "Done" and st.terminals == 1)
      .then(stopWith(tk(1), "cancelled"))
      .then(finishWith(tk(1), "ambiguous"))
      .then(enterWith(tk(1), ""))
      .expect(st.code == "none" and st.terminals == 1 and st.entries == 1 and not(acc))

  run seal_run =
    initWith(1).then(beginWith(tk(1), true, ""))
      .then(sealWith(tk(1), "internal"))
      .expect(acc and st.phase == "Done" and st.code == "internal" and st.entries == 0 and st.terminals == 1)
      .then(sealWith(tk(1), "internal"))
      .expect(not(acc) and st.terminals == 1)

  run badreceipt_run =
    initWith(1).then(beginWith(tk(1), true, "")).then(enterWith(tk(1), ""))
      .then(finishWith(tk(1), "badreceipt"))
      .expect(st.phase == "Done" and st.code == "internal" and not(st.published) and st.unresolved and st.charged)

  run provider_run =
    initWith(2).then(beginWith(tk(2), true, "")).then(enterWith(tk(2), ""))
      .then(finishWith(tk(2), "provider"))
      .expect(st.phase == "Done" and st.code == "provider_error" and not(st.published))
}
