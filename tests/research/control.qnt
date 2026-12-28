module research_control {
  type Thread = { revision: int, closed: bool, removed: bool, receipts: int }
  type Attempt = { thread: int, state: str, revision: int, grant: int, head: int, start: int, end: int }
  type Input = { thread: int, attempt: int, citation: bool }

  pure val defaultInput = { thread: 0, attempt: 0, citation: true }
  pure val initialThread = { revision: 0, closed: false, removed: false, receipts: 0 }
  pure val emptyAttempt = { thread: -1, state: "missing", revision: 0, grant: 0, head: 0, start: 0, end: 0 }

  var op: str
  var in_: Input
  var threads: List[Thread]
  var attempts: List[Attempt]
  var visible: List[bool]
  var grant: int
  var evidenceHead: int
  var now: int
  var outcome: str

  action init = all {
    op' = "init", in_' = defaultInput,
    threads' = [initialThread, initialThread], visible' = [true, true],
    attempts' = [emptyAttempt, emptyAttempt, emptyAttempt], grant' = 1, evidenceHead' = 1, now' = 1, outcome' = "",
  }

  action act(name: str, input: Input): bool = {
    val t = threads[input.thread]
    val a = attempts[input.attempt]
    val live = a.thread == input.thread and a.state == "live" and a.start <= now and now < a.end
    val register = name == "register" and a.state == "missing" and not(t.closed or t.removed)
      and grant > 0
    val cancel = name == "cancel" and live
    val publish = name == "publish" and live and not(t.closed or t.removed) and a.revision == t.revision
      and grant > 0 and a.grant == grant and a.head == evidenceHead and input.citation
    val pending = attempts.indices().exists(i => val other = attempts[i];
      other.thread == input.thread and other.state == "live" and other.end > now)
    val remove = name == "remove" and not(t.removed or pending)
    val close = name == "close" and not(t.closed or t.removed)
    val nextAttempts = if (name == "tick") attempts.foldl([], (rows, row) => rows.append(
        if (row.state == "live" and row.end <= now + 1) { ...row, state: "expired" } else row))
      else if (register) attempts.replaceAt(input.attempt, {
        thread: input.thread, state: "live", revision: t.revision, grant: grant, head: evidenceHead, start: now, end: now + 3 })
      else if (cancel) attempts.replaceAt(input.attempt, { ...a, state: "cancelled" })
      else if (publish) attempts.replaceAt(input.attempt, { ...a, state: "published" })
      else attempts
    val nextThread = { revision: t.revision + (if (publish or close) 1 else 0),
      closed: t.closed or close, removed: t.removed or remove,
      receipts: t.receipts + (if (cancel or publish or remove or close) 1 else 0) }
    val newThreads = threads.replaceAt(input.thread, nextThread)
    all {
      op' = name, in_' = input, threads' = newThreads, attempts' = nextAttempts,
      visible' = newThreads.foldl([], (shown, row) => shown.append(not(row.removed))),
      grant' = if (name == "revoke") 0 else if (name == "rotate") grant + 2 else grant,
      evidenceHead' = if (name == "change") evidenceHead + 1 else evidenceHead,
      now' = if (name == "tick") now + 1 else now,
      outcome' = if (register or cancel or publish or close or remove) "done"
        else if (name == "cancel" and a.thread == input.thread and a.state == "cancelled") "repeat"
        else if (name == "remove" and t.removed) "repeat"
        else if (Set("tick", "revoke", "rotate", "change", "reopen").contains(name)) ""
        else "refused",
    }
  }

  action step = {
    nondet name = Set("register", "cancel", "publish", "close", "remove", "revoke", "rotate", "change", "reopen", "tick", "reuse").oneOf()
    nondet thread = Set(0, 1).oneOf()
    nondet attempt = Set(0, 1, 2).oneOf()
    nondet citation = Set(true, false).oneOf()
    act(name, { thread: thread, attempt: attempt, citation: citation })
  }

  val safe = all {
    threads.indices().forall(i => visible[i] == not(threads[i].removed)),
    attempts.indices().forall(i => val a = attempts[i];
      a.state == "missing" or (a.thread >= 0 and a.thread <= 1 and a.grant > 0 and a.start < a.end)),
    attempts.indices().forall(i => val a = attempts[i];
      a.state != "published" or threads[a.thread].revision > a.revision),
    attempts.indices().forall(i => val a = attempts[i];
      a.state != "live" or (now < a.end and visible[a.thread])),
    op != "reuse" or outcome == "refused",
  }

  run cancelFirstRun = init.then(act("register", defaultInput)).then(act("cancel", defaultInput))
    .then(act("publish", defaultInput)).expect(outcome == "refused" and attempts[0].state == "cancelled")
  run publishFirstRun = init.then(act("register", defaultInput)).then(act("publish", defaultInput))
    .then(act("cancel", defaultInput)).expect(outcome == "refused" and attempts[0].state == "published")
  run changedEvidenceRun = init.then(act("register", defaultInput)).then(act("change", defaultInput))
    .then(act("publish", defaultInput)).expect(outcome == "refused")
  run staleControlRun = init.then(act("register", defaultInput))
    .then(act("register", { ...defaultInput, attempt: 1 }))
    .then(act("cancel", { ...defaultInput, thread: 1 })).expect(outcome == "refused")
    .then(act("publish", { ...defaultInput, attempt: 1 })).expect(outcome == "done")
    .then(act("publish", defaultInput)).expect(outcome == "refused")
  run removedRun = init.then(act("register", defaultInput)).then(act("publish", defaultInput))
    .then(act("remove", defaultInput)).then(act("reopen", defaultInput))
    .then(act("reuse", defaultInput)).expect(outcome == "refused" and not(visible[0]) and threads[0].receipts == 2)
}
