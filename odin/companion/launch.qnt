// Independent launch contract. See tests/standalone_companions/launch.md.
module launch {
  type Policy = { pin: str, generation: int, operation: str, selector: str, granted: bool }
  type Input = {
    op: str, arg: str, detail: str, build: str, generation: int, selector: str,
    companion: str, policy: Policy
  }
  type Event = { kind: str, target: int, outcome: str, returned: int }
  type State = {
    phase: str, route: str, build: str, generation: int, selector: str,
    guest: str, probes: int, fallback: int, spawns: int,
    owns: bool, armed: bool, verified: bool, denied: bool,
    resumes: int, resumed: bool, entries: int, grants: int, transfers: int,
    commits: int, effects: int, disclosures: int, scripts: int,
    groupKills: int, leaderKills: int, closeAttempts: int,
    activeClosed: bool, closed: bool, waited: bool, reaped: bool, lost: bool, fault: bool,
    prepared: bool, ready: bool, result: str
  }

  var inp: Input
  var event: Event
  var s: State

  pure val noPolicy: Policy = { pin: "", generation: 0, operation: "", selector: "", granted: false }
  pure val blank: Input = {
    op: "init", arg: "", detail: "", build: "", generation: 0, selector: "",
    companion: "", policy: noPolicy
  }
  pure val silent: Event = { kind: "", target: 0, outcome: "", returned: 0 }
  pure val initial: State = {
    phase: "new", route: "", build: "", generation: 0, selector: "",
    guest: "", probes: 0, fallback: 0, spawns: 0,
    owns: false, armed: false, verified: false, denied: false,
    resumes: 0, resumed: false, entries: 0, grants: 0, transfers: 0,
    commits: 0, effects: 0, disclosures: 0, scripts: 0,
    groupKills: 0, leaderKills: 0, closeAttempts: 0,
    activeClosed: false, closed: false, waited: false, reaped: false, lost: false, fault: false,
    prepared: false, ready: false, result: "pending"
  }

  pure val companionRoutes = Set("storageGet", "storagePut", "inventory", "listen", "list", "settings", "dismiss")
  pure val routes = companionRoutes.union(Set("post"))
  pure val builds = Set("A", "B")
  pure val selectors = Set("x", "y")
  pure val generations = Set(1, 2)
  pure val leader = 41
  pure val group = -41
  pure val otherPid = 42

  pure def otherBuild(b: str): str = if (b == "A") "B" else "A"
  pure def apple(r: str): bool = Set("list", "settings", "dismiss").contains(r)
  pure def storage(r: str): bool = r == "storageGet" or r == "storagePut"
  pure def writing(r: str): bool = r == "dismiss" or r == "storagePut"
  pure def unfinished(q: State): str =
    if (q.commits > 0) "unknown" else if (writing(q.route)) "not_dispatched" else "refused"

  pure def policyAt(q: State, fact: str): Policy =
    if (not(apple(q.route))) noPolicy
    else {
      pin: if (fact == "wrongPin") otherBuild(q.build) else q.build,
      generation: if (fact == "withdrawn" or fact == "generation") 3 - q.generation else q.generation,
      operation: if (fact == "wrongOperation") (if (q.route == "list") "dismiss" else "list") else q.route,
      selector: if (fact == "wrongSelector") (if (q.selector == "x") "y" else "x") else q.selector,
      granted: fact != "withdrawn" and fact != "noGrant",
    }

  pure def authorized(q: State, fact: str): bool = {
    val p = policyAt(q, fact)
    val usable = not(Set("binding", "uncertain", "expired", "cancelled", "permission", "target", "peer", "output")
      .contains(fact))
    val right = if (apple(q.route))
      p.granted and p.pin == q.build and p.generation == q.generation
        and p.operation == q.route and p.selector == q.selector
      else fact != "noGrant"
    usable and right
  }

  pure val admission = Set("current", "badHost", "badManifest", "scratch", "badPair",
                           "absent", "bad", "alternate", "noGrant", "wrongPin",
                           "wrongOperation", "wrongSelector", "expired", "cancelled")
  pure val lifetimes = Set("current", "binding", "uncertain", "expired", "cancelled")
  pure val policyChanges = Set("withdrawn", "generation", "wrongPin", "wrongOperation", "wrongSelector", "noGrant")
  pure val useChecks = Set("permission", "target")
  pure val io = Set("ok", "error")
  pure val delivery = Set("sent", "partialNone", "partialEffect")
  pure val replies = Set("complete", "partial", "malformed", "peerDenied", "lostNone", "lostEffect")
  pure val waits = Set("matching", "matchingError", "interrupted", "foreign", "lost", "budget")

  pure def observation(kind: str, target: int, outcome: str): Event =
    { kind: kind, target: target, outcome: outcome, returned: 0 }

  action record(i: Input, e: Event, q: State): bool = all {
    inp' = i,
    event' = e,
    s' = q,
  }

  action advance(name: str, arg: str, detail: str, e: Event, q: State): bool =
    record(blank.with("op", name).with("arg", arg).with("detail", detail), e, q)

  action checkpoint(name: str, fact: str, detail: str, e: Event, q: State): bool =
    record(blank.with("op", name).with("arg", fact).with("detail", detail)
      .with("policy", policyAt(s, fact)), e, q)

  action init: bool = record(blank, silent, initial)

  action choose(r: str, b: str, g: int, k: str, front: str): bool = all {
    s.phase == "new",
    record({ op: "choose", arg: r, detail: front, build: b, generation: g, selector: k, companion: "", policy: noPolicy }, silent,
           s.with("route", r).with("build", b).with("generation", g).with("selector", k)
            .with("phase", if (front != "valid") "done" else if (r == "post") "script" else "admit")
            .with("result", if (front == "valid") "pending" else front)),
  }

  // Post bypasses exactly companion discovery and its authority, and still
  // goes through the existing script checks and a single invocation.
  action post(check: str, outcome: str, companion: str): bool = all {
    s.phase == "script",
    record(blank.with("op", "post").with("arg", check).with("detail", outcome).with("companion", companion),
      if (check == "valid") observation("script", 0, outcome) else silent,
      s.with("phase", "done").with("scripts", if (check == "valid") 1 else 0)
       .with("result", if (check != "valid") "not_dispatched" else if (outcome == "ok") "success" else "unknown")),
  }

  action admit(check: str): bool = all {
    s.phase == "admit",
    val admitted = not(Set("badHost", "badManifest", "scratch", "badPair", "absent", "bad", "alternate")
      .contains(check)) and authorized(s, check)
    checkpoint("admit", check, "", observation("discover", 0, check),
      s.with("probes", 1)
       .with("phase", if (admitted) "admitted" else "done")
       .with("result", if (admitted) "pending" else unfinished(s))),
  }

  // Once spawn succeeds, PID/group ownership is visible before any setup.
  action spawn(outcome: str): bool = all {
    s.phase == "admitted",
    val spawned = outcome == "selected" or outcome == "substitute"
    if (not(spawned) and outcome != "failed")
      advance("spawn", outcome, "", silent, s.with("phase", "done").with("result", unfinished(s)))
    else
      advance("spawn", outcome, "", observation("spawnSuspended", if (spawned) leader else 0, outcome),
        s.with("spawns", 1)
         .with("phase", if (spawned) "suspended" else "closeDenied")
         .with("guest", if (outcome == "substitute") otherBuild(s.build) else if (spawned) s.build else "")
         .with("owns", spawned).with("armed", spawned)
         .with("denied", not(spawned))
         .with("result", if (spawned) "pending" else unfinished(s))),
  }

  pure def deny(q: State): State =
    q.with("phase", "killGroup").with("denied", true).with("result", unfinished(q))

  action setup(outcome: str): bool = all {
    s.phase == "suspended",
    advance("setup", outcome, "", observation("parentSetup", 0, outcome),
      if (outcome == "ok") s.with("phase", "liveCheck") else deny(s)),
  }

  action live(check: str): bool = all {
    s.phase == "liveCheck",
    val matches = s.guest == s.build and check == "current"
    advance("live", check, "", observation("liveIdentity", leader, if (matches) "match" else "reject"),
      if (matches) s.with("phase", "verifiedSuspended").with("verified", true) else deny(s)),
  }

  pure def resumeState(q: State, outcome: str): State = {
    val attempted = q.with("resumes", q.resumes + 1)
    if (outcome == "ok") attempted.with("phase", "resumed").with("resumed", true)
    else deny(attempted)
  }

  action resume(check: str, outcome: str): bool = all {
    s.phase == "verifiedSuspended",
    checkpoint("resume", check, outcome,
      if (authorized(s, check)) observation("SIGCONT", leader, outcome) else silent,
      if (authorized(s, check)) resumeState(s, outcome) else deny(s)),
  }

  // Entry and byte transfer are independent observations. A storage put can
  // cross the effect boundary with its request. Apple prepare cannot.
  action entry: bool = all {
    s.phase == "resumed",
    advance("entry", "", "", observation("entry", leader, "seen"),
      s.with("phase", if (storage(s.route)) "grant" else "entered").with("entries", 1)),
  }

  pure def stop(q: State): State = q.with("phase", "stopActive").with("result", unfinished(q))

  action grant(check: str, outcome: str): bool = all {
    s.phase == "grant",
    val sent = s.with("grants", 1)
    checkpoint("grant", check, outcome,
      if (authorized(s, check)) observation("grantTransfer", leader, outcome) else silent,
      if (not(authorized(s, check))) stop(s)
      else if (outcome != "ok") stop(sent)
      else sent.with("phase", "entered")),
  }

  pure def requestKind(r: str): str =
    if (r == "inventory") "inventoryRequest"
    else if (r == "listen") "captureRequest"
    else "requestTransfer"

  pure def sentState(q: State, outcome: str): State = {
    val sent = q.with("transfers", q.transfers + 1)
    val afterCommit = if (q.route == "storagePut")
      sent.with("commits", q.commits + 1).with("result", "unknown")
          .with("effects", if (outcome == "partialEffect") 1 else 0)
      else sent
    if (outcome != "sent") stop(afterCommit)
    else afterCommit.with("phase", if (q.route == "dismiss") "prepare" else "reply")
  }

  action request(check: str, outcome: str): bool = all {
    s.phase == "entered",
    checkpoint("request", check, outcome,
      if (authorized(s, check)) observation(requestKind(s.route), leader, outcome) else silent,
      if (authorized(s, check)) sentState(s, outcome) else stop(s)),
  }

  action prepare(answer: str): bool = all {
    s.phase == "prepare",
    advance("prepare", answer, "", observation("prepareReply", leader, answer),
      if (answer == "exact") s.with("phase", "prepared").with("prepared", true) else stop(s)),
  }

  pure def committed(q: State, outcome: str): State = {
    val afterCommit = q.with("commits", q.commits + 1).with("result", "unknown")
                .with("effects", if (outcome == "partialEffect") 1 else q.effects)
    if (outcome == "sent") afterCommit.with("phase", "reply") else stop(afterCommit)
  }

  action commit(check: str, outcome: str): bool = all {
    s.phase == "prepared",
    checkpoint("commit", check, outcome,
      if (authorized(s, check)) observation("commitTransfer", leader, outcome) else silent,
      if (authorized(s, check)) committed(s, outcome) else stop(s)),
  }

  action reply(answer: str): bool = all {
    s.phase == "reply",
    val received = s.with("effects",
      if (s.commits > 0 and (answer == "complete" or answer == "lostEffect")) 1 else s.effects)
    advance("reply", answer, "", observation("reply", leader, answer),
      if (answer == "complete") received.with("ready", true).with("phase", "finishActive") else stop(received)),
  }

  // Resumed paths retain role-specific cooperative teardown and escalation.
  // The pre-resume path enters killGroup directly and cannot enter this block.
  action activeClose(outcome: str): bool = all {
    Set("stopActive", "finishActive").contains(s.phase),
    advance("activeClose", outcome, "", observation("closeActive", 0, outcome),
      s.with("closeAttempts", s.closeAttempts + 1).with("activeClosed", outcome == "ok")
       .with("closed", apple(s.route) and outcome == "ok")
       .with("fault", s.fault or outcome != "ok").with("phase",
         if (s.phase == "finishActive") (if (storage(s.route)) "wait" else "killGroup")
         else if (storage(s.route)) "grace" else "term")),
  }

  action quietVoice: bool = all {
    s.phase == "term" and Set("inventory", "listen").contains(s.route),
    advance("quietVoice", "", "", observation("observeExit", leader, "uncollected"),
      s.with("phase", "killGroup")),
  }

  action stopResumed(cause: str): bool = all {
    s.phase == "resumed",
    advance("stopResumed", cause, "", silent, stop(s)),
  }

  action activeLoss: bool = all {
    s.resumed and Set("term", "grace", "killGroup").contains(s.phase),
    val lost = s.with("armed", false).with("owns", false).with("lost", true).with("fault", true)
    advance("activeLoss", "", "", observation("observeExit", leader, "lost"),
      lost.with("phase", if (apple(s.route)) "done" else "closeTail").with("result", unfinished(s))),
  }

  action term(outcome: str): bool = all {
    s.phase == "term",
    advance("term", outcome, "", observation("SIGTERM", group, outcome),
      s.with("phase", "grace").with("fault", s.fault or outcome != "ok")),
  }

  action grace(outcome: str): bool = all {
    s.phase == "grace",
    advance("grace", outcome, "", observation(if (storage(s.route)) "grace" else "graceDrain", 0, outcome),
      s.with("phase", if (storage(s.route) and outcome == "exited") "wait" else "killGroup")),
  }

  action killGroup(outcome: str): bool = all {
    s.phase == "killGroup",
    advance("killGroup", outcome, "", observation("SIGKILL", group, outcome),
      s.with("groupKills", s.groupKills + 1).with("fault", s.fault or outcome != "ok")
       .with("phase", if (s.denied or not(apple(s.route))) "killLeader" else "wait")),
  }

  action killLeader(outcome: str): bool = all {
    s.phase == "killLeader",
    advance("killLeader", outcome, "", observation("SIGKILL", leader, outcome),
      s.with("leaderKills", s.leaderKills + 1).with("fault", s.fault or outcome != "ok")
       .with("phase", if (s.denied) "closeDenied" else "wait")),
  }

  action deniedClose(outcome: str): bool = all {
    s.phase == "closeDenied",
    advance("deniedClose", outcome, "", observation("closeRemaining", 0, outcome),
      s.with("closeAttempts", s.closeAttempts + 1).with("fault", s.fault or outcome != "ok")
       .with("closed", outcome == "ok").with("phase", if (s.owns) "wait" else "done")),
  }

  pure def afterWait(q: State): str =
    if (q.denied or apple(q.route))
      (if (q.ready and q.reaped and not(q.fault) and q.closed) "release" else "done")
    else "closeTail"

  pure def waitState(q: State, outcome: str): State = {
    val matching = outcome == "matching" or outcome == "matchingError"
    val lost = outcome == "lost"
    val joined = q.with("armed", false).with("owns", not(matching or lost))
      .with("reaped", matching).with("lost", lost).with("fault", q.fault or not(matching) or (outcome == "matchingError" and q.ready))
    if (outcome == "interrupted") q else joined.with("phase", afterWait(joined))
      .with("result", if (joined.ready and matching and not(joined.fault)) q.result else unfinished(q))
  }

  action waitLeader(outcome: str): bool = all {
    s.phase == "wait",
    val returned = if (outcome == "matching" or outcome == "matchingError") leader
      else if (outcome == "foreign") otherPid else 0
    advance("waitLeader", outcome, "", observation("wait", leader, outcome).with("returned", returned),
      waitState(s.with("waited", true), outcome)),
  }

  action tailClose(outcome: str): bool = all {
    s.phase == "closeTail",
    val closed = s.with("closeAttempts", s.closeAttempts + 1).with("closed", outcome == "ok" and s.activeClosed)
                  .with("fault", s.fault or outcome != "ok")
    advance("tailClose", outcome, "", observation("closeTail", 0, outcome),
      if (closed.ready and closed.reaped and closed.closed and not(closed.fault)) closed.with("phase", "release")
      else closed.with("phase", "done").with("result", unfinished(s))),
  }

  pure def released(q: State): State =
    q.with("phase", "done").with("result", "success")
     .with("disclosures", if (writing(q.route)) 0 else q.disclosures + 1)

  action release(check: str): bool = all {
    s.phase == "release",
    checkpoint("release", check, "", if (authorized(s, check)) observation("publish", 0, "complete") else silent,
      if (authorized(s, check)) released(s) else s.with("phase", "done").with("result", unfinished(s))),
  }

  // Abort is enabled at every cut after ownership and before successful resume.
  // Repeated stop after settlement has no close, wait, signal or protocol event.
  action abort(cause: str): bool = all {
    Set("suspended", "liveCheck", "verifiedSuspended").contains(s.phase),
    advance("abort", cause, "", silent, deny(s)),
  }

  action repeatedStop(id: str): bool = all {
    s.phase == "done",
    advance("repeatedStop", id, "", silent, s),
  }

  action retry: bool = all {
    s.phase == "done",
    advance("retry", "", "", silent, s),
  }

  // Inputs are chosen at the cut that observes them. Simultaneous check
  // failures collapse to the first refusal, since no protected action follows.
  action stepChoose: bool = {
    nondet r = routes.oneOf()
    nondet b = builds.oneOf()
    nondet g = generations.oneOf()
    nondet k = selectors.oneOf()
    nondet front = Set("valid", "usage", "help", "platform").oneOf()
    choose(r, b, g, k, front)
  }

  action stepPost: bool = {
    nondet status = Set("absent", "bad", "valid").oneOf()
    any { post("valid", "ok", status), post("valid", "error", status), post("scriptCheck", "", status) }
  }

  action stepAdmit: bool = {
    val facts = if (apple(s.route)) admission else admission.exclude(policyChanges.exclude(Set("noGrant")))
    nondet fact = facts.oneOf()
    admit(fact)
  }

  action stepSpawn: bool = {
    nondet result = Set("selected", "substitute", "failed", "binding", "expired", "cancelled").oneOf()
    spawn(result)
  }

  action stepSetup: bool = {
    nondet result = Set("ok", "closeError", "nonblockingError").oneOf()
    setup(result)
  }

  action stepLive: bool = {
    nondet fact = Set("current", "signature", "team", "roleId", "pin", "image", "path", "uncertain").oneOf()
    live(fact)
  }

  val authorityChecks = if (apple(s.route)) lifetimes.union(policyChanges) else lifetimes.union(Set("noGrant"))
  val transferChecks = authorityChecks.union(useChecks).union(Set("peer"))
  val releaseChecks = if (apple(s.route)) transferChecks else lifetimes.union(Set("noGrant", "output"))

  action stepResume: bool = {
    nondet fact = authorityChecks.oneOf()
    nondet result = (if (fact == "current") io else Set("")).oneOf()
    resume(fact, result)
  }

  action stepGrant: bool = {
    nondet fact = transferChecks.oneOf()
    nondet result = (if (fact == "current") io else Set("")).oneOf()
    grant(fact, result)
  }

  action stepRequest: bool = {
    nondet fact = transferChecks.oneOf()
    nondet result = (if (fact != "current") Set("")
      else if (s.route == "storagePut") delivery else Set("sent", "partialNone")).oneOf()
    request(fact, result)
  }

  action stepPrepare: bool = {
    nondet result = Set("exact", "wrongSelector", "foreign", "ambiguous", "malformed", "lost").oneOf()
    prepare(result)
  }

  action stepCommit: bool = {
    nondet fact = transferChecks.oneOf()
    nondet result = (if (fact == "current") delivery else Set("")).oneOf()
    commit(fact, result)
  }

  action stepReply: bool = {
    nondet result = (if (s.commits > 0) replies else replies.exclude(Set("lostEffect"))).oneOf()
    reply(result)
  }

  action stepCleanup: bool = {
    nondet result = io.oneOf()
    if (Set("stopActive", "finishActive").contains(s.phase)) activeClose(result)
    else if (s.phase == "term") term(result)
    else if (s.phase == "killGroup") killGroup(result)
    else if (s.phase == "killLeader") killLeader(result)
    else if (s.phase == "closeDenied") deniedClose(result)
    else tailClose(result)
  }

  action stepGrace: bool = {
    nondet result = Set("exited", "limit").oneOf()
    grace(result)
  }

  action stepWait: bool = {
    nondet result = waits.oneOf()
    waitLeader(result)
  }

  action stepRelease: bool = {
    nondet fact = releaseChecks.oneOf()
    release(fact)
  }

  action stepAbort: bool = {
    nondet cause = Set("expired", "cancelled").oneOf()
    abort(cause)
  }

  action step: bool =
    if (s.phase == "new") stepChoose
    else if (s.phase == "script") stepPost
    else if (s.phase == "admit") stepAdmit
    else if (s.phase == "admitted") stepSpawn
    else if (s.phase == "suspended") any { stepSetup, stepAbort }
    else if (s.phase == "liveCheck") any { stepLive, stepAbort }
    else if (s.phase == "verifiedSuspended") any { stepResume, stepAbort }
    else if (s.phase == "resumed") any { entry, stopResumed("cancelled"), stopResumed("expired") }
    else if (s.phase == "grant") stepGrant
    else if (s.phase == "entered") stepRequest
    else if (s.phase == "prepare") stepPrepare
    else if (s.phase == "prepared") stepCommit
    else if (s.phase == "reply") stepReply
    else if (s.phase == "grace") any { stepGrace, activeLoss }
    else if (s.phase == "wait") stepWait
    else if (s.phase == "release") stepRelease
    else if (s.phase == "done") any { repeatedStop("again"), repeatedStop("reusedId"), retry }
    else if (s.phase == "term") any { stepCleanup, activeLoss, quietVoice }
    else if (s.phase == "killGroup") any { stepCleanup, activeLoss }
    else stepCleanup

  // Specify obligations over observations, independently of action guards.
  val continued = event.kind == "SIGCONT"
  val killedGroup = event.kind == "SIGKILL" and event.target == group
  val killedLeader = event.kind == "SIGKILL" and event.target == leader
  val graceful = Set("SIGTERM", "grace", "graceDrain").contains(event.kind)
  val transferred = Set("grantTransfer", "requestTransfer", "inventoryRequest", "captureRequest",
                        "commitTransfer").contains(event.kind)

  val observedAppleGrant = inp.policy.granted and inp.policy.pin == s.build
    and inp.policy.generation == s.generation and inp.policy.operation == s.route
    and inp.policy.selector == s.selector

  val verifiedBeforeResume = all {
    (continued and Set("list", "settings", "dismiss").contains(s.route)) implies observedAppleGrant,
    continued implies (inp.op == "resume" and inp.arg == "current" and s.verified
                       and s.guest == s.build and s.owns and s.armed and event.target == leader
                       and s.resumes == 1),
    s.verified implies s.guest == s.build,
    s.resumes <= 1,
    s.resumed implies (s.verified and s.resumes == 1 and not(s.denied)),
    (continued and event.outcome != "ok") implies (s.denied and not(s.resumed)),
    s.entries > 0 implies s.resumed,
  }

  val currentAtDispatch = all {
    (transferred and Set("list", "settings", "dismiss").contains(s.route)) implies observedAppleGrant,
    transferred implies (inp.arg == "current" and s.resumed and s.entries == 1
                         and s.owns and s.armed and event.target == leader),
    (s.transfers > 0 and (s.route == "storageGet" or s.route == "storagePut")) implies s.grants == 1,
    event.kind == "inventoryRequest" implies s.route == "inventory",
    event.kind == "captureRequest" implies s.route == "listen",
    (inp.op == "commit" and inp.arg != "current") implies s.commits == 0,
  }

  val currentAtDisclosure = all {
    event.kind == "publish" implies (inp.op == "release" and inp.arg == "current"
      and s.ready and s.reaped and s.closed and not(s.fault) and s.resumed and s.transfers == 1),
    (event.kind == "publish" and Set("list", "settings", "dismiss").contains(s.route)) implies observedAppleGrant,
    s.disclosures <= 1,
    s.disclosures > 0 implies (s.result == "success" and not(Set("dismiss", "storagePut", "post").contains(s.route))),
    (s.result == "success" and s.route != "post") implies (s.ready and s.reaped and s.closed and not(s.fault)),
  }

  val atMostOneCommit = all {
    s.commits <= 1,
    s.effects <= s.commits,
    s.commits > 0 implies (Set("dismiss", "storagePut").contains(s.route) and s.transfers == 1
                           and Set("unknown", "success").contains(s.result)),
    (s.route == "dismiss" and s.commits > 0) implies s.prepared,
    (s.route == "dismiss" and event.kind == "commitTransfer") implies inp.op == "commit",
    (writing(s.route) and s.phase == "done" and s.result != "success" and s.commits == 0
                     and not(Set("help", "usage", "platform").contains(s.result))) implies s.result == "not_dispatched",
  }

  val noFallback = all {
    s.fallback == 0,
    (inp.op == "admit" and inp.arg != "current") implies s.phase == "done",
    s.probes <= 1 and s.spawns <= 1,
    s.spawns > 0 implies (s.probes == 1 and companionRoutes.contains(s.route)),
    s.scripts <= 1,
    s.route == "post" implies (s.probes == 0 and s.spawns == 0 and s.resumes == 0
                              and s.transfers == 0 and s.grants == 0 and s.commits == 0 and s.disclosures == 0),
    event.kind == "script" implies (s.route == "post" and inp.arg == "valid"),
    (inp.op == "choose" and inp.detail != "valid") implies event == silent,
  }

  val ownedUntilReaped = all {
    (killedGroup or killedLeader or graceful) implies (s.owns and s.armed),
    s.reaped implies s.waited,
    (s.reaped or s.lost) implies (not(s.owns) and not(s.armed)),
    s.armed implies (s.owns and not(s.reaped) and not(s.lost) and s.spawns == 1),
    s.guest != "" implies (s.owns or s.reaped or s.lost),
    (s.phase == "done" and s.guest != "" and not(s.reaped)) implies (s.fault and not(s.armed)),
    (inp.op == "repeatedStop" or inp.op == "retry") implies event == silent,
  }

  val deniedStaysSuspended = all {
    graceful implies s.resumed,
    s.denied implies (not(graceful) and not(s.resumed) and s.entries == 0 and s.grants == 0
                      and s.transfers == 0 and s.effects == 0 and s.disclosures == 0),
    (s.denied and continued) implies (inp.op == "resume" and event.outcome == "error"),
  }

  val orderedCleanup = all {
    s.groupKills <= 1 and s.leaderKills <= 1 and s.closeAttempts <= 2,
    killedLeader implies s.groupKills == 1,
    (s.denied and (killedGroup or killedLeader)) implies s.closeAttempts == 0,
    (s.denied and event.kind == "closeRemaining") implies
      (s.closeAttempts == 1 and (s.guest == "" or (s.groupKills == 1 and s.leaderKills == 1))),
    (s.denied and event.kind == "wait") implies event.target == leader,
    (s.denied and (event.kind == "wait" or (s.phase == "done" and s.guest != ""))) implies
      (s.groupKills == 1 and s.leaderKills == 1 and s.closeAttempts == 1),
    (s.denied and s.guest == "" and s.phase == "done") implies
      (s.groupKills == 0 and s.leaderKills == 0 and not(s.reaped) and s.closeAttempts == 1),
    (s.denied and s.guest != "" and s.phase == "done") implies s.waited,
    (s.denied and s.guest != "" and s.phase == "done" and not(s.fault)) implies s.closed and s.reaped,
  }

  val matchingReap = all {
    (event.kind == "wait" and s.reaped) implies
      (event.target == leader and event.returned == leader and Set("matching", "matchingError").contains(event.outcome)),
    (event.kind == "wait" and event.outcome == "interrupted") implies
      (s.phase == "wait" and s.owns and s.armed and not(s.reaped)),
    (s.phase == "done" and s.guest != "" and not(s.reaped)) implies s.result != "success",
  }

  val safe = all {
    verifiedBeforeResume, currentAtDispatch, currentAtDisclosure, atMostOneCommit,
    noFallback, ownedUntilReaped, deniedStaysSuspended, orderedCleanup, matchingReap,
  }

  // Negative controls add one faulty edge to the full nominal step. All use
  // the original init. Invoke them separately with refute --step.
  action guestSwapStep: bool = any {
    step,
    all {
      s.phase == "liveCheck" and s.guest != s.build,
      advance("live", "current", "", observation("liveIdentity", leader, "match"),
        s.with("phase", "verifiedSuspended").with("verified", true)),
    },
  }

  action staleCommitStep: bool = any {
    step,
    all {
      s.phase == "prepared",
      checkpoint("commit", "withdrawn", "sent", observation("commitTransfer", leader, "sent"),
        committed(s, "sent")),
    },
  }

  action cleanupContinueStep: bool = any {
    step,
    all {
      s.phase == "killGroup" and s.denied and s.guest != s.build and s.resumes == 0,
      advance("killGroup", "ok", "", observation("SIGCONT", leader, "ok"),
        s.with("resumes", 1)),
    },
  }

  action skipRebindStep: bool = any {
    step,
    all {
      s.phase == "verifiedSuspended",
      checkpoint("resume", "binding", "ok", observation("SIGCONT", leader, "ok"), resumeState(s, "ok")),
    },
  }

  action staleReadStep: bool = any {
    step,
    all {
      s.phase == "release" and apple(s.route) and not(writing(s.route)),
      checkpoint("release", "generation", "", observation("publish", 0, "complete"), released(s)),
    },
  }

  action duplicateCommitStep: bool = any {
    step,
    all {
      s.phase == "reply" and s.route == "dismiss" and s.commits == 1,
      checkpoint("commit", "current", "sent", observation("commitTransfer", leader, "sent"),
        committed(s, "sent")),
    },
  }

  action fallbackStep: bool = any {
    step,
    all {
      s.phase == "done" and inp.op == "admit" and Set("absent", "bad").contains(inp.arg),
      advance("fallback", "", "", observation("discoverAlternate", 0, "selected"),
        s.with("fallback", 1)),
    },
  }

  action deniedGraceStep: bool = any {
    step,
    all {
      s.phase == "killGroup" and s.denied,
      advance("term", "ok", "", observation("SIGTERM", group, "ok"),
        s.with("phase", "grace")),
    },
  }

  action skipGroupKillStep: bool = any {
    step,
    all {
      s.phase == "killGroup" and s.denied,
      advance("killLeader", "ok", "", observation("SIGKILL", leader, "ok"),
        s.with("leaderKills", 1).with("phase", "closeDenied")),
    },
  }

  action skipWaitAfterCloseStep: bool = any {
    step,
    all {
      s.phase == "closeDenied" and s.owns,
      advance("deniedClose", "error", "", observation("closeRemaining", 0, "error"),
        s.with("closeAttempts", 1).with("fault", true).with("armed", false).with("phase", "done")),
    },
  }

  action skipLeaderKillStep: bool = any {
    step,
    all {
      s.phase == "killLeader" and s.denied,
      advance("deniedClose", "ok", "", observation("closeRemaining", 0, "ok"),
        s.with("closeAttempts", 1).with("closed", true).with("phase", "wait")),
    },
  }

  action falseReapStep: bool = any {
    step,
    all {
      s.phase == "wait",
      advance("waitLeader", "foreign", "", observation("wait", leader, "foreign").with("returned", otherPid),
        waitState(s.with("waited", true), "matching")),
    },
  }

  action suspendTransferStep: bool = any {
    step,
    all {
      s.phase == "verifiedSuspended",
      checkpoint("request", "current", "sent", observation(requestKind(s.route), leader, "sent"),
        sentState(s, "sent")),
    },
  }

  action reusedSignalStep: bool = any {
    step,
    all {
      s.phase == "done" and s.reaped,
      advance("repeatedStop", "reusedId", "", observation("SIGKILL", leader, "ok"), s),
    },
  }

  // Directed nominal witnesses use the same actions and input domains as step.
  action selected(r: str, b: str, g: int, k: str): bool =
    init.then(choose(r, b, g, k, "valid")).then(admit("current"))

  action verified(r: str, b: str, g: int, k: str): bool =
    selected(r, b, g, k).then(spawn("selected")).then(setup("ok")).then(live("current"))

  action entered(r: str, b: str, g: int, k: str): bool =
    verified(r, b, g, k).then(resume("current", "ok")).expect(event.kind == "SIGCONT" and safe)
      .then(entry).expect(s.entries == 1 and s.resumed and safe)

  action deniedAndReaped: bool =
    killGroup("ok").expect(killedGroup and s.owns and s.resumes == 0 and safe)
      .then(killLeader("ok")).expect(killedLeader and safe)
      .then(deniedClose("ok")).expect(s.closed and not(s.reaped) and safe)
      .then(waitLeader("matching")).expect(s.reaped and not(s.armed) and not(s.owns) and s.denied and safe)

  action failedStart(r: str, fault: str): bool =
    selected(r, "A", 1, "x").then(spawn("selected")).then(setup(fault))
      .expect(s.denied and s.owns and s.resumes == 0 and safe).then(deniedAndReaped)

  action guestSwap(r: str): bool =
    selected(r, "A", 1, "x").then(spawn("substitute"))
      .expect(s.phase == "suspended" and s.guest == "B" and s.owns and safe)
      .then(setup("ok")).then(live("current"))
      .expect(event.kind == "liveIdentity" and event.outcome == "reject" and s.denied and safe)
      .then(deniedAndReaped).then(repeatedStop("reusedId")).expect(event == silent and s.reaped and safe)

  action bindingSwap(r: str): bool =
    verified(r, "B", 2, "y").then(resume("binding", ""))
      .expect(event == silent and s.denied and s.verified and s.resumes == 0 and safe).then(deniedAndReaped)

  run storage_guest_swap_run = guestSwap("storageGet")
  run inventory_guest_swap_run = guestSwap("inventory")
  run listen_guest_swap_run = guestSwap("listen")
  run apple_guest_swap_run = guestSwap("dismiss")
  run storage_binding_swap_run = bindingSwap("storageGet")
  run inventory_binding_swap_run = bindingSwap("inventory")
  run listen_binding_swap_run = bindingSwap("listen")
  run apple_binding_swap_run = bindingSwap("list")

  run storage_setup_close_run = failedStart("storageGet", "closeError")
  run voice_setup_nonblocking_run = failedStart("listen", "nonblockingError")
  run inventory_setup_close_run = failedStart("inventory", "closeError")
  run apple_setup_close_run = failedStart("dismiss", "closeError")

  run spawn_failure_run = selected("storageGet", "A", 1, "x").then(spawn("failed"))
    .expect(s.denied and not(s.owns) and safe).then(deniedClose("ok"))
    .expect(s.phase == "done" and s.closed and not(s.reaped) and not(s.waited) and safe)

  run pre_spawn_binding_run = selected("dismiss", "A", 1, "x").then(spawn("binding"))
    .expect(s.spawns == 0 and s.result == "not_dispatched" and event == silent and safe)

  run cancel_after_live_run = verified("list", "B", 2, "y").then(abort("cancelled"))
    .expect(s.verified and s.denied and s.resumes == 0 and safe).then(deniedAndReaped)

  action refusesBeforeResume(r: str, cause: str): bool =
    verified(r, "A", 1, "y").then(resume(cause, ""))
      .expect(event == silent and s.resumes == 0 and safe).then(deniedAndReaped)

  run storage_cancel_run = refusesBeforeResume("storageGet", "cancelled")
  run storage_expiry_run = refusesBeforeResume("storageGet", "expired")
  run inventory_cancel_run = refusesBeforeResume("inventory", "cancelled")
  run expire_before_resume_run = refusesBeforeResume("inventory", "expired")
  run listen_cancel_run = refusesBeforeResume("listen", "cancelled")
  run listen_expiry_run = refusesBeforeResume("listen", "expired")
  run apple_expiry_run = refusesBeforeResume("dismiss", "expired")

  run failed_resume_run = verified("dismiss", "B", 1, "x").then(resume("current", "error"))
    .expect(continued and event.outcome == "error" and event.target == leader and s.resumes == 1
            and s.denied and not(s.resumed) and safe)
    .then(killGroup("ok")).then(killLeader("ok")).then(deniedClose("ok"))
    .then(waitLeader("matching")).then(repeatedStop("again"))
    .expect(event == silent and s.resumes == 1 and s.reaped and s.transfers == 0 and safe)

  run cleanup_failures_and_eintr_run = verified("listen", "A", 1, "x").then(abort("cancelled"))
    .then(killGroup("error")).expect(killedGroup and event.outcome == "error" and safe)
    .then(killLeader("error")).expect(killedLeader and event.outcome == "error" and safe)
    .then(deniedClose("error")).expect(not(s.closed) and s.fault and s.phase == "wait" and safe)
    .then(waitLeader("interrupted")).expect(not(s.reaped) and s.owns and safe)
    .then(waitLeader("interrupted")).expect(not(s.reaped) and s.owns and safe)
    .then(waitLeader("matching")).expect(s.reaped and not(s.closed) and s.fault and safe)
    .then(repeatedStop("again")).expect(event == silent and s.closeAttempts == 1 and safe)

  action deniedWaiting: bool = verified("inventory", "B", 2, "y").then(abort("cancelled"))
    .then(killGroup("ok")).then(killLeader("ok")).then(deniedClose("ok"))

  run lost_wait_run = deniedWaiting.then(waitLeader("lost"))
    .expect(s.lost and not(s.owns) and not(s.armed) and not(s.reaped) and s.closed and s.fault and safe)
    .then(repeatedStop("reusedId")).expect(event == silent and safe)

  run wrong_wait_pid_run = deniedWaiting.then(waitLeader("foreign"))
    .expect(s.owns and not(s.armed) and not(s.reaped) and event.returned == otherPid and s.fault and safe)

  run wait_budget_run = deniedWaiting.then(waitLeader("budget"))
    .expect(s.owns and not(s.armed) and not(s.reaped) and s.fault and safe)
    .then(repeatedStop("again")).expect(event == silent and safe)

  action received(r: str): bool =
    entered(r, "A", 1, "x").then(request("current", "sent")).then(reply("complete"))

  action appleFinish: bool =
    activeClose("ok").then(killGroup("ok")).then(waitLeader("matching"))

  action voiceFinish: bool =
    activeClose("ok").then(killGroup("ok")).then(killLeader("ok"))
      .then(waitLeader("matching")).then(tailClose("ok"))

  run apple_verified_success_run = received("list").then(appleFinish)
    .expect(s.reaped and s.closed and s.disclosures == 0 and safe)
    .then(release("current")).expect(s.result == "success" and s.disclosures == 1 and safe)
    .then(repeatedStop("reusedId")).expect(event == silent and safe)

  run inventory_verified_success_run = received("inventory").then(voiceFinish)
    .then(release("current")).expect(s.disclosures == 1 and s.commits == 0 and s.reaped and safe)

  run listen_verified_success_run = received("listen").then(voiceFinish)
    .then(release("current")).expect(s.disclosures == 1 and s.commits == 0 and s.reaped and safe)

  run storage_verified_success_run = entered("storageGet", "B", 2, "y")
    .then(grant("current", "ok")).expect(event.kind == "grantTransfer" and s.transfers == 0 and safe)
    .then(request("current", "sent")).then(reply("complete"))
    .then(activeClose("ok")).then(waitLeader("matching")).then(tailClose("ok"))
    .then(release("current")).expect(s.disclosures == 1 and s.reaped and s.result == "success" and safe)

  run inventory_partial_run = entered("inventory", "B", 2, "y")
    .then(request("current", "sent")).then(reply("partial"))
    .then(activeClose("ok")).then(term("ok")).then(grace("limit"))
    .then(killGroup("ok")).then(killLeader("ok")).then(waitLeader("matching")).then(tailClose("ok"))
    .expect(s.closed and s.reaped and s.disclosures == 0 and s.result == "refused" and safe)

  run voice_output_refused_run = received("listen").then(voiceFinish).then(release("output"))
    .expect(s.disclosures == 0 and s.result == "refused" and s.reaped and safe)

  run delayed_read_revoked_run = received("settings").then(appleFinish).then(release("withdrawn"))
    .expect(s.reaped and s.disclosures == 0 and s.result == "refused" and safe)

  run request_revoked_run = entered("list", "B", 1, "y").then(request("wrongPin", ""))
    .expect(s.resumed and s.transfers == 0 and s.effects == 0 and event == silent and safe)

  action prepared: bool = entered("dismiss", "A", 1, "x")
    .then(request("current", "sent")).then(prepare("exact")).expect(s.commits == 0 and s.effects == 0 and safe)

  run wrong_prepared_selector_run = entered("dismiss", "A", 1, "y")
    .then(request("current", "sent")).then(prepare("wrongSelector"))
    .expect(s.result == "not_dispatched" and s.commits == 0 and safe)

  run stale_commit_run = prepared.then(commit("withdrawn", ""))
    .expect(s.result == "not_dispatched" and s.commits == 0 and event == silent and safe)

  run restored_pin_new_generation_run = prepared.then(commit("generation", ""))
    .expect(s.build == "A" and s.generation == 1 and s.result == "not_dispatched" and s.commits == 0 and safe)

  run native_permission_run = prepared.then(commit("permission", ""))
    .expect(s.commits == 0 and s.result == "not_dispatched" and safe)

  run commit_once_run = prepared.then(commit("current", "sent")).then(reply("complete"))
    .then(appleFinish).then(release("current")).then(retry)
    .expect(s.commits == 1 and s.effects == 1 and s.disclosures == 0 and s.result == "success" and safe)

  run lost_commit_reply_run = prepared.then(commit("current", "sent")).then(reply("lostEffect"))
    .then(activeClose("ok")).then(term("ok")).then(grace("limit")).then(killGroup("ok"))
    .then(waitLeader("lost")).then(retry)
    .expect(s.fault and not(s.reaped) and s.result == "unknown" and s.commits == 1 and s.effects == 1 and safe)

  run partial_commit_run = prepared.then(commit("current", "partialNone"))
    .then(activeClose("ok")).then(term("ok")).then(grace("limit")).then(killGroup("ok"))
    .then(waitLeader("matching")).then(retry)
    .expect(s.reaped and s.result == "unknown" and s.commits == 1 and s.effects == 0 and safe)

  run partial_storage_put_run = entered("storagePut", "B", 2, "y")
    .then(grant("current", "ok")).then(request("current", "partialEffect"))
    .then(activeClose("ok")).then(grace("limit")).then(killGroup("ok")).then(killLeader("ok"))
    .then(waitLeader("matching")).then(tailClose("ok")).then(retry)
    .expect(s.reaped and s.result == "unknown" and s.commits == 1 and s.effects == 1 and safe)

  action admissionRefused(r: str, fact: str): bool =
    init.then(choose(r, "A", 1, "x", "valid")).then(admit(fact))
      .expect(s.phase == "done" and s.fallback == 0 and s.spawns == 0 and s.resumes == 0 and safe)

  run absent_role_run = admissionRefused("inventory", "absent")
  run bad_role_run = admissionRefused("listen", "bad")
  run alternate_role_run = admissionRefused("list", "alternate")
  run scratch_host_run = admissionRefused("storageGet", "scratch")
  run bad_manifest_run = admissionRefused("storageGet", "badManifest")
  run missing_grant_run = admissionRefused("storagePut", "noGrant")

  run help_run = init.then(choose("inventory", "B", 2, "y", "help"))
    .expect(s.result == "help" and s.probes == 0 and s.spawns == 0 and safe)

  run usage_run = init.then(choose("post", "A", 1, "x", "usage"))
    .expect(s.result == "usage" and s.probes == 0 and s.scripts == 0 and safe)

  run platform_run = init.then(choose("list", "A", 1, "x", "platform"))
    .expect(s.result == "platform" and s.probes == 0 and s.spawns == 0 and safe)

  action postWith(status: str): bool = init.then(choose("post", "A", 1, "x", "valid"))
    .then(post("valid", "ok", status)).expect(s.result == "success" and s.probes == 0 and s.scripts == 1 and safe)

  run post_absent_run = postWith("absent")
  run post_bad_run = postWith("bad")
  run post_present_run = postWith("valid")
  run post_script_refusal_run = init.then(choose("post", "B", 2, "y", "valid"))
    .then(post("scriptCheck", "", "valid")).expect(s.result == "not_dispatched" and s.scripts == 0 and safe)
}
