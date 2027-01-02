// Finite model of odin/tuicontrol/desk.odin: what may be asked, when a
// confirmation counts and which children are live, while painting, keys,
// refreshes and children interleave. Subjects are {id, stamp}; id 0 is none.
// Each step records its input, so replay can drive production with inputs alone.
module desk {
  type Subject = { id: int, stamp: int }

  type Child = { act: str, subject: Subject }

  // What the last step returned: act "None" and place -1 when it has none.
  type Fired = { act: str, subject: Subject, place: int }

  type State = {
    phase: str, act: str, subject: Subject, notice: str,
    children: List[Child], fired: Fired,
    // History: the subjects of the live answers.
    answers: Set[Subject],
  }

  type Input = {
    op: str, act: str, subject: Subject, eligible: bool, permitted: bool,
    shown: bool, offered: bool, alone: bool, bytes: int, place: int, started: bool,
  }

  pure val NONE: Subject = { id: 0, stamp: 0 }
  pure val FREE: Child = { act: "None", subject: NONE }
  pure val NOTHING: Fired = { act: "None", subject: NONE, place: -1 }
  pure val PLACES = 4

  pure def isAnswer(a: str): bool = a == "Answer_Yes" or a == "Answer_No"

  pure def answersOf(children: List[Child]): Set[Subject] =
    children.foldl(Set(), (acc, c) => if (isAnswer(c.act)) acc.union(Set(c.subject)) else acc)

  pure def cleared(s: State): State = { ...s, fired: NOTHING }

  // The first free place, -1 when every place is taken.
  pure def freePlace(children: List[Child]): int = {
    val free = range(0, PLACES).select(i => children[i].act == "None")
    if (free.length() == 0) -1 else free[0]
  }

  pure def closed(s: State, notice: str): State =
    { ...s, phase: "Idle", act: "None", subject: NONE, notice: notice }

  pure def armIt(s: State, act: str, subject: Subject, eligible: bool, permitted: bool): State =
    if (s.phase != "Idle" or act == "None" or act == "Send" or subject.id == 0) cleared(s)
    else {
      val notice =
        if (not(eligible)) "Not_Eligible"
        else if (not(permitted)) "No_Launch"
        else if (isAnswer(act) and answersOf(s.children).contains(subject)) "In_Progress"
        else "None"
      if (notice != "None") { ...cleared(s), notice: notice }
      else { ...cleared(s), notice: "None", phase: "Armed", act: act, subject: subject }
    }

  pure def drawnIt(s: State, shown: bool): State =
    if (s.phase == "Idle") cleared(s)
    else { ...cleared(s), phase: if (shown) "Ready" else "Armed" }

  pure def backIt(s: State): State =
    if (s.phase == "Idle") cleared(s) else closed(cleared(s), "Not_Done")

  pure def refreshedIt(s: State, offered: bool): State =
    if (s.phase != "Idle" and not(offered)) closed(cleared(s), "Changed") else cleared(s)

  pure def placed(s: State, act: str, subject: Subject, place: int): State =
    {
      ...s, children: s.children.replaceAt(place, { act: act, subject: subject }),
      answers: if (isAnswer(act)) s.answers.union(Set(subject)) else s.answers,
    }

  pure def confirmIt(s: State, alone: bool): State =
    if (s.phase != "Ready") cleared(s)
    else if (not(alone)) { ...cleared(s), notice: "Repeat_Key" }
    else {
      val shut = closed(cleared(s), "None")
      if (not(isAnswer(s.act))) { ...shut, fired: { act: s.act, subject: s.subject, place: -1 } }
      else {
        val place = freePlace(s.children)
        if (place < 0) { ...shut, notice: "Full" }
        else {
          ...placed(shut, s.act, s.subject, place),
          fired: { act: s.act, subject: s.subject, place: place },
        }
      }
    }

  pure def sendIt(s: State, topic: Subject, bytes: int, permitted: bool, alone: bool): State =
    if (s.phase != "Idle") cleared(s)
    else {
      val notice =
        if (not(permitted)) "No_Launch"
        else if (bytes <= 0) "Empty"
        else if (not(alone)) "Repeat_Key"
        else "None"
      if (notice != "None") { ...cleared(s), notice: notice }
      else {
        val place = freePlace(s.children)
        if (place < 0) { ...cleared(s), notice: "Full" }
        else {
          ...placed({ ...cleared(s), notice: "None" }, "Send", topic, place),
          fired: { act: "Send", subject: topic, place: place },
        }
      }
    }

  pure def endedIt(s: State, place: int, started: bool): State =
    if (place < 0 or place >= PLACES) cleared(s)
    else if (s.children[place].act == "None") cleared(s)
    else {
      val child = s.children[place]
      {
        ...cleared(s), children: s.children.replaceAt(place, FREE),
        notice: if (started) s.notice else "Not_Started",
        answers: if (isAnswer(child.act)) s.answers.exclude(Set(child.subject)) else s.answers,
      }
    }

  var st: State
  var inp: Input
  // The state before the last step.
  var was: State

  pure val EMPTY: State = {
    phase: "Idle", act: "None", subject: NONE, notice: "None",
    children: List(FREE, FREE, FREE, FREE), fired: NOTHING, answers: Set(),
  }

  pure def blank(op: str): Input =
    {
      op: op, act: "None", subject: NONE, eligible: false, permitted: false,
      shown: false, offered: false, alone: false, bytes: 0, place: 0, started: false,
    }

  action init = all {
    st' = EMPTY,
    inp' = blank("init"),
    was' = EMPTY,
  }

  action drive(i: Input, after: State): bool = all {
    st' = after,
    inp' = i,
    was' = st,
  }

  action arm(act: str, subject: Subject, eligible: bool, permitted: bool): bool =
    drive({ ...blank("arm"), act: act, subject: subject, eligible: eligible, permitted: permitted },
      armIt(st, act, subject, eligible, permitted))

  action drawn(shown: bool): bool = drive({ ...blank("drawn"), shown: shown }, drawnIt(st, shown))

  action back = drive(blank("back"), backIt(st))

  action refreshed(offered: bool): bool =
    drive({ ...blank("refreshed"), offered: offered }, refreshedIt(st, offered))

  action confirm(alone: bool): bool = drive({ ...blank("confirm"), alone: alone }, confirmIt(st, alone))

  action send(topic: Subject, bytes: int, permitted: bool, alone: bool): bool =
    drive({ ...blank("send"), subject: topic, bytes: bytes, permitted: permitted, alone: alone },
      sendIt(st, topic, bytes, permitted, alone))

  action ended(place: int, started: bool): bool =
    drive({ ...blank("ended"), place: place, started: started }, endedIt(st, place, started))

  action step =
    nondet act = oneOf(Set("Cancel", "Approve", "Reject", "Answer_Yes", "Answer_No"))
    nondet id = oneOf(Set(1, 2))
    nondet stamp = oneOf(Set(1, 2))
    nondet flag = oneOf(Set(true, false))
    // Weighted so that traces reach a confirmation and a full table.
    nondet mostlyPick = oneOf(Set(1, 2, 3, 4))
    nondet otherPick = oneOf(Set(1, 2, 3, 4))
    nondet bytes = oneOf(Set(0, 1))
    nondet place = oneOf((-1).to(4))
    val mostly = mostlyPick > 1
    val other = otherPick > 1
    any {
      arm(act, { id: id, stamp: stamp }, mostly, other),
      arm(act, { id: id, stamp: stamp }, true, true),
      drawn(mostly),
      drawn(mostly),
      back,
      refreshed(mostly),
      confirm(mostly),
      confirm(mostly),
      send({ id: id, stamp: 0 }, bytes, mostly, other),
      ended(place, flag),
    }

  val confirmed = st.fired.act != "None" and st.fired.act != "Send" implies and {
    was.phase == "Ready", was.act == st.fired.act, was.subject == st.fired.subject, inp.alone,
  }

  val closedAfter = st.fired.act != "None" implies st.phase == "Idle"

  val idle = and {
    (st.phase == "Idle") == (st.act == "None"),
    (st.phase == "Idle") == (st.subject.id == 0),
  }

  val oneAnswer = and {
    0.to(PLACES - 1).forall(i => 0.to(PLACES - 1).forall(j =>
      (i != j and isAnswer(st.children[i].act) and isAnswer(st.children[j].act))
        implies st.children[i].subject != st.children[j].subject)),
    st.answers == answersOf(st.children),
  }

  val freshPlace = (isAnswer(st.fired.act) or st.fired.act == "Send") implies
    (st.fired.place >= 0 and was.children[st.fired.place].act == "None")

  // Ready comes from a painted whole prompt, or from a step that left it alone.
  val ready = st.phase == "Ready" implies ((inp.op == "drawn" and inp.shown) or was.phase == "Ready")

  val safe = and { confirmed, closedAfter, idle, oneAnswer, freshPlace, ready }

  run confirmBeforeDrawn_run = init
    .then(arm("Approve", { id: 1, stamp: 1 }, true, true))
    .then(confirm(true))
    .expect(and { st.fired.act == "None", st.phase == "Armed" })

  run drawnThenConfirm_run = init
    .then(arm("Cancel", { id: 2, stamp: 1 }, true, true))
    .then(drawn(true))
    .then(confirm(true))
    .expect(and { st.fired.act == "Cancel", st.phase == "Idle" })

  run repeatedConfirm_run = init
    .then(arm("Reject", { id: 1, stamp: 2 }, true, true))
    .then(drawn(true))
    .then(confirm(true))
    .expect(st.fired.act == "Reject")
    .then(confirm(true))
    .expect(st.fired.act == "None")

  run changedSubject_run = init
    .then(arm("Approve", { id: 1, stamp: 1 }, true, true))
    .then(drawn(true))
    .then(refreshed(false))
    .expect(and { st.phase == "Idle", st.notice == "Changed" })
    .then(confirm(true))
    .expect(st.fired.act == "None")

  run sameAnswerTwice_run = init
    .then(arm("Answer_Yes", { id: 1, stamp: 1 }, true, true))
    .then(drawn(true))
    .then(confirm(true))
    .expect(and { st.fired.act == "Answer_Yes", st.fired.place == 0 })
    .then(arm("Answer_No", { id: 1, stamp: 1 }, true, true))
    .expect(and { st.phase == "Idle", st.notice == "In_Progress" })

  run fifthChild_run = init
    .then(send({ id: 1, stamp: 0 }, 1, true, true))
    .then(send({ id: 1, stamp: 0 }, 1, true, true))
    .then(send({ id: 2, stamp: 0 }, 1, true, true))
    .then(send({ id: 2, stamp: 0 }, 1, true, true))
    .then(send({ id: 1, stamp: 0 }, 1, true, true))
    .expect(and { st.fired.act == "None", st.notice == "Full" })
    .then(ended(2, true))
    .then(send({ id: 1, stamp: 0 }, 1, true, true))
    .expect(st.fired.place == 2)

  run notAlone_run = init
    .then(arm("Approve", { id: 2, stamp: 2 }, true, true))
    .then(drawn(true))
    .then(confirm(false))
    .expect(and { st.fired.act == "None", st.phase == "Ready", st.notice == "Repeat_Key" })
}
