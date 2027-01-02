// Quint model of the public session mutations
// (docs/migration/noko-graphql-session-mutations.md).
//
// One launch generation with a fixed verb and question binding, generation 7
// and checked revision 12. Every step records its inputs and the observable
// answer in one record. tests/graphql_session_mutations/replay feeds only the
// recorded inputs to the production sessionmutations.execute and compares every
// observable. `safe` is written from the design over the recorded record.
module session_mutations {
  type State = {
    op: str,
    verb: str,
    question: bool,
    inReq: str,
    inAnswer: bool,
    inHead: str,
    inFresh: bool,
    inWrite: str,
    inBack: str,
    inExpire: str,
    code: str,
    accepted: bool,
    result: str,
    session: str,
    diagnostic: str,
    reads: int,
    writes: int,
    reserved: int,
    dispatches: int,
    admissions: int,
    settlements: int,
    observations: int,
    replies: int,
    retired: bool,
  }

  var st: State

  pure def fresh(verb: str, question: bool): State = {
    op: "init", verb: verb, question: question,
    inReq: "ok", inAnswer: false, inHead: "pending", inFresh: true, inWrite: "refused", inBack: "running", inExpire: "never",
    code: "", accepted: false, result: "", session: "", diagnostic: "",
    reads: 0, writes: 0, reserved: 0, dispatches: 0, admissions: 0, settlements: 0, observations: 0, replies: 0,
    retired: false,
  }

  pure def refusal(s: State, code: str): State = { ...s, code: code }

  pure def precheck(s: State): str =
    if (s.inReq == "wrongId") {
      if (s.verb == "Stop") "SESSION_NOT_RUNNING" else "SESSION_CONTROL_UNAVAILABLE"
    } else if (s.inReq == "override") "UNSUPPORTED_OVERRIDE"
    else if (s.inReq == "badShape" and s.verb == "Continue") "CONTINUATION_UNSUPPORTED"
    else ""

  pure def outcomeStatus(recorded: str): str =
    if (recorded == "pending" or recorded == "running") "running"
    else if (recorded == "succeeded" or recorded == "completed") "completed"
    else if (recorded == "failed") "failed"
    else if (recorded == "cancelled") "cancelled"
    else ""

  // A finished head answers without a write.
  pure def answered(s: State): State =
    { ...s, result: outcomeStatus(s.inHead), session: outcomeStatus(s.inHead) }

  pure def finished(s: State): State =
    if (s.verb == "Stop") refusal(s, "SESSION_NOT_RUNNING")
    else if (s.inHead != "succeeded" and s.inHead != "cancelled") refusal(s, "SESSION_CONTROL_UNAVAILABLE")
    else if (s.question)
      { ...answered(s), diagnostic: if (s.inHead == "succeeded") "afterCompleted" else "afterCancelled" }
    else if (s.inHead == "cancelled") { ...answered(s), diagnostic: "cancelled" }
    else { ...answered(s), accepted: true, observations: s.observations + 1, replies: s.replies + 1 }

  pure def unconfirmed(s: State): str =
    if (s.verb == "Stop") "EXECUTION_FAILED" else "SESSION_CONTROL_UNAVAILABLE"

  pure def sent(s: State): State = {
    ...s,
    dispatches: s.dispatches + 1,
    writes: s.writes + 1,
    admissions: if (s.inWrite == "confirmed" or s.inWrite == "unconfirmed") s.admissions + 1 else s.admissions,
  }

  pure def agrees(s: State): bool =
    s.inBack != "drift" and s.inBack != "readFail" and (s.verb != "Stop" or s.inBack == "cancelled")

  pure def readBack(s: State): State =
    if (not(agrees(s))) refusal(s, unconfirmed(s))
    else if (s.inExpire == "during")
      refusal({ ...s, settlements: s.settlements + 1, retired: true }, unconfirmed(s))
    else {
      ...s,
      settlements: s.settlements + 1,
      replies: s.replies + 1,
      accepted: true,
      result: "found",
      session: outcomeStatus(s.inBack),
    }

  // The one guarded write and its readback.
  pure def written(s: State): State =
    if (s.inWrite != "confirmed") refusal(sent(s), unconfirmed(s))
    else readBack({ ...sent(s), reads: s.reads + 1 })

  pure def afterRead(s: State): State =
    if (s.inHead == "absent")
      refusal(s, if (s.verb == "Stop") "SESSION_NOT_RUNNING" else "SESSION_CONTROL_UNAVAILABLE")
    else if (s.inHead == "readFail")
      refusal(s, if (s.verb == "Stop") "EXECUTION_READ_FAILED" else "SESSION_CONTROL_UNAVAILABLE")
    else if (not(s.inFresh)) refusal(s, "SESSION_CONTROL_UNAVAILABLE")
    else if (s.inHead != "pending") finished(s)
    else written(s)

  pure def decide(s: State): State =
    if (precheck(s) != "") refusal(s, precheck(s))
    else if (s.reserved == 1 or s.retired) refusal(s, "SESSION_CONTROL_UNAVAILABLE")
    else if (s.inExpire == "before") refusal({ ...s, reserved: 1, retired: true }, "SESSION_CONTROL_UNAVAILABLE")
    else afterRead({ ...s, reserved: 1, reads: s.reads + 1 })

  action operate(req: str, answer: bool, seen: str, current: bool, write: str, back: str, expire: str): bool =
    st' = decide({
      ...st,
      op: "operate", inReq: req, inAnswer: answer, inHead: seen, inFresh: current, inWrite: write, inBack: back,
      inExpire: expire, code: "", accepted: false, result: "", session: "", diagnostic: "",
    })

  action retire: bool =
    st' = {
      ...st,
      op: "retire", inReq: "ok", inAnswer: false, inHead: "pending", inFresh: true, inWrite: "refused",
      inBack: "running", inExpire: "never", code: "", accepted: false, result: "", session: "", diagnostic: "",
      retired: true,
    }

  action start(verb: str, question: bool): bool = st' = fresh(verb, question)

  action init: bool = {
    nondet verb = Set("Stop", "Resume", "Continue").oneOf()
    nondet question = Set(true, false).oneOf()
    start(verb, verb == "Continue" and question)
  }

  action stepOperate: bool = {
    nondet req = Set("ok", "wrongId", "override", "badShape").oneOf()
    nondet answer = Set(true, false).oneOf()
    nondet seen = Set("pending", "succeeded", "failed", "cancelled", "unknown", "absent", "readFail").oneOf()
    nondet current = Set(true, false).oneOf()
    nondet write = Set("confirmed", "refused", "unconfirmed", "unadmitted").oneOf()
    nondet back = Set("running", "completed", "failed", "cancelled", "drift", "readFail").oneOf()
    nondet expire = Set("never", "before", "during").oneOf()
    operate(req, answer, seen, current, write, back, expire)
  }

  action step: bool = any {
    stepOperate,
    retire,
  }

  val safe = all {
    st.settlements >= 0 and st.settlements <= st.admissions,
    st.admissions <= st.dispatches,
    st.dispatches + st.observations <= st.reserved,
    st.reserved <= 1,
    st.replies <= st.settlements + st.observations,
    st.replies <= 1,
    st.writes == st.dispatches,
    st.accepted implies (st.code == "" and st.replies == 1 and not(st.retired)),
    st.code != "" implies (not(st.accepted) and st.result == ""),
    st.observations == 1 implies (st.verb != "Stop" and not(st.question)),
  }

  run stopTest = start("Stop", false)
    .then(operate("ok", false, "pending", true, "confirmed", "cancelled", "never"))
    .expect(st.accepted and st.session == "cancelled" and st.writes == 1 and safe)

  run resumeTest = start("Resume", false)
    .then(operate("ok", false, "pending", true, "confirmed", "running", "never"))
    .expect(st.accepted and st.result == "found" and st.session == "running" and safe)

  run resumeFailedWorkflowTest = start("Resume", false)
    .then(operate("ok", false, "pending", true, "confirmed", "failed", "never"))
    .expect(st.accepted and st.session == "failed" and safe)

  run continueEmptyTest = start("Continue", false)
    .then(operate("ok", false, "pending", true, "confirmed", "completed", "never"))
    .expect(st.accepted and st.session == "completed" and safe)

  run answerTrueTest = start("Continue", true)
    .then(operate("ok", true, "pending", true, "confirmed", "running", "never"))
    .expect(st.accepted and st.writes == 1 and safe)

  run answerFalseTest = start("Continue", true)
    .then(operate("ok", false, "pending", true, "confirmed", "completed", "never"))
    .expect(st.accepted and st.writes == 1 and safe)

  run terminalReplayTest = start("Resume", false)
    .then(operate("ok", false, "succeeded", true, "confirmed", "running", "never"))
    .expect(st.accepted and st.result == "completed" and st.writes == 0 and st.observations == 1 and safe)
    .then(operate("ok", false, "succeeded", true, "confirmed", "running", "never"))
    .expect(not(st.accepted) and st.code == "SESSION_CONTROL_UNAVAILABLE" and st.replies == 1 and safe)

  run finishedAnswerTest = start("Continue", true)
    .then(operate("ok", true, "cancelled", true, "confirmed", "running", "never"))
    .expect(not(st.accepted) and st.diagnostic == "afterCancelled" and st.writes == 0 and safe)

  run cancelledResumeTest = start("Resume", false)
    .then(operate("ok", false, "cancelled", true, "confirmed", "running", "never"))
    .expect(not(st.accepted) and st.diagnostic == "cancelled" and st.replies == 0 and safe)

  run staleTest = start("Resume", false)
    .then(operate("ok", false, "pending", false, "confirmed", "running", "never"))
    .expect(not(st.accepted) and st.writes == 0 and safe)

  run wrongGrantTest = start("Resume", false)
    .then(operate("ok", false, "pending", true, "refused", "running", "never"))
    .expect(not(st.accepted) and st.admissions == 0 and st.settlements == 0 and safe)

  run duplicateTest = start("Stop", false)
    .then(operate("ok", false, "pending", true, "confirmed", "cancelled", "never"))
    .then(operate("ok", false, "pending", true, "confirmed", "cancelled", "never"))
    .expect(not(st.accepted) and st.writes == 1 and st.reads == 2 and safe)

  run expiryTest = start("Resume", false)
    .then(operate("ok", false, "pending", true, "confirmed", "running", "during"))
    .expect(not(st.accepted) and st.settlements == 1 and st.replies == 0 and st.retired and safe)

  run expiredBeforeReadTest = start("Stop", false)
    .then(operate("ok", false, "pending", true, "confirmed", "cancelled", "before"))
    .expect(not(st.accepted) and st.reads == 0 and st.retired and safe)

  run failedConfirmationTest = start("Resume", false)
    .then(operate("ok", false, "pending", true, "confirmed", "drift", "never"))
    .expect(not(st.accepted) and st.settlements == 0 and st.writes == 1 and safe)

  run unadmittedTest = start("Resume", false)
    .then(operate("ok", false, "pending", true, "unadmitted", "running", "never"))
    .expect(not(st.accepted) and st.settlements == 0 and safe)

  run unconfirmedStopTest = start("Stop", false)
    .then(operate("ok", false, "pending", true, "confirmed", "running", "never"))
    .expect(st.code == "EXECUTION_FAILED" and safe)

  run invalidRequestTest = start("Continue", true)
    .then(operate("badShape", false, "pending", true, "confirmed", "running", "never"))
    .expect(st.code == "CONTINUATION_UNSUPPORTED" and st.reads == 0 and st.reserved == 0)
    .then(operate("wrongId", false, "pending", true, "confirmed", "running", "never"))
    .expect(st.reads == 0 and st.writes == 0)
    .then(operate("override", false, "pending", true, "confirmed", "running", "never"))
    .expect(st.code == "UNSUPPORTED_OVERRIDE" and st.reads == 0 and safe)

  run missingStopTest = start("Stop", false)
    .then(operate("ok", false, "absent", true, "confirmed", "cancelled", "never"))
    .expect(st.code == "SESSION_NOT_RUNNING" and st.writes == 0 and safe)

  run damagedStopTest = start("Stop", false)
    .then(operate("ok", false, "readFail", true, "confirmed", "cancelled", "never"))
    .expect(st.code == "EXECUTION_READ_FAILED" and st.writes == 0 and safe)

  run retiredTest = start("Resume", false)
    .then(retire)
    .then(operate("ok", false, "succeeded", true, "confirmed", "running", "never"))
    .expect(not(st.accepted) and st.reads == 0 and safe)
}
