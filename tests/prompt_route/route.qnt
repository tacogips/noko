// The whole prompt route of one monitored tool-free agent: one parent and at
// most one repair. See docs/migration/noko-prompt-route.md. cur holds only what
// the replay observes from production. aux is model bookkeeping that check.py
// removes before replay. Frame sizes are the F_* constants, which corpus.py
// recomputes from the independent turns oracle.
module route {
  type Input = {
    op: str, plan: int, text: int, b: int, steps: int, ceil: int, reps: int,
    id: int, head: int, renew: int, grant: int, key: int, clock: int, boot: int,
    owner: int, cancel: int, revoked: int, consent: int, cut: int, worker: int,
    probe: int
  }
  type State = {
    reason: str, status: str, deny: str, repair: str, class: str, event: str,
    recovery: str, terminal: str, outcome: str, phase: int, rev: int,
    engine: int, parkRev: int, retryRev: int, parent: int, successor: int,
    keyed: int, size: int, succSize: int, body: int, succBody: int, used: int,
    charged: int, limit: int, allowance: int, launches: int, intent: int,
    blocked: int, unknown: int, right: int, issues: int, turn: int, cont: int,
    open: int, mSize: int, mLine: int, probeLimit: int
  }
  type Aux = {
    plan: int, b: int, steps: int, ceil: int, reps: int, rejection: int,
    claimed: bool, over: bool, dispatched: bool, started: int, succDispatched: bool,
    succStarted: int, obs: int, fenced: bool, host: int, dead: bool,
    r0: int, r1: int, acked: int, savedId: int, savedHead: int, savedText: int,
    savedRenew: int, savedConsent: int
  }
  type Decision = { s: State, a: Aux }

  var cur: State
  var inp: Input
  var aux: Aux

  pure val F_P0 = 215
  pure val F_P1 = 173
  pure val F_GOOD = 127
  pure val F_O_GOOD = 161
  pure val F_R_GOOD = 163
  pure val F_SMALL = 82
  pure val F_O_SMALL = 116
  pure val F_R_SMALL = 118
  pure val F_GROWN = 320
  pure val F_O_GROWN = 354
  pure val F_R_GROWN = 356
  pure val F_OTHER = 82
  pure val F_O_OTHER = 116
  pure val F_R_OTHER = 118
  pure val F_R_EQUAL = 215
  pure val F_O_EQUAL = 215
  pure val RAW_P0 = 122
  pure val RAW_GROWN = 40
  pure val DEADLINE = 600000
  pure val TURN_CAP = 300000

  pure val none: Input = {
    op: "none", plan: 0, text: 0, b: 0, steps: 0, ceil: 0, reps: 0, id: 0,
    head: 0, renew: 0, grant: 0, key: 0, clock: 0, boot: 0, owner: 0, cancel: 0,
    revoked: 0, consent: 1, cut: 0, worker: 0, probe: 0
  }

  // Text codes: 1 parent text, 2 plain parent, 3 good, 4 small, 5 grown,
  // 6 equal under refusal, 7 equal under overflow, 8 other.
  pure def parentSize(plan: int): int = if (plan == 0) F_P0 else F_P1

  // Assembled frame size. rej 0 is unassembled, 1 overflow, 2 refusal.
  pure def frameOf(t: int, rej: int): int =
    if (t == 1) (if (rej == 0) F_P0 else if (rej == 1) 249 else 251)
    else if (t == 2) (if (rej == 0) F_P1 else if (rej == 1) 207 else 209)
    else if (t == 3) (if (rej == 0) F_GOOD else if (rej == 1) F_O_GOOD else F_R_GOOD)
    else if (t == 4) (if (rej == 0) F_SMALL else if (rej == 1) F_O_SMALL else F_R_SMALL)
    else if (t == 5) (if (rej == 0) F_GROWN else if (rej == 1) F_O_GROWN else F_R_GROWN)
    else if (t == 6) (if (rej == 1) 213 else F_R_EQUAL)
    else if (t == 7) (if (rej == 2) 217 else F_O_EQUAL)
    else (if (rej == 0) F_OTHER else if (rej == 1) F_O_OTHER else F_R_OTHER)

  // Raw byte counts, only meaningful as the contrast with the framed count.
  pure def limitOf(i: int): int =
    if (i == 0) F_P0 else if (i == 1) F_P0 - 1 else if (i == 2) F_P0 + 1
    else if (i == 3) F_O_GOOD else if (i == 4) F_O_GOOD - 1
    else if (i == 5) F_O_GOOD + 1 else 4000

  pure val zero: State = {
    reason: "None", status: "None", deny: "None", repair: "None", class: "None",
    event: "None", recovery: "None", terminal: "None", outcome: "None",
    phase: 0, rev: 0, engine: 0, parkRev: 0, retryRev: 0, parent: 0,
    successor: 0, keyed: 1, size: 0, succSize: 0, body: 0, succBody: 0, used: 0,
    charged: 0, limit: 0, allowance: 0, launches: 0, intent: 0, blocked: 0,
    unknown: 0, right: 0, issues: 0, turn: 0, cont: 1, open: 0, mSize: 0,
    mLine: 0, probeLimit: 0
  }
  pure val auxZero: Aux = {
    plan: 0, b: 0, steps: 4, ceil: 6, reps: 1, rejection: 0, claimed: false,
    over: false, dispatched: false, started: 0, succDispatched: false,
    succStarted: 0, obs: -1, fenced: false, host: 0, dead: false, r0: 0, r1: 0,
    acked: 0, savedId: 0, savedHead: 0, savedText: 0, savedRenew: 0,
    savedConsent: 1
  }

  pure def setup(i: Input): Decision = {
    s: { ...zero, status: "Prepared", event: "Reserve", rev: 5, engine: 1,
         used: 2, limit: i.steps, open: 1 },
    a: { ...auxZero, plan: i.plan, b: limitOf(i.b), steps: i.steps,
         ceil: i.ceil, reps: i.reps, host: 1 }
  }

  // Derived observations.
  pure def settle(d: Decision): Decision = {
    s: { ...d.s,
         open: d.a.host,
         unknown: (if (d.a.dead) 1 else 0),
         blocked: (if (d.a.fenced and d.s.phase == 2 and not(d.a.succDispatched)) 1 else 0),
         right: (if (d.s.phase == 2) d.a.r1 else d.a.r0) },
    a: d.a
  }

  pure def clear(s: State): State =
    { ...s, reason: "None", status: "None", deny: "None", repair: "None",
      class: "None", event: "None", outcome: "None", turn: 0, mSize: 0,
      mLine: 0, probeLimit: 0 }

  pure def crash(d: Decision): Decision =
    { s: d.s, a: { ...d.a, host: 0, fenced: true, dead: false, r0: 0, r1: 0, acked: 0 } }

  // A committed or failed publication. pre is unchanged history, post the
  // acknowledged successor. cut: 1 failed before selection, 2 reply dropped
  // after selection, 3 indeterminate rename.
  pure def publish(pre: Decision, post: Decision, cut: int): Decision =
    if (cut == 0) post
    else if (cut == 1) { s: { ...pre.s, reason: "IO", status: "Prepared" }, a: pre.a }
    else if (cut == 2) crash({ s: { ...post.s, reason: "None", status: "Dropped",
                                    deny: "None", event: "None" }, a: post.a })
    else { s: { ...pre.s, reason: "Unknown_Commit", status: "Prepared" },
           a: { ...pre.a, dead: true } }

  pure def keeping(d: Decision, s: State): Decision = { s: s, a: d.a }
  pure def status(d: Decision, st: str): Decision = { s: { ...d.s, status: st }, a: d.a }

  // A clock fault substitutes one safety record that closes the run.
  pure def safety(d: Decision, cancelled: bool): Decision = {
    s: { ...d.s, status: "Prepared", rev: d.s.rev + 1,
         event: (if (cancelled) "Stop" else "Poll"),
         terminal: (if (cancelled) "Cancelled" else "Timeout") },
    a: d.a
  }

  pure def isStale(d: Decision, i: Input): bool =
    i.key == 1 or i.key == 2 or (i.key == 3 and d.s.phase == 2)

  pure def attemptNow(d: Decision): int = if (d.s.phase == 2) 3 else 2

  pure def dispatch(d: Decision, i: Input): Decision = {
    val succ = d.s.phase == 2
    val ready = not(isStale(d, i)) and
      (if (succ) not(d.a.succDispatched) else d.s.phase == 0 and not(d.a.claimed))
    if (d.s.terminal != "None") status(d, "Frozen")
    else if (not(ready)) status(d, "Stale")
    else if (i.clock == 1 or i.clock == 2) safety(d, false)
    else if (d.a.fenced) keeping(d, { ...d.s, status: "Prepared", reason: "Invalid" })
    else {
      val frameSize = if (succ) d.s.succSize else parentSize(d.a.plan)
      val over = not(succ) and frameSize > d.a.b
      val launch = not(over)
      val s1 = { ...d.s, status: "Prepared", event: "Dispatch", rev: d.s.rev + 1,
        engine: d.s.engine + 1,
        recovery: (if (over) "Applied/Local_Overflow" else "Applied/None"),
        size: (if (succ) d.s.size else frameSize),
        body: (if (succ) d.s.body else d.a.plan + 1),
        allowance: (if (succ) d.s.allowance + 1 else d.s.allowance) }
      val a1 = { ...d.a, claimed: true,
        over: (if (succ) d.a.over else over),
        dispatched: true,
        succDispatched: (if (succ) true else d.a.succDispatched),
        acked: (if (launch and i.cut == 0) attemptNow(d) else d.a.acked) }
      publish(d, { s: s1, a: a1 }, i.cut)
    }
  }

  pure def start(d: Decision, i: Input): Decision = {
    val succ = d.s.phase == 2
    val running = not(isStale(d, i)) and
      (if (succ) d.a.succDispatched else d.s.phase == 0 and d.a.dispatched)
    if (d.s.terminal != "None") status(d, "Frozen")
    else if (not(running)) status(d, "Stale")
    else if (not(succ) and d.a.over) keeping(d, { ...d.s, status: "Prepared", deny: "Engine" })
    else if (d.a.fenced) keeping(d, { ...d.s, status: "Prepared", reason: "Invalid" })
    else publish(d, {
      s: { ...d.s, status: "Prepared", event: "Progress", rev: d.s.rev + 1,
           engine: d.s.engine + 1, recovery: "Applied/None", launches: d.s.launches + 1 },
      a: { ...d.a,
           started: (if (succ) d.a.started else 1),
           succStarted: (if (succ) 1 else d.a.succStarted) }
    }, i.cut)
  }

  pure def issue(d: Decision, i: Input): Decision = {
    val slot = if (d.s.phase == 2) d.a.r1 else d.a.r0
    val elapsed = if (i.clock == 0) 100 else if (i.clock == 3) DEADLINE - 1
      else if (i.clock == 4) 400000 else DEADLINE
    val allowed = d.a.acked == attemptNow(d) and d.s.terminal == "None" and
      not(d.a.dead) and i.owner == 0 and i.revoked == 0 and i.cancel == 0 and
      i.clock != 1 and i.clock != 2 and i.key == 0 and i.grant == 0
    val turn = if (DEADLINE - elapsed < TURN_CAP) DEADLINE - elapsed else TURN_CAP
    if (allowed and slot == 0)
      { s: { ...d.s, status: "Issued", turn: turn, issues: d.s.issues + 1 },
        a: (if (d.s.phase == 2) { ...d.a, r1: 1 } else { ...d.a, r0: 1 }) }
    else status(d, "Denied")
  }

  // worker: 0 clean refusal, 1 truncation, 2 refusal with failed cleanup,
  // 3 success, 4 refusal with unknown outcome, 5 stalled and stopped.
  pure def outcomeName(w: int): str =
    if (w == 0 or w == 1 or w == 2 or w == 4) "Refused/Unknown"
    else if (w == 3) "Success/None_Outstanding"
    else "Cancelled/Unknown"

  pure def join(d: Decision, i: Input): Decision = {
    val slot = if (d.s.phase == 2) d.a.r1 else d.a.r0
    if (slot != 1) status(d, "Idle")
    else { s: { ...d.s, status: "Joined", outcome: outcomeName(i.worker) },
           a: (if (d.s.phase == 2) { ...d.a, r1: 2, obs: i.worker }
               else { ...d.a, r0: 2, obs: i.worker }) }
  }

  // worker overrides the joined observation: 1 not joined, 2 unknown effects.
  pure def reject(d: Decision, i: Input): Decision = {
    val running = not(isStale(d, i)) and d.s.phase == 0 and d.a.dispatched
    val refusal = not(d.a.over)
    if (d.s.terminal != "None") status(d, "Frozen")
    else if (not(running)) status(d, "Stale")
    else if (refusal and (d.a.obs != 0 or i.worker != 0 or d.a.started != 1))
      keeping(d, { ...d.s, status: "Prepared", deny: "Facts" })
    else if (d.a.fenced) keeping(d, { ...d.s, status: "Prepared", reason: "Invalid" })
    else publish(d, {
      s: { ...d.s, status: "Prepared", event: "Prompt_Reject", rev: d.s.rev + 1,
           parkRev: d.s.rev + 1, phase: 1, parent: 2,
           engine: (if (refusal) d.s.engine + 1 else d.s.engine),
           recovery: (if (refusal) "Applied/Provider_Overflow" else d.s.recovery) },
      a: { ...d.a, rejection: (if (refusal) 2 else 1), obs: -1 }
    }, i.cut)
  }

  pure def complete(d: Decision, i: Input): Decision = {
    val succ = d.s.phase == 2
    val running = not(isStale(d, i)) and
      (if (succ) d.a.succDispatched else d.s.phase == 0 and d.a.dispatched)
    val w = if (i.worker == 1 or d.a.obs == -1) 3 else d.a.obs
    if (d.s.terminal != "None") status(d, "Frozen")
    else if (not(running)) status(d, "Stale")
    else if (d.a.fenced) keeping(d, { ...d.s, status: "Prepared", reason: "Invalid" })
    else publish(d, {
      s: { ...d.s, status: "Prepared", event: "Complete", rev: d.s.rev + 1,
           engine: (if (w == 5) d.s.engine else d.s.engine + 1),
           recovery: (if (w == 5) d.s.recovery
                      else if (w == 0) "Applied/Provider_Overflow" else "Applied/None"),
           terminal: (if (w == 3) "Succeeded" else if (w == 5) "Ambiguous" else "Failed") },
      a: d.a
    }, i.cut)
  }

  pure def cancel(d: Decision): Decision =
    if (d.s.terminal != "None") status(d, "Frozen") else safety(d, true)

  pure def charge(d: Decision, i: Input): { deny: str, limit: int } = {
    val used = d.s.used + d.s.charged
    if (d.a.reps == 0) { deny: "Allowance", limit: 0 }
    else if (used < d.a.steps) (
      if (i.renew != 0) { deny: "Unused_Renewal", limit: 0 }
      else { deny: "None", limit: d.a.steps })
    else if (i.renew == 0) { deny: "Step_Limit", limit: 0 }
    else if (i.renew <= d.a.steps or i.renew > d.a.ceil) { deny: "Bad_Renewal", limit: 0 }
    else if (used >= i.renew) { deny: "Step_Limit", limit: 0 }
    else { deny: "None", limit: i.renew }
  }

  pure def inputDeny(d: Decision, i: Input): str = {
    val replacementSize = frameOf(i.text, d.a.rejection)
    if (i.text == d.a.plan + 1) "Same_Body"
    else if (replacementSize >= d.s.size) "Not_Smaller"
    else if (replacementSize > d.a.b) "Too_Large"
    else "None"
  }

  pure def repairDeny(d: Decision, i: Input): { deny: str, limit: int } =
    if (i.revoked == 1) { deny: "Revoked", limit: 0 }
    else if (i.consent == 0) { deny: "No_Consent", limit: 0 }
    else if (inputDeny(d, i) != "None") { deny: inputDeny(d, i), limit: 0 }
    else charge(d, i)

  pure def classified(d: Decision, c: str): Decision =
    { s: { ...d.s, status: "Invalid", class: c }, a: d.a }

  // head: 0 the current revision, 1 one below it, 2 the committed one.
  pure def repair(d: Decision, i: Input): Decision = {
    val wantedRev = if (i.head == 0) d.s.rev else if (i.head == 1) d.s.rev - 1 else d.a.savedHead
    if (i.grant != 0)
      { s: { ...d.s, status: "Invalid", class: "Invalid", deny: "Authority" }, a: d.a }
    else if (d.a.rejection == 0)
      { s: { ...d.s, status: "Invalid", class: "Invalid", deny: "Unsupported" }, a: d.a }
    else if (d.s.phase == 2) (
      if (i.id != d.a.savedId) classified(d, "Consumed")
      else if (wantedRev == d.a.savedHead and i.text == d.a.savedText and
               i.consent == d.a.savedConsent and i.renew == d.a.savedRenew)
        classified(d, "Duplicate")
      else classified(d, "Conflict"))
    else if (wantedRev == 0) classified(d, "Invalid")
    else if (wantedRev != d.s.rev)
      { s: { ...d.s, status: "Invalid", class: "Fresh", reason: "Stale" }, a: d.a }
    else {
      val f = { s: { ...d.s, class: "Fresh" }, a: d.a }
      val verdict = repairDeny(d, i)
      if (d.s.terminal != "None") status(f, "Frozen")
      else if (i.cancel == 1) safety(f, true)
      else if (i.clock == 1 or i.clock == 2) safety(f, false)
      else if (i.boot == 1) keeping(f, { ...f.s, status: "Prepared", deny: "Facts" })
      else if (verdict.deny != "None")
        keeping(f, { ...f.s, status: "Prepared", deny: "Repair", repair: verdict.deny })
      else publish(f, {
        s: { ...f.s, status: "Prepared", event: "Prompt_Retry", rev: d.s.rev + 1,
             retryRev: d.s.rev + 1, phase: 2, successor: 3,
             succSize: frameOf(i.text, d.a.rejection), succBody: i.text,
             charged: 1, limit: verdict.limit, intent: 1 },
        a: { ...d.a, fenced: false, savedId: i.id, savedHead: d.s.rev,
             savedText: i.text, savedRenew: i.renew, savedConsent: i.consent, obs: -1 }
      }, i.cut)
    }
  }

  // Decision probes of public admit_repair. Never a journal transition.
  pure def probeVerdict(d: Decision, p: int): str = {
    val refusal = d.a.rejection == 2
    if (p == 0 or p == 24) "None"
    else if (p == 1) "Not_Smaller"
    else if (p == 2) "Grant"
    else if (p == 3) "Unsafe_Effects"
    else if (p == 4 or p == 22 or p == 23) "Step_Limit"
    else if (p == 5 or p == 8 or p == 9) "Bad_Parent"
    else if (p == 6 or p == 7) (if (refusal) "Bad_Parent" else "None")
    else if (p == 10) "Consumed"
    else if (p == 11) "Same_Revision"
    else if (p == 12) "Same_Assembly"
    else if (p == 13) "Empty"
    else if (p == 14) "Bad_Limit"
    else if (p == 15) "Too_Large"
    else if (p == 16) "Expired"
    else if (p == 17) "Owner"
    else if (p == 18) "Revisions"
    else if (p == 19) "Attempts"
    else if (p == 20) "Bad_Ceiling"
    else if (p == 21) "Scheduler_Stopped"
    else if (p == 25) "Not_Rejected"
    else if (p == 26) "Allowance"
    else if (p == 27) "Cancelled"
    else if (p == 28) "Revoked"
    else "No_Consent"
  }

  pure def probe(d: Decision, i: Input): Decision = {
    val v = probeVerdict(d, i.probe)
    val limit = if (v != "None") 0 else if (i.probe == 24) d.a.ceil else d.a.steps
    { s: { ...d.s, status: "Probed", repair: v, probeLimit: limit }, a: d.a }
  }

  pure def measure(d: Decision, i: Input): Decision =
    { s: { ...d.s, status: "Measured", mSize: frameOf(i.text, i.worker),
           mLine: (if (i.worker == 0) 0 else 1) }, a: d.a }

  // grant: 0 the sealed one, 1 omitted, 2 another model.
  pure def reopen(d: Decision, i: Input): Decision = {
    val down = crash(d)
    if (i.grant == 2) status({ s: { ...down.s, reason: "Policy" }, a: down.a }, "Refused")
    else status({ s: down.s, a: { ...down.a, host: 1 } }, "Opened")
  }

  // worker: 0 a changed journal byte, 1 a missing engine image.
  pure def damaged(d: Decision, i: Input): Decision =
    status({ s: { ...d.s, reason: (if (i.worker == 0) "Corrupt" else "Incomplete") },
             a: crash(d).a }, "Refused")

  pure def needsHost(op: str): bool =
    op == "dispatch" or op == "start" or op == "issue" or op == "join" or
    op == "reject" or op == "complete" or op == "cancel" or op == "repair" or op == "probe"

  pure def writes(op: str): bool =
    op == "dispatch" or op == "start" or op == "reject" or op == "complete" or
    op == "cancel" or op == "repair"

  pure def advance(s: State, a: Aux, i: Input): Decision = {
    val d = { s: clear(s), a: a }
    val out =
      if (needsHost(i.op) and a.host == 0) status(d, "NoHost")
      else if (writes(i.op) and a.dead)
        { s: { ...d.s, reason: "Ownership_Lost", status: "Invalid",
               class: (if (i.op == "repair") "Invalid" else "None") }, a: a }
      else if (i.op == "dispatch") dispatch(d, i)
      else if (i.op == "start") start(d, i)
      else if (i.op == "issue") issue(d, i)
      else if (i.op == "join") join(d, i)
      else if (i.op == "reject") reject(d, i)
      else if (i.op == "complete") complete(d, i)
      else if (i.op == "cancel") cancel(d)
      else if (i.op == "repair") repair(d, i)
      else if (i.op == "probe") probe(d, i)
      else if (i.op == "measure") measure(d, i)
      else if (i.op == "reopen") reopen(d, i)
      else if (i.op == "damage") damaged(d, i)
      else status(crash(d), "Crashed")
    settle(out)
  }

  pure val first: Input = { ...none, op: "init", steps: 4, ceil: 6, reps: 1 }

  action initWith(i: Input): bool = {
    val d = settle(setup(i))
    all { cur' = d.s, aux' = d.a, inp' = i }
  }
  action init = initWith(first)
  action overflowInit = initWith({ ...first, b: 3 })
  action act(i: Input): bool = {
    val d = advance(cur, aux, i)
    all { cur' = d.s, aux' = d.a, inp' = i }
  }

  // Short names for the operations of the directed runs.
  pure val dispatch_: Input = { ...none, op: "dispatch" }
  pure val start_: Input = { ...none, op: "start" }
  pure val issue_: Input = { ...none, op: "issue" }
  pure def join_(w: int): Input = { ...none, op: "join", worker: w }
  pure val reject_: Input = { ...none, op: "reject" }
  pure val complete_: Input = { ...none, op: "complete" }
  pure val cancel_: Input = { ...none, op: "cancel" }
  pure val crash_: Input = { ...none, op: "crash" }
  pure val reopen_: Input = { ...none, op: "reopen" }
  pure val repair_: Input = { ...none, op: "repair", id: 1, text: 3 }
  pure def probe_(p: int): Input =
    { ...none, op: "probe", text: 3, probe: p }
  pure def measure_(t: int, w: int): Input = { ...none, op: "measure", text: t, worker: w }

  val safe = and {
    cur.charged <= 1,
    cur.launches <= 2,
    cur.turn <= TURN_CAP,
    cur.phase == 2 implies (cur.succSize < cur.size and cur.succSize <= aux.b),
    cur.issues <= 2,
    cur.blocked == 1 implies cur.phase == 2
  }

  // Provider refusal, one repair, success, and its history afterwards.
  run provider_run = init.then(act(dispatch_)).then(act(issue_))
    .expect(safe and cur.status == "Issued" and cur.turn == TURN_CAP)
    .then(act(start_)).then(act(join_(0))).then(act(reject_))
    .expect(safe and cur.phase == 1 and cur.launches == 1)
    .then(act(crash_)).then(act(reopen_)).then(act(repair_))
    .expect(safe and cur.phase == 2 and cur.charged == 1)
    .then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(3))).then(act(complete_))
    .expect(safe and cur.terminal == "Succeeded" and cur.launches == 2 and cur.issues == 2)
    .then(act({ ...repair_, head: 2 })).expect(cur.class == "Duplicate")
    .then(act({ ...repair_, head: 2, text: 4 })).expect(cur.class == "Conflict")
    .then(act({ ...repair_, id: 2 })).expect(cur.class == "Consumed")
    .then(act(crash_)).then(act(reopen_)).then(act({ ...repair_, head: 2 }))
    .expect(safe and cur.class == "Duplicate" and cur.launches == 2)

  run local_run = overflowInit.then(act(dispatch_))
    .expect(safe and cur.recovery == "Applied/Local_Overflow" and cur.launches == 0)
    .then(act(issue_)).expect(cur.status == "Denied")
    .then(act(start_)).expect(cur.deny == "Engine" and cur.launches == 0)
    .then(act(reject_)).then(act(crash_)).then(act(reopen_))
    .then(act(repair_)).expect(safe and cur.phase == 2 and cur.succSize == F_O_GOOD)
    .then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(3))).then(act(complete_))
    .expect(safe and cur.terminal == "Succeeded" and cur.launches == 1 and cur.issues == 1)

  run reissue_run = init.then(act(dispatch_)).then(act(issue_))
    .then(act(issue_)).expect(cur.status == "Denied" and cur.right == 1)
    .then(act(join_(3))).then(act(issue_))
    .expect(safe and cur.status == "Denied" and cur.right == 2 and cur.issues == 1)
    .then(act(join_(3))).expect(cur.status == "Idle")

  // A crash keeps a selected reservation spent and blocked.
  run crash_run = init.then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(0))).then(act(reject_)).then(act(crash_))
    .then(act({ ...reopen_, grant: 2 })).expect(cur.reason == "Policy" and cur.open == 0)
    .then(act(dispatch_)).expect(cur.status == "NoHost")
    .then(act({ ...reopen_, grant: 1 })).then(act(repair_)).then(act(crash_))
    .then(act(reopen_)).expect(safe and cur.blocked == 1 and cur.right == 0)
    .then(act(dispatch_)).expect(cur.reason == "Invalid")
    .then(act(issue_)).expect(cur.status == "Denied")
    .then(act({ ...repair_, head: 2 })).expect(safe and cur.class == "Duplicate")
    .then(act(cancel_)).expect(cur.terminal == "Cancelled")

  run cuts_reject_run = init.then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(0))).then(act({ ...reject_, cut: 1 }))
    .expect(cur.reason == "IO" and cur.phase == 0)
    .then(act(repair_)).expect(cur.deny == "Unsupported")
    .then(act(reject_)).expect(safe and cur.phase == 1)

  run cuts_reject_dropped_run = init.then(act(dispatch_)).then(act(issue_))
    .then(act(start_)).then(act(join_(0))).then(act({ ...reject_, cut: 2 }))
    .expect(cur.status == "Dropped" and cur.open == 0)
    .then(act(reopen_)).then(act(repair_)).expect(safe and cur.phase == 2)

  run cuts_reject_unknown_run = overflowInit.then(act(dispatch_))
    .then(act({ ...reject_, cut: 3 })).expect(cur.unknown == 1)
    .then(act(reject_)).expect(cur.reason == "Ownership_Lost")
    .then(act(reopen_)).then(act(reject_)).expect(cur.reason == "Invalid")

  run cuts_retry_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act({ ...repair_, cut: 1 })).expect(cur.reason == "IO" and cur.charged == 0)
    .then(act(repair_)).expect(safe and cur.phase == 2 and cur.charged == 1)

  run cuts_retry_dropped_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act({ ...repair_, cut: 2 })).then(act(reopen_))
    .expect(safe and cur.blocked == 1)
    .then(act({ ...repair_, head: 2 })).expect(cur.class == "Duplicate")
    .then(act(dispatch_)).expect(cur.reason == "Invalid" and cur.launches == 0)

  run cuts_retry_unknown_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act({ ...repair_, cut: 3 })).expect(cur.unknown == 1 and cur.charged == 0)
    .then(act(reopen_)).then(act(repair_)).expect(safe and cur.phase == 2)

  run cuts_dispatch_run = init.then(act({ ...dispatch_, cut: 1 }))
    .expect(cur.reason == "IO" and cur.launches == 0)
    .then(act({ ...dispatch_, cut: 2 })).then(act(reopen_))
    .then(act(issue_)).expect(cur.status == "Denied")
    .then(act(dispatch_)).expect(safe and cur.status == "Stale")

  run cuts_dispatch_unknown_run = init.then(act({ ...dispatch_, cut: 3 }))
    .expect(cur.unknown == 1)
    .then(act(issue_)).expect(safe and cur.status == "Denied")
    .then(act(reopen_)).then(act(dispatch_)).expect(cur.reason == "Invalid")

  // Every upstream denial leaves the one repair available.
  run denials_run = init.then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(0))).then(act(reject_))
    .then(act({ ...repair_, consent: 0 })).expect(cur.repair == "No_Consent")
    .then(act({ ...repair_, revoked: 1 })).expect(cur.repair == "Revoked")
    .then(act({ ...repair_, grant: 1 })).expect(cur.deny == "Authority")
    .then(act({ ...repair_, grant: 2 })).expect(cur.deny == "Authority")
    .then(act({ ...repair_, grant: 3 })).expect(cur.deny == "Authority")
    .then(act({ ...repair_, boot: 1 })).expect(cur.deny == "Facts")
    .then(act({ ...repair_, head: 1 })).expect(cur.reason == "Stale")
    .then(act({ ...repair_, text: 1 })).expect(cur.repair == "Same_Body")
    .then(act({ ...repair_, id: 9, text: 1 })).expect(cur.repair == "Same_Body")
    .then(act({ ...repair_, text: 5 })).expect(cur.repair == "Not_Smaller")
    .then(act({ ...repair_, text: 6 })).expect(cur.repair == "Not_Smaller")
    .then(act({ ...repair_, renew: 5 })).expect(cur.repair == "Unused_Renewal")
    .expect(safe and cur.charged == 0)
    .then(act(repair_)).expect(safe and cur.phase == 2)

  run handover_bound_run = initWith({ ...first, b: 4 }).then(act(dispatch_))
    .then(act(reject_)).then(act(repair_)).expect(cur.repair == "Too_Large")
    .then(act({ ...repair_, text: 7 })).expect(safe and cur.repair == "Not_Smaller")
    .then(act({ ...repair_, text: 4 })).expect(cur.phase == 2)

  run boundary_above_run = initWith({ ...first, b: 5 }).then(act(dispatch_))
    .then(act(reject_)).then(act(repair_)).expect(safe and cur.phase == 2)

  run fits_above_run = initWith({ ...first, b: 2 }).then(act(dispatch_))
    .expect(safe and cur.recovery == "Applied/None")

  run below_run = initWith({ ...first, b: 1 }).then(act(dispatch_))
    .expect(safe and cur.recovery == "Applied/Local_Overflow")

  run plan1_run = initWith({ ...first, plan: 1, b: 3 }).then(act(dispatch_))
    .expect(safe and cur.recovery == "Applied/Local_Overflow")
    .then(act(reject_)).then(act(repair_)).expect(cur.phase == 2 and cur.body == 2)

  // L = 2 is depleted by the seed and the agent, C = 3 allows one more.
  run renewal_run = initWith({ ...first, steps: 2, ceil: 3 }).then(act(dispatch_))
    .then(act(issue_)).then(act(start_)).then(act(join_(0))).then(act(reject_))
    .then(act(repair_)).expect(cur.repair == "Step_Limit")
    .then(act({ ...repair_, renew: 2 })).expect(cur.repair == "Bad_Renewal")
    .then(act({ ...repair_, renew: 4 })).expect(cur.repair == "Bad_Renewal")
    .then(act({ ...repair_, renew: 3 }))
    .expect(safe and cur.phase == 2 and cur.limit == 3)

  run allowance_run = initWith({ ...first, reps: 0, steps: 2, ceil: 3 })
    .then(act(dispatch_)).then(act(issue_)).then(act(start_)).then(act(join_(0)))
    .then(act(reject_)).then(act({ ...repair_, renew: 3 }))
    .expect(safe and cur.repair == "Allowance" and cur.charged == 0)

  // A second refusal settles without parking and there is no third attempt.
  run repeat_run = init.then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(0))).then(act(reject_)).then(act(repair_)).then(act(dispatch_))
    .then(act(issue_)).then(act(start_)).then(act(join_(0)))
    .then(act(reject_)).expect(cur.status == "Stale")
    .then(act(complete_)).expect(safe and cur.terminal == "Failed" and cur.launches == 2)
    .then(act({ ...repair_, id: 2 })).expect(cur.class == "Consumed")
    .then(act(dispatch_)).expect(cur.status == "Frozen")

  // Truncation, lost Start, unjoined and uncertain teardown never park.
  run truncation_run = init.then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(1))).then(act(reject_)).expect(cur.deny == "Facts")
    .then(act(complete_)).expect(safe and cur.terminal == "Failed")
    .then(act(repair_)).expect(cur.deny == "Unsupported")
    .then(act({ ...complete_, worker: 1 })).expect(cur.status == "Frozen")

  run uncertain_run = init.then(act(dispatch_)).then(act(issue_))
    .then(act(join_(0))).then(act(reject_)).expect(cur.deny == "Facts")
    .then(act(start_)).then(act({ ...reject_, worker: 1 })).expect(cur.deny == "Facts")
    .then(act({ ...reject_, worker: 2 })).expect(cur.deny == "Facts" and cur.phase == 0)

  run unclean_run = init.then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(2))).then(act(reject_)).expect(cur.deny == "Facts")
    .then(act(complete_)).expect(safe and cur.terminal == "Failed")

  run stall_run = init.then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(5))).then(act(reject_)).expect(cur.deny == "Facts")
    .then(act(complete_)).expect(safe and cur.terminal == "Ambiguous")

  run cancel_run = init.then(act(dispatch_)).then(act(issue_)).then(act(start_))
    .then(act(join_(0))).then(act(reject_)).then(act(cancel_))
    .expect(cur.terminal == "Cancelled")
    .then(act(repair_)).expect(safe and cur.status == "Frozen" and cur.charged == 0)

  run cancel_repair_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act({ ...repair_, cancel: 1 }))
    .expect(safe and cur.event == "Stop" and cur.terminal == "Cancelled")

  run clock_dispatch_run = init.then(act({ ...dispatch_, clock: 1 }))
    .expect(safe and cur.event == "Poll" and cur.terminal == "Timeout")

  run deadline_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act({ ...repair_, clock: 2 }))
    .expect(safe and cur.event == "Poll" and cur.terminal == "Timeout")

  run gate_run = init.then(act(dispatch_))
    .then(act({ ...issue_, revoked: 1 })).expect(cur.status == "Denied")
    .then(act({ ...issue_, cancel: 1 })).expect(cur.status == "Denied")
    .then(act({ ...issue_, owner: 1 })).expect(cur.status == "Denied")
    .then(act({ ...issue_, clock: 1 })).expect(cur.status == "Denied")
    .then(act({ ...issue_, clock: 2 })).expect(cur.status == "Denied")
    .then(act({ ...issue_, key: 1 })).expect(cur.status == "Denied")
    .then(act({ ...issue_, key: 2 })).expect(cur.status == "Denied")
    .then(act({ ...issue_, grant: 1 })).expect(safe and cur.issues == 0)
    .then(act({ ...issue_, clock: 3 })).expect(cur.status == "Issued" and cur.turn == 1)

  run gate_cap_run = init.then(act(dispatch_)).then(act({ ...issue_, clock: 4 }))
    .expect(safe and cur.turn == 200000)

  run keys_run = init.then(act({ ...dispatch_, key: 1 })).expect(cur.status == "Stale")
    .then(act({ ...dispatch_, key: 2 })).expect(cur.status == "Stale")
    .then(act(dispatch_)).then(act(issue_)).then(act(start_)).then(act(join_(0)))
    .then(act(reject_)).then(act(repair_))
    .then(act({ ...dispatch_, key: 3 })).expect(safe and cur.status == "Stale")

  run damaged_run = init.then(act(dispatch_)).then(act({ ...none, op: "damage" }))
    .expect(cur.reason == "Corrupt" and cur.open == 0)
    .then(act(reopen_)).then(act({ ...none, op: "damage", worker: 1 }))
    .expect(cur.reason == "Incomplete")
    .then(act(reopen_)).expect(safe and cur.open == 1 and cur.rev == 6)

  run probes_overflow_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act(probe_(0))).then(act(probe_(1))).then(act(probe_(2)))
    .then(act(probe_(3))).then(act(probe_(4))).then(act(probe_(5)))
    .then(act(probe_(6))).then(act(probe_(7))).then(act(probe_(8)))
    .then(act(probe_(9))).then(act(probe_(10))).then(act(probe_(11)))
    .then(act(probe_(12))).then(act(probe_(13))).then(act(probe_(14)))
    .then(act(probe_(15))).then(act(probe_(16))).then(act(probe_(17)))
    .then(act(probe_(18))).then(act(probe_(19))).then(act(probe_(20)))
    .then(act(probe_(21))).then(act(probe_(22))).then(act(probe_(23)))
    .then(act(probe_(24))).then(act(probe_(25))).then(act(probe_(26)))
    .then(act(probe_(27))).then(act(probe_(28))).then(act(probe_(29)))
    .expect(safe and cur.phase == 1 and cur.charged == 0)

  run probes_refusal_run = init.then(act(dispatch_)).then(act(issue_))
    .then(act(start_)).then(act(join_(0))).then(act(reject_))
    .then(act(probe_(0))).then(act(probe_(3))).then(act(probe_(5)))
    .then(act(probe_(6))).then(act(probe_(7))).then(act(probe_(8)))
    .then(act(probe_(9))).expect(safe and cur.phase == 1)

  run measure_run = init.then(act(measure_(1, 0))).then(act(measure_(3, 1)))
    .then(act(measure_(3, 2))).then(act(measure_(5, 0))).then(act(measure_(5, 2)))
    .then(act(measure_(6, 2))).then(act(measure_(7, 1))).then(act(measure_(4, 1)))
    .then(act(measure_(3, 0))).expect(safe and F_GROWN > F_P0 and RAW_GROWN < RAW_P0)

  // Unaffected by every mutant: the control trace of the mutation harness.
  run control_run = init.then(act(crash_)).then(act(reopen_)).expect(cur.open == 1)

  // Minimized counterexamples of the seven mutants, pinned under regressions.
  run mut_handover_run = init.then(act(measure_(3, 2))).expect(cur.mLine == 1)
  run mut_length_run = init.then(act(measure_(1, 0))).expect(cur.mSize == F_P0)
  run mut_equal_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act(probe_(1))).expect(cur.repair == "Not_Smaller")
  run mut_grant_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act(probe_(2))).expect(cur.repair == "Grant")
  run mut_effects_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act(probe_(3))).expect(cur.repair == "Unsafe_Effects")
  run mut_depleted_run = overflowInit.then(act(dispatch_)).then(act(reject_))
    .then(act(probe_(4))).expect(cur.repair == "Step_Limit")
  run mut_reissue_run = init.then(act(dispatch_)).then(act(issue_))
    .then(act(join_(3))).then(act(issue_)).expect(cur.status == "Denied")

  // Bounded exploration over the operations the route accepts in any order.
  action step = {
    nondet t = Set(3, 4, 5, 6, 1).oneOf()
    nondet h = Set(0, 1, 2).oneOf()
    nondet w = 0.to(5).oneOf()
    nondet c = Set(0, 0, 3, 4, 1).oneOf()
    nondet k = Set(0, 0, 1, 2).oneOf()
    nondet id = Set(1, 1, 2).oneOf()
    any {
      act({ ...dispatch_, key: k }),
      act({ ...issue_, clock: c }),
      all { aux.started + aux.succStarted == 0 or cur.phase == 2 and aux.succStarted == 0,
            act(start_) },
      act(join_(w)),
      act(reject_),
      all { aux.started == 1 and cur.phase == 0 or aux.succStarted == 1,
            act(complete_) },
      act(cancel_),
      act({ ...repair_, text: t, head: h, id: id }),
      act(crash_),
      act(reopen_)
    }
  }
}
