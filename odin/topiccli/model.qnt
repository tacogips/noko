// Independent finite model of the local topic command: one MainBot, two topics,
// two request identifiers, short histories, exact consent for every write, a
// cursor scoped to one bot and one topic, and a count of store calls. It never
// reads the implementation. odin/topiccli/replay turns each recorded input into
// real argv, runs the production parser and dispatcher against a real private
// store and compares every field below through fresh public reads. Admission is
// driven by a separate typed consumer of the real store, never by the CLI.
//
// Lifecycle numbers: 0 Active, 1 Paused, 2 Snoozed, 3 Settled, 4 Archived.
// Time is in units of 28800 ticks, so the 86400 tick snooze cap is 3 units.
// Bot 1 and bot 2 are two different MainBot identifiers. The first create binds.
// consent 0 is exact. 1 wrong profile, 2 wrong target, 3 wrong operation,
// 4 missing write switch, 5 missing expected version. Each must be refused with
// status Usage before any store call. A cursor is crossed when its bot differs
// from the explicit bot or its topic differs from the explicit topic.
// Settings numbers: 0 defaults (no node filter), 1 local only (empty
// allowlist), 2 named tag, node and workflow. Create and set-policy read the
// wanted settings from input a modulo 3.
module topiccli {
  type Event = { kind:str, rev:int, arg:int }
  type Topic = { present:bool, life:int, pinned:bool, rev:int, dl:int, last:int, timed:bool, title:int, pol:int, ev:List[Event] }
  type Receipt = { req:int, topic:int, rev:int }
  type State = { bot:int, ord:int, order:List[int], t:List[Topic], rc:List[Receipt], calls:int, pgn:int, pgc:int }
  type Input = { op:str, bot:int, topic:int, ktopic:int, rev:int, ord:int, a:int, b:int, req:int, title:int, consent:int, cbot:int, after:int, limit:int }
  type Out = { s:State, st:str }

  pure val blankT: Topic = { present:false, life:0, pinned:false, rev:0, dl:0, last:0, timed:false, title:0, pol:0, ev:List() }
  pure val blank: State = { bot:0, ord:0, order:List(), t:List(blankT, blankT), rc:List(), calls:0, pgn:0, pgc:0 }
  pure val noInput: Input = { op:"init", bot:1, topic:1, ktopic:0, rev:0, ord:0, a:0, b:0, req:0, title:0, consent:0, cbot:1, after:0, limit:1 }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, bot: int, topic: int, ktopic: int, rev: int, ord: int, a: int, b: int, req: int, title: int, consent: int, cbot: int, after: int, limit: int): Input =
    { op:op, bot:bot, topic:topic, ktopic:ktopic, rev:rev, ord:ord, a:a, b:b, req:req, title:title, consent:consent, cbot:cbot, after:after, limit:limit }

  pure def ok(s: State): Out = { s:s, st:"Ok" }
  pure def refuse(s: State, why: str): Out = { s:s, st:why }
  pure def movable(l: int): bool = l <= 2
  pure def isWrite(op: str): bool =
    op == "create" or op == "rename" or op == "reorder" or op == "pin" or op == "unpin" or op == "pause" or
    op == "snooze" or op == "resume" or op == "settle" or op == "archive" or op == "set-policy"
  // Page and call observations belong to the step that made them.
  pure def quiet(s: State): State = { ...s, pgn:0, pgc:0 }
  pure def core(s: State): State = { ...s, calls:0, pgn:0, pgc:0 }

  pure def pinCount(s: State): int = s.order.select(i => s.t[i-1].pinned).length()
  pure def idxOf(l: List[int], x: int): int =
    range(0, l.length()).foldl(-1, (acc, i) => if (acc < 0 and l[i] == x) i else acc)
  pure def without(l: List[int], x: int): List[int] = l.select(y => y != x)
  pure def insertAt(l: List[int], k: int, x: int): List[int] =
    l.slice(0, k).append(x).concat(l.slice(k, l.length()))
  pure def moveTo(l: List[int], x: int, k: int): List[int] = insertAt(without(l, x), k, x)
  pure def titleTaken(s: State, title: int, skip: int): bool =
    1.to(2).exists(i => i != skip and s.t[i-1].present and s.t[i-1].title == title)

  // Bump the target's revision once and append one event carrying the new one.
  pure def edited(s: State, a: Input, t: Topic, kind: str, arg: int): State = {
    val bumped = { ...t, rev:t.rev + 1 }
    { ...s, t:s.t.replaceAt(a.topic - 1, { ...bumped, ev:bumped.ev.append({ kind:kind, rev:bumped.rev, arg:arg }) }) }
  }

  pure def doCreate(s: State, a: Input): Out =
    if (s.bot != 0 and s.bot != a.bot) refuse(s, "Wrong_Bot")
    else if (a.ord != s.ord) refuse(s, "Stale_Order")
    else if (s.t[a.topic-1].present or titleTaken(s, a.title, 0)) refuse(s, "Duplicate")
    else {
      val t = { present:true, life:0, pinned:false, rev:1, dl:0, last:0, timed:false, title:a.title, pol:a.a % 3,
                ev:List({ kind:"Created", rev:1, arg:0 }) }
      ok({ ...s, bot:a.bot, ord:s.ord + 1, order:s.order.append(a.topic), t:s.t.replaceAt(a.topic - 1, t) })
    }

  pure def doRename(s: State, a: Input, t: Topic): Out =
    if (not(movable(t.life))) refuse(s, "Illegal_Transition")
    else if (a.title == t.title) refuse(s, "No_Op")
    else if (titleTaken(s, a.title, a.topic)) refuse(s, "Duplicate")
    else ok(edited(s, a, { ...t, title:a.title }, "Renamed", 0))

  pure def doReorder(s: State, a: Input, t: Topic): Out = {
    val pins = pinCount(s)
    val lo = if (t.pinned) 0 else pins
    val span = if (t.pinned) pins else s.order.length() - pins
    if (not(movable(t.life))) refuse(s, "Illegal_Transition")
    else if (a.ord != s.ord) refuse(s, "Stale_Order")
    else if (a.a >= span) refuse(s, "Invalid")
    else if (lo + a.a == idxOf(s.order, a.topic)) refuse(s, "No_Op")
    else {
      val e = edited(s, a, t, "Reordered", a.a)
      ok({ ...e, ord:s.ord + 1, order:moveTo(s.order, a.topic, lo + a.a) })
    }
  }

  pure def doPin(s: State, a: Input, t: Topic): Out =
    if (not(movable(t.life))) refuse(s, "Illegal_Transition")
    else if (a.ord != s.ord) refuse(s, "Stale_Order")
    else if (t.pinned) refuse(s, "No_Op")
    else {
      val e = edited(s, a, { ...t, pinned:true }, "Pinned", 0)
      ok({ ...e, ord:s.ord + 1, order:moveTo(s.order, a.topic, pinCount(s)) })
    }

  pure def doUnpin(s: State, a: Input, t: Topic): Out =
    if (not(movable(t.life))) refuse(s, "Illegal_Transition")
    else if (a.ord != s.ord) refuse(s, "Stale_Order")
    else if (not(t.pinned)) refuse(s, "No_Op")
    else {
      val e = edited(s, a, { ...t, pinned:false }, "Unpinned", 0)
      ok({ ...e, ord:s.ord + 1, order:moveTo(s.order, a.topic, s.order.length() - 1) })
    }

  pure def doSnooze(s: State, a: Input, t: Topic): Out =
    if (t.life != 0) refuse(s, "Illegal_Transition")
    else if (a.b <= a.a or a.b - a.a > 3) refuse(s, "Bad_Deadline")
    else if (t.timed and a.a < t.last) refuse(s, "Clock_Regressed")
    else ok(edited(s, a, { ...t, life:2, dl:a.b, last:a.a, timed:true }, "Snoozed", a.b))

  pure def doResume(s: State, a: Input, t: Topic): Out =
    if (t.life == 1) ok(edited(s, a, { ...t, life:0 }, "Resumed", a.a))
    else if (t.life == 2) {
      if (t.timed and a.a < t.last) refuse(s, "Clock_Regressed")
      else if (a.a < t.dl) refuse(s, "Not_Due")
      else ok(edited(s, a, { ...t, life:0, dl:0, last:a.a, timed:true }, "Resumed", a.a))
    } else refuse(s, "Illegal_Transition")

  pure def doSetPolicy(s: State, a: Input, t: Topic): Out =
    if (not(movable(t.life))) refuse(s, "Illegal_Transition")
    else if (a.a % 3 == t.pol) refuse(s, "No_Op")
    else ok(edited(s, a, { ...t, pol:a.a % 3 }, "Policy_Set", 0))

  pure def doEdit(s: State, a: Input): Out = {
    val t = s.t[a.topic-1]
    if (a.op == "rename") doRename(s, a, t)
    else if (a.op == "set-policy") doSetPolicy(s, a, t)
    else if (a.op == "reorder") doReorder(s, a, t)
    else if (a.op == "pin") doPin(s, a, t)
    else if (a.op == "unpin") doUnpin(s, a, t)
    else if (a.op == "pause") {
      if (t.life != 0) refuse(s, "Illegal_Transition") else ok(edited(s, a, { ...t, life:1 }, "Paused", 0))
    }
    else if (a.op == "snooze") doSnooze(s, a, t)
    else if (a.op == "resume") doResume(s, a, t)
    else if (a.op == "settle") {
      if (not(movable(t.life))) refuse(s, "Illegal_Transition")
      else ok(edited(s, a, { ...t, life:3, dl:0 }, "Settled", 0))
    }
    else if (a.op == "archive") {
      if (t.life == 4) refuse(s, "Illegal_Transition") else ok(edited(s, a, { ...t, life:4, dl:0 }, "Archived", 0))
    }
    else refuse(s, "Invalid")
  }

  // Store side of one CLI write, after exact consent: scope, presence, revision.
  pure def execWrite(s: State, a: Input): Out =
    if (a.op == "create") doCreate(s, a)
    else if (s.bot == 0) refuse(s, "Missing")
    else if (s.bot != a.bot) refuse(s, "Wrong_Bot")
    else if (not(s.t[a.topic-1].present)) refuse(s, "Missing")
    else if (a.rev != s.t[a.topic-1].rev) refuse(s, "Stale")
    else doEdit(s, a)

  // Scope, presence, revision and Active in that order, then the receipt table.
  pure def doAdmit(s: State, a: Input): Out = {
    val t = s.t[a.topic-1]
    val seen = s.rc.select(r => r.req == a.req)
    if (a.rev != t.rev) refuse(s, "Stale")
    else if (t.life != 0) refuse(s, "Not_Active")
    else if (seen.length() > 0) {
      if (seen[0].topic == a.topic and seen[0].rev == a.rev) ok(s) else refuse(s, "Conflict")
    }
    else {
      // Admission records evidence only: revision stays, the event keeps it.
      val kept = { ...t, ev:t.ev.append({ kind:"Admitted", rev:t.rev, arg:a.req }) }
      ok({ ...s, t:s.t.replaceAt(a.topic - 1, kept), rc:s.rc.append({ req:a.req, topic:a.topic, rev:a.rev }) })
    }
  }

  pure def execAdmit(s: State, a: Input): Out =
    if (a.req == 0) refuse(s, "Invalid")
    else if (s.bot == 0) refuse(s, "Missing")
    else if (s.bot != a.bot) refuse(s, "Wrong_Bot")
    else if (a.ktopic != 0 and a.ktopic != a.topic) refuse(s, "Scope_Mismatch")
    else if (not(s.t[a.topic-1].present)) refuse(s, "Missing")
    else doAdmit(s, a)

  // One page of retained events after a scoped cursor. The history never
  // exceeds 32 events inside the model so a cursor cannot expire here.
  pure def doActivity(s: State, a: Input): Out =
    if (s.bot == 0) refuse(s, "Missing")
    else if (s.bot != a.bot) refuse(s, "Wrong_Bot")
    else if (not(s.t[a.topic-1].present)) refuse(s, "Missing")
    else {
      val total = s.t[a.topic-1].ev.length()
      if (a.after > total) refuse(s, "Cursor_Future")
      else {
        val left = total - a.after
        val n = if (left < a.limit) left else a.limit
        ok({ ...s, pgn:n, pgc:a.after + n })
      }
    }

  pure def writeUsage(a: Input): bool =
    a.consent != 0 or (a.op == "create" and a.rev != 0)
  pure def cursorCrossed(a: Input): bool =
    a.cbot != a.bot or (a.ktopic != 0 and a.ktopic != a.topic)

  pure def advance(s: State, a: Input): Out =
    if (a.op == "reopen") ok(quiet(s))
    else if (a.op == "admit") {
      val r = execAdmit(s, a)
      { s:quiet(r.s), st:r.st }
    }
    else if (a.op == "activity") {
      if (cursorCrossed(a)) refuse(quiet(s), "Usage")
      else doActivity({ ...quiet(s), calls:s.calls + 1 }, a)
    }
    else if (writeUsage(a)) refuse(quiet(s), "Usage")
    else {
      val r = execWrite({ ...quiet(s), calls:s.calls + 1 }, a)
      r
    }

  action init = all {
    cur' = blank, prev' = blank, inp' = noInput, status' = "Ok"
  }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  action step = {
    nondet k = 0.to(17).oneOf()
    nondet i = 1.to(2).oneOf()
    nondet x = 0.to(4).oneOf()
    nondet y = 0.to(4).oneOf()
    nondet noise = 0.to(29).oneOf()
    val op = if (k < 2) "create" else if (k == 2) "rename" else if (k == 3) "reorder"
      else if (k == 4) "pin" else if (k == 5) "unpin" else if (k == 6) "pause"
      else if (k == 7) "resume" else if (k == 8) "snooze" else if (k == 9) "settle"
      else if (k == 10) "archive" else if (k < 13) "admit" else if (k < 15) "activity"
      else if (k < 17) "set-policy" else "reopen"
    val rev = if (op == "create") (if (noise == 0) 1 else 0)
      else if (noise == 0) cur.t[i-1].rev + 1 else cur.t[i-1].rev
    val ord = if (noise == 1) cur.ord + 1 else cur.ord
    val bot = if (noise == 2) 2 else 1
    val kt = if (noise == 3 and op != "create") 3 - i else 0
    val consent = if (noise >= 4 and noise <= 8) noise - 3 else 0
    val cbot = if (noise == 9) 3 - bot else bot
    val req = if (noise == 10) 0 else 1 + (x % 2)
    act(mk(op, bot, i, kt, rev, ord, x, y, req, 1 + (y % 3), consent, cbot, x, 1 + (y % 3)))
  }

  pure def uniq(l: List[int]): bool =
    range(0, l.length()).foldl(true, (b, i) =>
      b and range(0, l.length()).foldl(true, (c, j) => c and (i == j or l[i] != l[j])))
  pure def isPinned(s: State, i: int): bool = s.t[i-1].pinned
  pure def orderOk(s: State): bool = and {
    s.order.foldl(true, (b, i) => b and s.t[i-1].present),
    uniq(s.order),
    s.order.length() == 1.to(2).filter(i => s.t[i-1].present).size(),
    s.order.length() < 2 or range(0, s.order.length() - 1).foldl(true,
      (b, k) => b and not(not(isPinned(s, s.order[k])) and isPinned(s, s.order[k+1])))
  }
  pure def topicOk(s: State, i: int): bool = {
    val t = s.t[i-1]
    and {
      t.ev.length() == t.rev + t.ev.select(e => e.kind == "Admitted").length(),
      t.present implies (t.ev.length() > 0 and t.ev[t.ev.length() - 1].rev == t.rev),
      (t.life == 2) == (t.dl > 0),
      s.bot != 0 or not(t.present),
      t.present or t.pol == 0
    }
  }

  val safe = and {
    orderOk(cur),
    1.to(2).forall(i => topicOk(cur, i)),
    // A receipt at the topic's current revision means the topic is Active.
    cur.rc.foldl(true, (b, r) => b and (r.rev != cur.t[r.topic-1].rev or cur.t[r.topic-1].life == 0)),
    cur.rc.foldl(true, (b, r) => b and r.rev <= cur.t[r.topic-1].rev and r.req > 0),
    uniq(cur.rc.foldl(List(), (l, r) => l.append(r.req))),
    1.to(2).forall(i => cur.t[i-1].rev >= prev.t[i-1].rev),
    cur.calls >= prev.calls and cur.calls <= prev.calls + 1,
    // A refusal changes no policy, whatever it counted.
    status == "Ok" or core(cur) == core(prev),
    // Missing or wrong consent and a crossed cursor never reach the store.
    status != "Usage" or (cur.calls == prev.calls and core(cur) == core(prev) and cur.pgn == 0),
    (isWrite(inp.op) and inp.op != "init" and inp.consent != 0) implies (status == "Usage" and cur.calls == prev.calls),
    (inp.op == "activity" and cursorCrossed(inp)) implies (status == "Usage" and cur.calls == prev.calls and cur.pgn == 0),
    // A page never reports more than the limit and only a successful read has one.
    cur.pgn <= 3,
    cur.pgn == 0 or status == "Ok",
    // A request for one topic never touches the other topic's timeline.
    status != "Ok" or inp.op == "reopen" or inp.op == "init" or inp.op == "activity" or cur.t[2 - inp.topic] == prev.t[2 - inp.topic]
  }

  action first = init.then(act(mk("create", 1, 1, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
  action two = first.then(act(mk("create", 1, 2, 0, 0, 1, 0, 0, 0, 2, 0, 1, 0, 1)))

  run wrong_consent_run = first.then(act(mk("pause", 1, 1, 0, 1, 0, 0, 0, 0, 1, 1, 1, 0, 1)))
    .expect(safe and status == "Usage" and cur.calls == prev.calls and cur.t[0].life == 0)
    .then(act(mk("pause", 1, 1, 0, 1, 0, 0, 0, 0, 1, 2, 1, 0, 1)))
    .expect(safe and status == "Usage" and cur.t[0].life == 0)
    .then(act(mk("pause", 1, 1, 0, 1, 0, 0, 0, 0, 1, 3, 1, 0, 1)))
    .expect(safe and status == "Usage" and cur.t[0].life == 0)
    .then(act(mk("pause", 1, 1, 0, 1, 0, 0, 0, 0, 1, 4, 1, 0, 1)))
    .expect(safe and status == "Usage" and cur.t[0].life == 0)
    .then(act(mk("pause", 1, 1, 0, 1, 0, 0, 0, 0, 1, 5, 1, 0, 1)))
    .expect(safe and status == "Usage" and cur.t[0].life == 0 and cur.t[0].rev == 1)
    .then(act(mk("create", 1, 2, 0, 1, 1, 0, 0, 0, 2, 0, 1, 0, 1)))
    .expect(safe and status == "Usage" and not(cur.t[1].present))
    .then(act(mk("pause", 1, 1, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.t[0].life == 1 and cur.t[0].rev == 2)
  run crossed_cursor_run = two.then(act(mk("activity", 1, 1, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 3)))
    .expect(safe and status == "Ok" and cur.pgn == 1 and cur.pgc == 1)
    .then(act(mk("activity", 1, 1, 0, 0, 0, 0, 0, 0, 1, 0, 2, 0, 3)))
    .expect(safe and status == "Usage" and cur.pgn == 0 and cur.calls == prev.calls)
    .then(act(mk("activity", 1, 1, 2, 0, 0, 0, 0, 0, 1, 0, 1, 0, 3)))
    .expect(safe and status == "Usage" and cur.pgn == 0 and cur.calls == prev.calls)
    .then(act(mk("activity", 1, 2, 1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 3)))
    .expect(safe and status == "Usage" and cur.calls == prev.calls)
    .then(act(mk("activity", 2, 1, 0, 0, 0, 0, 0, 0, 1, 0, 2, 0, 3)))
    .expect(safe and status == "Wrong_Bot" and cur.pgn == 0)
    .then(act(mk("activity", 1, 1, 0, 0, 0, 2, 0, 0, 1, 0, 1, 2, 3)))
    .expect(safe and status == "Cursor_Future" and cur.pgn == 0)
  run activity_pages_run = first.then(act(mk("rename", 1, 1, 0, 1, 0, 0, 0, 0, 2, 0, 1, 0, 1)))
    .then(act(mk("pause", 1, 1, 0, 2, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .then(act(mk("activity", 1, 1, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 2)))
    .expect(safe and status == "Ok" and cur.pgn == 2 and cur.pgc == 2)
    .then(act(mk("activity", 1, 1, 0, 0, 0, 2, 0, 0, 1, 0, 1, 2, 2)))
    .expect(safe and status == "Ok" and cur.pgn == 1 and cur.pgc == 3)
    .then(act(mk("activity", 1, 1, 0, 0, 0, 3, 0, 0, 1, 0, 1, 3, 2)))
    .expect(safe and status == "Ok" and cur.pgn == 0 and cur.pgc == 3)
  run stale_edit_run = first.then(act(mk("rename", 1, 1, 0, 0, 0, 0, 0, 0, 2, 0, 1, 0, 1)))
    .expect(safe and status == "Stale" and core(cur) == core(prev) and cur.calls == prev.calls + 1)
    .then(act(mk("rename", 1, 1, 0, 1, 0, 0, 0, 0, 2, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.t[0].rev == 2 and cur.t[0].title == 2)
    .then(act(mk("rename", 1, 1, 0, 1, 0, 0, 0, 0, 3, 0, 1, 0, 1)))
    .expect(safe and status == "Stale" and cur.t[0].title == 2)
  run competing_order_run = two.then(act(mk("reorder", 1, 2, 0, 1, 2, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.order == List(2, 1) and cur.ord == 3)
    .then(act(mk("pin", 1, 1, 0, 1, 2, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Stale_Order" and cur.order == List(2, 1) and cur.ord == 3)
    .then(act(mk("pin", 1, 1, 0, 1, 3, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.order == List(1, 2) and cur.ord == 4)
    .then(act(mk("unpin", 1, 1, 0, 2, 3, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Stale_Order" and cur.order == List(1, 2))
  run pause_before_admit_run = first.then(act(mk("pause", 1, 1, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .then(act(mk("admit", 1, 1, 0, 1, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Stale" and cur.rc.length() == 0)
    .then(act(mk("admit", 1, 1, 0, 2, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Not_Active" and cur.rc.length() == 0)
  run admit_before_pause_run = first.then(act(mk("admit", 1, 1, 0, 1, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.rc.length() == 1 and cur.calls == prev.calls)
    .then(act(mk("pause", 1, 1, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.rc.length() == 1 and cur.rc[0].rev != cur.t[0].rev)
    .then(act(mk("resume", 1, 1, 0, 2, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .then(act(mk("admit", 1, 1, 0, 1, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Stale" and cur.rc.length() == 1)
  run exact_resume_run = first.then(act(mk("snooze", 1, 1, 0, 1, 0, 1, 3, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.t[0].life == 2 and cur.t[0].dl == 3)
    .then(act(mk("resume", 1, 1, 0, 2, 0, 2, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Not_Due" and core(cur) == core(prev))
    .then(act(mk("resume", 1, 1, 0, 2, 0, 3, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.t[0].life == 0 and cur.t[0].dl == 0)
    .then(act(mk("snooze", 1, 1, 0, 3, 0, 2, 3, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Clock_Regressed" and cur.t[0].life == 0)
  run snooze_bounds_run = first.then(act(mk("snooze", 1, 1, 0, 1, 0, 1, 5, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Bad_Deadline" and core(cur) == core(prev))
    .then(act(mk("snooze", 1, 1, 0, 1, 0, 2, 2, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Bad_Deadline")
    .then(act(mk("snooze", 1, 1, 0, 1, 0, 1, 4, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok")
  run bot_run = first.then(act(mk("pause", 2, 1, 0, 1, 0, 0, 0, 0, 1, 0, 2, 0, 1)))
    .expect(safe and status == "Wrong_Bot" and core(cur) == core(prev))
    .then(act(mk("create", 2, 2, 0, 0, 1, 0, 0, 0, 2, 0, 2, 0, 1)))
    .expect(safe and status == "Wrong_Bot" and not(cur.t[1].present))
    .then(act(mk("pause", 1, 2, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Missing")
  run lifecycle_run = first.then(act(mk("settle", 1, 1, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .then(act(mk("pause", 1, 1, 0, 2, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Illegal_Transition")
    .then(act(mk("archive", 1, 1, 0, 2, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .then(act(mk("rename", 1, 1, 0, 3, 0, 0, 0, 0, 2, 0, 1, 0, 1)))
    .expect(safe and status == "Illegal_Transition" and cur.t[0].life == 4)
    .then(act(mk("admit", 1, 1, 0, 3, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Not_Active" and cur.rc.length() == 0)
  run duplicate_request_run = two.then(act(mk("admit", 1, 1, 0, 1, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .then(act(mk("admit", 1, 1, 0, 1, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.rc.length() == 1)
    .then(act(mk("admit", 1, 2, 0, 1, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Conflict")
    .then(act(mk("admit", 1, 2, 1, 1, 0, 0, 0, 2, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Scope_Mismatch")
  // Absent, then empty, then named, then reset, with one revision each.
  run settings_run = first.then(act(mk("set-policy", 1, 1, 0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.t[0].pol == 1 and cur.t[0].rev == 2)
    .then(act(mk("set-policy", 1, 1, 0, 2, 0, 1, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "No_Op" and core(cur) == core(prev))
    .then(act(mk("set-policy", 1, 1, 0, 2, 0, 2, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.t[0].pol == 2 and cur.t[0].rev == 3)
    .then(act(mk("reopen", 1, 1, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and cur.t[0].pol == 2)
    .then(act(mk("set-policy", 1, 1, 0, 3, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.t[0].pol == 0 and cur.t[0].rev == 4)
    .then(act(mk("create", 1, 2, 0, 0, 1, 1, 0, 0, 2, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.t[1].pol == 1)
  run stale_settings_run = first.then(act(mk("set-policy", 1, 1, 0, 1, 0, 2, 0, 0, 1, 0, 1, 0, 1)))
    .then(act(mk("set-policy", 1, 1, 0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Stale" and cur.t[0].pol == 2 and cur.t[0].rev == 2)
  run archived_settings_run = first.then(act(mk("archive", 1, 1, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .then(act(mk("set-policy", 1, 1, 0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Stale" and cur.t[0].life == 4)
    .then(act(mk("set-policy", 1, 1, 0, 2, 0, 1, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Illegal_Transition" and cur.t[0].pol == 0)
  run settings_before_admit_run = first.then(act(mk("set-policy", 1, 1, 0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1)))
    .then(act(mk("admit", 1, 1, 0, 1, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Stale" and cur.rc.length() == 0)
  run admit_before_settings_run = first.then(act(mk("admit", 1, 1, 0, 1, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .then(act(mk("set-policy", 1, 1, 0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1)))
    .then(act(mk("set-policy", 1, 1, 0, 2, 0, 0, 0, 0, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Ok" and cur.t[0].pol == 0 and cur.rc.length() == 1 and cur.rc[0].rev != cur.t[0].rev)
    .then(act(mk("admit", 1, 1, 0, 1, 0, 0, 0, 1, 1, 0, 1, 0, 1)))
    .expect(safe and status == "Stale" and cur.rc.length() == 1)
}
