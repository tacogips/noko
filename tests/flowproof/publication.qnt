// One saved V1 workflow and one approval per execution. The run ID, reply,
// cut, reader state and clock are inputs. Claims, requests and receipts are
// observations. Each ordinary invoke/resume is one synchronous child.
module publication {
  pure val wrike = "wrike.tasks.create"
  pure val batch = "resend.emails.batch"
  pure val update = "resend.emails.update"
  pure val draft = "gmail.draft_create"
  pure val families = Set(wrike, batch, update, draft)
  pure val runIds = Set("A", "B")
  pure val times = Set(-1, 0, 299, 300)
  pure val beforeNative = "after_receipt_commit:1"
  pure val nativeCommit = "after_receipt_commit:2"
  pure val resultSync = "after_result_sync"

  type Input = { op: str, family: str, contender: str, seconds: int, confirmation: str,
                 reply: str, barrier: str, reader: str, isolatedStatus: bool }
  type Key = { owner: str, ordinal: int, serial: str, wave: int, item: int }
  type Journal = { started: bool, literalReceipt: bool, followingReceipt: bool,
                   activeKey: Key, staged: bool, receiptKey: Key, disposition: str,
                   nativeOutput: str, outputFirst: str, outputSecond: str,
                   cause: str, uncertainKey: Key, sink: str, adapter: str }
  type Claim = { owner: str, key: Key, exact: bool, seconds: int, cutAt: str }
  type Wire = { requests: int, method: str, path: str, owner: str,
                reviewedBytes: bool, draftPosts: int, messageSends: int,
                previewGets: int, liveGets: int, reconciliationGets: int }
  type Evidence = { familyState: str, firstId: str, secondId: str, slots: int }
  type State = { family: str, approved: bool, correlated: bool, observedSchedule: str,
                 claim: Claim, wire: Wire, evidence: Evidence, journalA: Journal, journalB: Journal,
                 raceReady: bool, refusedPeer: str, exactRecovery: str, checkedFamily: bool }
  type Reply = { exitCode: int, decision: str, familyState: str,
                 statusExit: int, firstId: str, secondId: str, slots: int }
  type Transition = { nextState: State, nextReply: Reply }

  pure val noInput: Input = { op: "init", family: "", contender: "", seconds: 0,
    confirmation: "", reply: "", barrier: "", reader: "", isolatedStatus: false }
  pure val noKey: Key = { owner: "", ordinal: 0, serial: "", wave: 0, item: 0 }
  pure val journalEmpty: Journal = { started: false, literalReceipt: false, followingReceipt: false,
    activeKey: noKey, staged: false, receiptKey: noKey, disposition: "", nativeOutput: "",
    outputFirst: "", outputSecond: "", cause: "", uncertainKey: noKey, sink: "", adapter: "" }
  pure val claimEmpty: Claim = { owner: "", key: noKey, exact: false, seconds: 0, cutAt: "" }
  pure val wireEmpty: Wire = { requests: 0, method: "", path: "", owner: "",
    reviewedBytes: false, draftPosts: 0, messageSends: 0, previewGets: 0, liveGets: 0,
    reconciliationGets: 0 }
  pure val evidenceEmpty: Evidence = { familyState: "", firstId: "", secondId: "", slots: 0 }
  pure val initial: State = { family: "", approved: false, correlated: false, observedSchedule: "",
    claim: claimEmpty, wire: wireEmpty, evidence: evidenceEmpty, journalA: journalEmpty,
    journalB: journalEmpty, raceReady: false, refusedPeer: "", exactRecovery: "", checkedFamily: false }
  pure val noReply: Reply = { exitCode: -1, decision: "", familyState: "",
    statusExit: -1, firstId: "", secondId: "", slots: 0 }

  var inp: Input
  var st: State
  var answer: Reply

  // The serial is an equality class bound to the first observed native
  // ticket of this run. The consumer retains and compares its concrete value.
  pure def nativeKey(owner: str): Key =
    { owner: owner, ordinal: 1, serial: "original-native", wave: 0, item: 0 }
  pure def journal(s: State, owner: str): Journal = if (owner == "A") s.journalA else s.journalB
  pure def withJournal(s: State, owner: str, j: Journal): State =
    if (owner == "A") { ...s, journalA: j } else { ...s, journalB: j }
  pure def freshAt(seconds: int): bool = seconds >= 0 and seconds < 300

  pure def approvalInput(family: str, reader: str): Input =
    { ...noInput, op: "approve", family: family, reader: reader }

  pure def invokeInput(op: str, contender: str, seconds: int, confirmation: str, reply: str,
                       barrier: str, reader: str): Input =
    { ...noInput, op: op, contender: contender, seconds: seconds, confirmation: confirmation,
      reply: reply, barrier: barrier, reader: reader }

  pure def observeInput(op: str, contender: str, seconds: int, reader: str, reply: str): Input =
    { ...noInput, op: op, contender: contender, seconds: seconds, reader: reader, reply: reply }

  pure def planned(family: str): str = if (family == draft) "ready" else "planned"

  pure def approve(a: Input): State = {
    val reads = if (a.family == update or a.reader == "correlated") 1 else 0
    { ...initial, family: a.family, approved: true, correlated: a.reader == "correlated",
      observedSchedule: if (a.family == update) a.reader else "",
      wire: { ...wireEmpty, previewGets: reads },
      evidence: { ...evidenceEmpty, familyState: planned(a.family) } }
  }

  pure def result(exitCode: int, decision: str): Reply =
    { ...noReply, exitCode: exitCode, decision: decision }

  pure def report(s: State, reply: Reply): Transition =
    { nextState: s, nextReply: reply }

  pure val journalStarted: Journal = { ...journalEmpty, started: true, literalReceipt: true }

  pure def withDispatched(owner: str): Journal = { ...journalStarted, activeKey: nativeKey(owner) }

  pure def ambiguous(j: Journal, adapter: str): Journal =
    { ...j, activeKey: noKey, receiptKey: j.activeKey, disposition: "uncertain",
      cause: "ambiguous", uncertainKey: j.activeKey, adapter: adapter }

  pure def refused(j: Journal): Journal =
    { ...j, activeKey: noKey, receiptKey: j.activeKey, disposition: "failure",
      cause: "internal", adapter: "Refused" }

  pure def succeeded(j: Journal, family: str, ev: Evidence): Journal =
    { ...j, activeKey: noKey, receiptKey: j.activeKey, disposition: "success",
      cause: "succeeded", nativeOutput: ev.familyState, outputFirst: ev.firstId, outputSecond: ev.secondId,
      followingReceipt: family == draft, sink: if (family == draft) "following_literal" else "native",
      adapter: "Ok" }

  pure def evidence(family: str, peerReply: str): Evidence =
    if (peerReply == "matching_200" and family == wrike)
      { ...evidenceEmpty, familyState: "completed", firstId: "wrike-task", slots: 1 }
    else if (family == wrike and peerReply == "pending_202")
      { ...evidenceEmpty, familyState: "accepted_pending" }
    else if (family == batch and peerReply == "full_202")
      { ...evidenceEmpty, familyState: "accepted_pending", firstId: "first", secondId: "second", slots: 2 }
    else if (family == batch and peerReply == "partial_202")
      { ...evidenceEmpty, familyState: "outcome_unknown", firstId: "first", slots: 2 }
    else if (family == update and peerReply == "matching_200")
      { ...evidenceEmpty, familyState: "confirmed", firstId: "scheduled-id", slots: 1 }
    else if (family == draft and peerReply == "draft_created")
      { ...evidenceEmpty, familyState: "created", firstId: "draft-id", slots: 1 }
    else { ...evidenceEmpty, familyState: "outcome_unknown" }

  pure def sendChecked(w: Wire, family: str, owner: str): Wire = {
    val route = if (family == wrike) "/api/v4/folders/F/tasks" else
      if (family == batch) "/emails/batch" else
      if (family == update) "/emails/scheduled-id" else "/gmail/v1/users/me/drafts"
    { ...w, requests: w.requests + 1, owner: owner, reviewedBytes: true, path: route,
      method: if (family == update) "PATCH" else "POST",
      draftPosts: w.draftPosts + (if (route == "/gmail/v1/users/me/drafts") 1 else 0),
      messageSends: w.messageSends + (if (route == "/gmail/v1/users/me/messages/send") 1 else 0) }
  }

  pure def withLiveRead(s: State): State =
    if (s.family == update or s.correlated)
      { ...s, wire: { ...s.wire, liveGets: s.wire.liveGets + 1 } } else s

  pure def issue(s: State, a: Input): Transition = {
    val j = withDispatched(a.contender)
    val sampled = withLiveRead(s)
    val stale = s.family == update and a.reader != s.observedSchedule
    if (stale)
      report(withJournal(sampled, a.contender, refused(j)), result(1, "stale_observation"))
    else {
      val claimed = { ...sampled, claim: { owner: a.contender, key: j.activeKey,
        exact: a.confirmation == "exact", seconds: a.seconds, cutAt: a.barrier }, checkedFamily: false }
      val beforeSend = Set("after_claim", "draft_dial").contains(a.barrier)
      val sent = if (beforeSend) claimed.wire else sendChecked(claimed.wire, s.family, a.contender)
      val ev = evidence(s.family, a.reply)
      val consumed = { ...claimed, wire: sent, evidence: ev }
      if (beforeSend or a.barrier == "after_receipt")
        report(withJournal(consumed, a.contender, j), result(42, "interrupted"))
      else if (a.barrier == resultSync)
        report(withJournal(consumed, a.contender, { ...j, staged: true }), result(42, "interrupted"))
      else if (ev.familyState == "outcome_unknown")
        report(withJournal(consumed, a.contender, ambiguous(j, "Lost")), result(1, "ambiguous"))
      else {
        val committed = withJournal(consumed, a.contender, succeeded(j, s.family, ev))
        if (a.barrier == nativeCommit) report(committed, result(42, "interrupted"))
        else report(committed, result(0, "succeeded"))
      }
    }
  }

  pure def denyAttempt(s: State, a: Input): Transition =
    if (s.claim.owner != "" and s.claim.owner != a.contender and a.confirmation == "exact")
      report({ ...s, refusedPeer: a.contender }, result(1, "denied"))
    else report(s, result(1, "denied"))

  pure def invoke(s: State, a: Input): Transition =
    if (a.confirmation != "exact" or not(freshAt(a.seconds)) or s.claim.owner != ""
      or journal(s, a.contender).started) denyAttempt(s, a)
    else if (a.barrier == beforeNative)
      report(withJournal(s, a.contender, journalStarted), result(42, "interrupted"))
    else issue(s, a)

  pure def reopen(s: State, a: Input): Transition = {
    val j = journal(s, a.contender)
    if (a.confirmation != "exact" or not(j.started)) report(s, result(1, "denied"))
    else if (j.cause == "succeeded")
      report({ ...s, exactRecovery: a.contender }, result(0, "succeeded"))
    else if (j.cause != "") report(s, result(1, j.cause))
    else if (j.activeKey != noKey)
      report(withJournal(s, a.contender, ambiguous(j, "")), result(1, "ambiguous"))
    else if (s.claim.owner != "" or not(freshAt(a.seconds))) report(s, result(1, "denied"))
    else issue(s, a)
  }

  // Both callers may reach exclusive creation with exact approval. The
  // contender in this action is the one attempting creation first. The loser
  // gets its own journal outcome from that adapter, with no borrowed claim.
  pure def resolveRace(s: State, a: Input): Transition = {
    val won = issue({ ...s, raceReady: false }, a)
    val other = if (a.contender == "A") "B" else "A"
    val j = withDispatched(other)
    val lost = if (s.family == wrike) refused(j) else ambiguous(j, "Lost")
    report(withJournal(won.nextState, other, lost), won.nextReply)
  }

  pure def statusView(s: State, seconds: int): Reply = {
    val ev = s.evidence
    val familyState = if (s.claim.owner != "") ev.familyState
      else if (s.family == draft and seconds < 0) "unavailable"
      else if (s.family == draft and seconds >= 300) "expired"
      else if (s.family == wrike and not(freshAt(seconds))) "expired"
      else ev.familyState
    // Gmail's unavailable tag denotes intent.Unavailable. The CLI emits an
    // error and exits 3 without emitting a JSON status for that result.
    val code = if (familyState == "unavailable") 3 else if (s.family == draft) 0
      else if (familyState == "outcome_unknown") 4 else if (familyState == "expired") 3 else 0
    { ...noReply, exitCode: code, decision: "status", familyState: familyState,
      statusExit: code, firstId: ev.firstId, secondId: ev.secondId, slots: ev.slots }
  }

  pure def reconcile(s: State, a: Input): State =
    if (not(s.correlated) or s.claim.owner == "" or s.evidence.familyState == "completed") s
    else {
      val read = { ...s.wire, reconciliationGets: s.wire.reconciliationGets + 1 }
      val confirmed = { ...evidenceEmpty, familyState: "completed", firstId: "wrike-task", slots: 1 }
      { ...s, wire: read, evidence: if (a.reply == "unique_match") confirmed else s.evidence,
        checkedFamily: false }
    }

  pure def transition(s: State, a: Input): Transition =
    if (a.op == "approve") report(approve(a), result(0, "approved"))
    else if (a.op == "attempt") invoke(s, a)
    else if (a.op == "resume") reopen(s, a)
    else if (a.op == "race_ready") report({ ...s, raceReady: true }, noReply)
    else if (a.op == "race_claim") resolveRace(s, a)
    else if (a.op == "reconcile") {
      val checked = reconcile(s, a)
      report(checked, statusView(checked, a.seconds))
    }
    else if (a.op == "family_status")
      report({ ...s, checkedFamily: s.claim.owner != "" }, statusView(s, a.seconds))
    else {
      val j = journal(s, a.contender)
      report(s, result(if (j.started) 0 else 1, if (j.started) "journal" else "missing_run"))
    }

  action init = all { inp' = noInput, st' = initial, answer' = noReply }

  action act(a: Input): bool = {
    val decided = transition(st, a)
    all { inp' = a, st' = decided.nextState, answer' = decided.nextReply }
  }

  type Script = { reply: str, barrier: str, reader: str }
  pure val noScript: Script = { reply: "", barrier: "", reader: "" }

  pure def scripts(family: str, schedule: str, isResume: bool): Set[Script] = {
    val pre = if (isResume) Set() else Set({ ...noScript, barrier: beforeNative })
    if (family == wrike) pre.union(Set(
      { ...noScript, barrier: "after_claim" },
      { ...noScript, reply: "matching_200", barrier: "after_receipt" },
      { ...noScript, reply: "matching_200" },
      { ...noScript, reply: "pending_202" },
      { ...noScript, reply: "dropped" }
    ))
    else if (family == batch) pre.union(Set(
      { ...noScript, reply: "full_202", barrier: resultSync },
      { ...noScript, reply: "full_202", barrier: nativeCommit },
      { ...noScript, reply: "full_202" },
      { ...noScript, reply: "partial_202" }
    ))
    else if (family == update) pre.union(Set(
      { ...noScript, reply: "matching_200", reader: schedule },
      { ...noScript, reader: if (schedule == "original") "changed" else "original" }
    ))
    else pre.union(Set(
      { ...noScript, barrier: "draft_dial" },
      { ...noScript, reply: "draft_created" }
    ))
  }

  action chooseApproval = all {
    not(st.approved),
    {
      nondet family = families.oneOf()
      nondet reader = (if (family == update) Set("original", "changed")
        else if (family == wrike) Set("", "correlated") else Set("")).oneOf()
      act(approvalInput(family, reader))
    },
  }

  action chooseInvocation = {
    nondet op = Set("attempt", "resume").oneOf()
    nondet owner = runIds.oneOf()
    val j = journal(st, owner)
    nondet proof = Set("exact", "foreign").oneOf()
    // Existing dispatched/closed runs recover at B+300 too. A new
    // invocation with a well-shaped foreign confirmation needs no clock.
    nondet seconds = (if (proof != "exact") Set(0)
      else if (op == "resume" and j.started) times
      else if (op == "attempt" and not(j.started) and st.claim.owner == "" and
        not(st.journalA.started or st.journalB.started)) times
      else Set(0)).oneOf()
    val eligible = proof == "exact" and freshAt(seconds) and st.claim.owner == "" and
      (if (op == "attempt") not(st.journalA.started or st.journalB.started)
       else j.started and j.activeKey == noKey and j.cause == "")
    nondet script = (if (eligible) scripts(st.family, st.observedSchedule, op == "resume")
      else Set(noScript)).oneOf()
    // A trace has one pre-consumption execution. Other attempts still execute
    // denials after consumption; an unused approval's next attempt would be a
    // separate trace (including the stale update's fresh approval).
    all {
      op == "resume" or st.claim.owner != "" or not(st.journalA.started or st.journalB.started),
      act(invokeInput(op, owner, seconds, proof, script.reply, script.barrier, script.reader)),
    }
  }

  action chooseRace = any {
    all {
      not(st.raceReady), not(st.correlated), Set(wrike, batch).contains(st.family),
      not(st.journalA.started or st.journalB.started),
      act({ ...noInput, op: "race_ready", confirmation: "exact" }),
    },
    all {
      st.raceReady,
      {
        nondet owner = runIds.oneOf()
        val peerReply = if (st.family == wrike) "matching_200" else "full_202"
        act(invokeInput("race_claim", owner, 0, "exact", peerReply, "", ""))
      },
    },
  }

  // Expired Gmail status discards .body-v1. Use an independently created
  // unused approval for a nonzero Gmail status clock before any claim.
  action statusAt(seconds: int): bool = {
    val isolated = st.family == draft and st.claim.owner == "" and seconds != 0
    act({ ...observeInput("family_status", "", seconds, "", ""), isolatedStatus: isolated })
  }

  action chooseObservation = any {
    {
      nondet seconds = (if (st.claim.owner == "") times else Set(0)).oneOf()
      statusAt(seconds)
    },
    {
      nondet op = Set("workflow_status", "restart").oneOf()
      nondet owner = runIds.oneOf()
      act(observeInput(op, owner, 0, "", ""))
    },
    all {
      st.correlated, st.wire.requests == 1, st.evidence.familyState != "completed",
      st.wire.reconciliationGets == 0,
      {
        nondet found = Set("unique_match", "absent").oneOf()
        act(observeInput("reconcile", "", 0, "correlated", found))
      },
    },
  }

  action step = any {
    chooseApproval,
    all { st.approved, not(st.raceReady), chooseInvocation },
    all { st.approved, not(st.raceReady), chooseObservation },
    all { st.approved, chooseRace },
  }

  // Read the two journals independently. A loser may have a dispatched
  // uncertain key from the Resend race, never an output or the winner's key.
  pure def journalSafe(s: State, owner: str, j: Journal): bool = and {
    if (j.started) j.literalReceipt else j == journalEmpty,
    j.activeKey == noKey or (j.activeKey == nativeKey(owner) and j.cause == ""),
    if (j.cause == "ambiguous") and {
      j.activeKey == noKey, j.uncertainKey == nativeKey(owner), j.receiptKey == nativeKey(owner),
      j.disposition == "uncertain", j.sink == "", j.nativeOutput == "",
      j.outputFirst == "", j.outputSecond == "", not(j.followingReceipt),
    } else j.uncertainKey == noKey,
    if (j.staged and j.cause == "") j.activeKey == nativeKey(owner) and j.nativeOutput == "" and j.sink == ""
    else true,
    if (j.disposition == "success") and {
      j.receiptKey == s.claim.key, s.claim.owner == owner, j.cause == "succeeded", j.activeKey == noKey,
      s.wire.requests == 1, s.wire.owner == owner, j.nativeOutput != "" and j.nativeOutput != "outcome_unknown",
      if (s.family == draft) j.followingReceipt and j.sink == "following_literal"
      else not(j.followingReceipt) and j.sink == "native",
    } else j.nativeOutput == "" and j.outputFirst == "" and j.outputSecond == "" and j.sink == "",
    if (s.family == batch and j.disposition == "success")
      j.nativeOutput == "accepted_pending" and j.outputFirst == "first" and j.outputSecond == "second"
    else true,
  }

  val familyStatusSafe =
    if (inp.op == "family_status") and {
      answer.exitCode == answer.statusExit, answer.decision == "status",
      inp.isolatedStatus == (st.family == draft and st.claim.owner == "" and inp.seconds != 0),
      if (st.claim.owner != "") and {
        answer.familyState == st.evidence.familyState,
        answer.firstId == st.evidence.firstId, answer.secondId == st.evidence.secondId,
        answer.slots == st.evidence.slots,
        answer.statusExit == (if (st.family != draft and answer.familyState == "outcome_unknown") 4 else 0),
      } else and {
        times.contains(inp.seconds), answer.firstId == "", answer.secondId == "", answer.slots == 0,
        if (st.family == draft) and {
          if (inp.seconds == -1) answer.familyState == "unavailable" and answer.statusExit == 3
          else if (inp.seconds == 300) answer.familyState == "expired" and answer.statusExit == 0
          else answer.familyState == "ready" and answer.statusExit == 0,
        } else if (st.family == wrike) and {
          if (Set(-1, 300).contains(inp.seconds)) answer.familyState == "expired" and answer.statusExit == 3
          else answer.familyState == "planned" and answer.statusExit == 0,
        } else Set(batch, update).contains(st.family) and answer.familyState == "planned" and answer.statusExit == 0,
      },
    } else not(inp.isolatedStatus)

  val safe = and {
    st.approved == families.contains(st.family),
    familyStatusSafe,
    (st.claim.owner == "") == (st.claim.key == noKey),
    if (st.claim.owner == "") not(st.claim.exact) and st.wire.requests == 0 and
      Set("", "ready", "planned").contains(st.evidence.familyState)
    else st.approved and runIds.contains(st.claim.owner) and st.claim.exact and
      st.claim.seconds >= 0 and st.claim.seconds < 300 and
      st.claim.key == nativeKey(st.claim.owner) and journal(st, st.claim.owner).literalReceipt,
    st.wire.requests >= 0 and st.wire.requests <= 1,
    st.wire.messageSends == 0,
    if (st.wire.requests != 0) and {
      st.wire.owner == st.claim.owner and st.wire.owner != "", st.wire.reviewedBytes,
      if (st.family == draft) st.wire.method == "POST" and st.wire.path == "/gmail/v1/users/me/drafts"
        and st.wire.draftPosts == 1
      else st.wire.draftPosts == 0,
      if (st.family == update) st.wire.method == "PATCH" and st.wire.path == "/emails/scheduled-id"
        and st.wire.previewGets == 1 and st.wire.liveGets == 1
      else true,
      if (st.family == wrike) st.wire.method == "POST" and st.wire.path == "/api/v4/folders/F/tasks" else true,
      if (st.family == batch) st.wire.method == "POST" and st.wire.path == "/emails/batch" else true,
    } else st.wire.owner == "" and st.wire.method == "" and st.wire.path == "" and st.wire.draftPosts == 0,
    journalSafe(st, "A", st.journalA), journalSafe(st, "B", st.journalB),
    if (st.family == batch and st.evidence.slots == 2) and {
      st.evidence.firstId == "first",
      if (st.evidence.secondId == "") st.evidence.familyState == "outcome_unknown" and
        st.journalA.nativeOutput == "" and st.journalB.nativeOutput == ""
      else st.evidence.secondId == "second" and st.evidence.familyState == "accepted_pending",
    } else true,
  }

  // The negations below exclude whole reachable witnesses. They are separate
  // from the safety invariant so each has its own required counterexample.
  val noClaimOnly = not(st.family == wrike and st.claim.owner == "A" and st.claim.exact and
    st.claim.cutAt == "after_claim" and st.checkedFamily and st.wire.requests == 0 and
    st.evidence.familyState == "outcome_unknown" and st.refusedPeer == "B" and
    inp.op == "resume" and inp.contender == "A" and inp.confirmation == "exact" and answer.exitCode == 1 and
    st.journalA.uncertainKey == st.claim.key and st.journalA.cause == "ambiguous" and
    st.journalA.nativeOutput == "" and not(st.journalB.started))

  val noReceiptGap = not(st.family == wrike and st.claim.owner == "A" and st.wire.requests == 1 and
    st.claim.cutAt == "after_receipt" and st.checkedFamily and st.evidence.familyState == "completed" and
    inp.op == "resume" and inp.contender == "A" and inp.confirmation == "exact" and
    answer.exitCode == 1 and st.journalA.cause == "ambiguous" and st.journalA.uncertainKey == st.claim.key and
    not(st.journalA.staged) and st.journalA.adapter == "" and st.journalA.nativeOutput == "" and
    st.wire.reconciliationGets == 0)

  val noPendingCommit = not(st.family == wrike and st.evidence.familyState == "accepted_pending" and
    st.claim.owner == "A" and st.checkedFamily and st.wire.requests == 1 and st.journalA.nativeOutput == "accepted_pending" and
    st.journalA.cause == "succeeded" and st.journalA.receiptKey == st.claim.key and
    inp.op == "resume" and inp.contender == "A" and answer.exitCode == 0 and st.exactRecovery == "A" and
    st.refusedPeer == "B" and not(st.journalB.started))

  val noStagedGap = not(st.family == batch and st.evidence.familyState == "accepted_pending" and
    st.evidence.secondId == "second" and st.claim.owner == "A" and st.claim.cutAt == resultSync and
    st.checkedFamily and st.wire.requests == 1 and
    inp.op == "resume" and inp.contender == "A" and inp.confirmation == "exact" and answer.exitCode == 1 and
    st.journalA.staged and st.journalA.cause == "ambiguous" and st.journalA.uncertainKey == st.claim.key and
    st.journalA.disposition == "uncertain" and st.journalA.nativeOutput == "" and st.journalA.sink == "")

  val noCommittedResume = not(st.family == batch and st.claim.owner == "A" and st.wire.requests == 1 and
    st.claim.cutAt == nativeCommit and st.exactRecovery == "A" and st.journalA.cause == "succeeded" and
    st.journalA.receiptKey == st.claim.key and
    st.journalA.nativeOutput == "accepted_pending" and st.journalA.outputFirst == "first" and
    st.journalA.outputSecond == "second" and inp.op == "resume" and inp.contender == "A" and
    inp.confirmation == "foreign" and answer.exitCode == 1)

  val noPartialEvidence = not(st.family == batch and st.claim.owner == "A" and st.wire.requests == 1 and
    st.checkedFamily and st.evidence.familyState == "outcome_unknown" and st.evidence.slots == 2 and
    st.evidence.firstId == "first" and
    st.evidence.secondId == "" and st.journalA.adapter == "Lost" and st.journalA.cause == "ambiguous" and
    st.journalA.uncertainKey == st.claim.key and st.journalA.nativeOutput == "" and
    inp.op == "resume" and inp.contender == "A" and inp.confirmation == "exact" and answer.exitCode == 1)

  val noStaleRead = not(st.family == update and st.observedSchedule == "original" and
    st.wire.previewGets == 1 and st.wire.liveGets == 1 and st.wire.requests == 0 and st.claim.owner == "" and
    st.evidence.familyState == "planned" and st.journalA.adapter == "Refused" and
    inp.op == "family_status" and answer.statusExit == 0 and answer.familyState == "planned")

  val noDraftLoss = not(st.family == draft and st.claim.owner == "A" and st.claim.exact and
    st.claim.cutAt == "draft_dial" and st.checkedFamily and st.evidence.familyState == "outcome_unknown" and
    st.wire.requests == 0 and st.wire.messageSends == 0 and
    st.refusedPeer == "B" and not(st.journalB.started) and inp.op == "resume" and inp.contender == "A" and
    inp.confirmation == "exact" and answer.exitCode == 1 and st.journalA.cause == "ambiguous" and
    st.journalA.uncertainKey == st.claim.key)

  val noDraftOnly = not(st.family == draft and st.claim.owner == "A" and st.wire.draftPosts == 1 and
    st.checkedFamily and st.wire.messageSends == 0 and st.evidence.familyState == "created" and
    st.evidence.firstId == "draft-id" and
    st.refusedPeer == "B" and not(st.journalB.started) and inp.op == "resume" and inp.contender == "A" and
    answer.exitCode == 0 and st.exactRecovery == "A" and st.journalA.cause == "succeeded" and
    st.journalA.outputFirst == "draft-id" and st.journalA.followingReceipt)

  action approveWrike = act(approvalInput(wrike, ""))
  action approveBatch = act(approvalInput(batch, ""))
  action approveDraft = act(approvalInput(draft, ""))
  action statusAtIssue = statusAt(0)
  action attemptB = act(invokeInput("attempt", "B", 0, "exact", "", "", ""))
  action resumeA = act(invokeInput("resume", "A", 0, "exact", "", "", ""))

  run claim_run = init.then(approveWrike)
    .then(statusAt(-1)).expect(safe and answer.familyState == "expired" and answer.statusExit == 3)
    .then(statusAtIssue).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(statusAt(299)).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(statusAt(300)).expect(safe and answer.familyState == "expired" and answer.statusExit == 3)
    .then(act(invokeInput("attempt", "A", 0, "exact", "", "after_claim", "")))
    .expect(safe and answer.exitCode == 42 and st.wire.requests == 0 and st.claim.key == st.journalA.activeKey)
    .then(statusAtIssue).expect(safe and answer.statusExit == 4 and answer.familyState == "outcome_unknown")
    .then(attemptB).expect(safe and answer.exitCode == 1 and not(st.journalB.started))
    .then(resumeA).expect(safe and not(noClaimOnly))

  run receipt_run = init.then(approveWrike)
    .then(act(invokeInput("attempt", "A", 0, "exact", "matching_200", "after_receipt", "")))
    .expect(safe and answer.exitCode == 42 and st.claim.key == st.journalA.activeKey)
    .then(statusAtIssue).expect(safe and answer.statusExit == 0 and answer.familyState == "completed")
    .then(resumeA).expect(safe and not(noReceiptGap))

  run pending_run = init.then(approveWrike)
    .then(act(invokeInput("attempt", "A", 0, "exact", "pending_202", "", "")))
    .expect(safe and answer.exitCode == 0 and st.journalA.receiptKey == st.claim.key)
    .then(statusAtIssue).expect(safe and answer.statusExit == 0 and answer.familyState == "accepted_pending")
    .then(attemptB).expect(safe and answer.exitCode == 1 and not(st.journalB.started))
    .then(resumeA).expect(safe and not(noPendingCommit))

  run staged_run = init.then(approveBatch)
    .then(statusAt(-1)).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(statusAtIssue).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(statusAt(299)).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(statusAt(300)).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(act(invokeInput("attempt", "A", 0, "exact", "full_202", resultSync, "")))
    .expect(safe and answer.exitCode == 42 and st.journalA.activeKey == st.claim.key and st.journalA.staged)
    .then(statusAtIssue).expect(safe and answer.statusExit == 0 and answer.familyState == "accepted_pending")
    .then(resumeA).expect(safe and not(noStagedGap))

  run committed_run = init.then(approveBatch)
    .then(act(invokeInput("attempt", "A", 0, "exact", "full_202", nativeCommit, "")))
    .expect(safe and answer.exitCode == 42 and st.journalA.receiptKey == st.claim.key and st.journalA.outputSecond == "second")
    .then(resumeA).expect(safe and answer.exitCode == 0 and st.journalA.receiptKey == st.claim.key)
    .then(act(invokeInput("resume", "A", 0, "foreign", "", "", ""))).expect(safe and not(noCommittedResume))

  run partial_run = init.then(approveBatch)
    .then(act(invokeInput("attempt", "A", 0, "exact", "partial_202", "", "")))
    .expect(safe and answer.exitCode == 1 and st.journalA.adapter == "Lost")
    .then(statusAtIssue).expect(safe and answer.statusExit == 4 and answer.slots == 2 and
      answer.firstId == "first" and answer.secondId == "")
    .then(resumeA).expect(safe and not(noPartialEvidence))

  run stale_run = init.then(act(approvalInput(update, "original")))
    .then(statusAt(-1)).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(statusAtIssue).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(statusAt(299)).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(statusAt(300)).expect(safe and answer.familyState == "planned" and answer.statusExit == 0)
    .then(act(invokeInput("attempt", "A", 0, "exact", "", "", "changed")))
    .expect(safe and answer.exitCode == 1 and st.wire.liveGets == 1)
    .then(statusAtIssue).expect(safe and not(noStaleRead))

  run draft_run = init.then(approveDraft)
    .then(statusAt(-1)).expect(safe and inp.isolatedStatus and answer.familyState == "unavailable" and answer.statusExit == 3)
    .then(statusAtIssue).expect(safe and not(inp.isolatedStatus) and answer.familyState == "ready" and answer.statusExit == 0)
    .then(statusAt(299)).expect(safe and inp.isolatedStatus and answer.familyState == "ready" and answer.statusExit == 0)
    .then(statusAt(300)).expect(safe and inp.isolatedStatus and answer.familyState == "expired" and answer.statusExit == 0)
    .then(act(invokeInput("attempt", "A", 0, "exact", "", "draft_dial", "")))
    .expect(safe and answer.exitCode == 42 and st.claim.key == st.journalA.activeKey)
    .then(statusAtIssue).expect(safe and answer.statusExit == 0 and answer.familyState == "outcome_unknown")
    .then(attemptB).expect(safe and answer.exitCode == 1 and not(st.journalB.started))
    .then(resumeA).expect(safe and not(noDraftLoss))

  run created_run = init.then(approveDraft)
    .then(act(invokeInput("attempt", "A", 0, "exact", "draft_created", "", "")))
    .expect(safe and answer.exitCode == 0 and st.journalA.followingReceipt)
    .then(statusAtIssue).expect(safe and answer.statusExit == 0 and answer.familyState == "created" and answer.firstId == "draft-id")
    .then(attemptB).expect(safe and answer.exitCode == 1 and not(st.journalB.started))
    .then(resumeA).expect(safe and not(noDraftOnly))
}
