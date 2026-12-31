// Slice B publication projection. S/H supply route and lease, B supplies
// pending work. No B operation dispatches a read or an instance operation.
module account_publication {
  type Input = {
    op: str, route: str, identity: str, mapping: str, observed: str,
    resource: str, fault: str, syscall: str,
  }
  type Publication = {
    phase: str, route: str, identity: str, work: str, locks: List[str],
    fact: str, owner: str, lost: bool, pendingLoss: bool, enteredAfterLoss: bool,
    age: int, sendAge: int, ceremonyTime: int, inviteTime: int, sessionTime: int,
    offset: int, slotState: str, nextState: str,
    committed: bool, issuedRow: bool, bystanderRow: bool, debtHash: str,
    retired: bool, delivered: bool, optionsPending: bool, cleanupDeferred: bool, cutResult: str,
  }
  type Observation = {
    bytes: int, durable: str, hash: str, acquired: str, released: List[str], priorLocks: List[str],
    releaseResult: str, priorOffset: int, priorAge: int, priorSendAge: int,
    priorRow: bool, priorDebt: str,
  }

  pure val noInput: Input = {
    op: "init", route: "na", identity: "na", mapping: "na", observed: "na",
    resource: "na", fault: "na", syscall: "na",
  }
  pure val noEffect: Observation = {
    bytes: 0, durable: "none", hash: "none", acquired: "none", released: [], priorLocks: [],
    releaseResult: "na", priorOffset: 0, priorAge: 0, priorSendAge: 0,
    priorRow: false, priorDebt: "none",
  }
  pure val cold: Publication = {
    phase: "idle", route: "none", identity: "none", work: "none", locks: [],
    fact: "exact", owner: "exact", lost: false, pendingLoss: false, enteredAfterLoss: false,
    age: 0, sendAge: 0, ceremonyTime: 0, inviteTime: 0, sessionTime: 0,
    offset: 0, slotState: "empty", nextState: "empty",
    committed: false, issuedRow: false, bystanderRow: true, debtHash: "none",
    retired: false, delivered: false, optionsPending: false, cleanupDeferred: false, cutResult: "none",
  }
  var s: Publication
  var inp: Input
  var result: str
  var effect: Observation

  pure val routes = Set(
    "registerOptions", "loginOptions", "enrollFinish", "loginFinish",
    "mappedStatus", "signedOut", "logoutAck",
  )
  // Two synthetic tuples. A changed field denotes the corresponding field
  // from the other tuple; missing and uncertain never compare equal.
  pure val identities = Set("first", "second")
  pure val leaseFacts = Set("incarnation", "generation", "ticket", "missing", "uncertain",
    "clockFailure", "stop", "cancel")
  pure val ceremonyFacts = Set("ceremonyId", "challenge", "kind", "ceremonyDeadline")
  pure val invitationFacts = Set("invitationDigest", "invitationUsed", "invitationDeadline")
  pure val subjectFacts = Set("subject", "credential", "algorithm", "key", "revoked")
  pure val sessionFacts = Set("hash", "sessionExpiry", "slotId")
  pure val imageFacts = Set("imageDevice", "imageInode", "imageLinks", "imageOwner",
    "imageMode", "imageAcl", "imageSize", "imageTimes")
  pure val ownerFacts = Set("exact", "publication", "control", "record", "paths", "pins",
    "missing", "uncertain")
  pure val deadlineKinds = Set("ceremony", "invitation", "session")
  pure val deadlineInputs = Set("equal", "after")
  // A two-cut clock quotient for the original five-second send limit:
  // before (0 and 1), equal (2), after (3).
  pure val socketInputs = Set("full", "short", "eintr", "eagain", "zero", "fatal")
  pure val durableInputs = Set("ok", "failed", "uncertain")
  pure val cleanupInputs = Set("ok", "failed", "uncertain", "dbSubstituted", "rowAbsent")
  pure val acquireInputs = Set("ok", "busy", "error")
  pure val releaseInputs = Set("ok", "error")

  pure def isFinish(routeName: str): bool =
    Set("enrollFinish", "loginFinish").contains(routeName)
  pure def isOptions(routeName: str): bool =
    Set("registerOptions", "loginOptions").contains(routeName)
  pure def planLocks(routeName: str, workName: str): List[str] =
    if (workName == "cleanup") ["database"]
    else {
      val storePart = if (Set("registerOptions", "enrollFinish", "loginFinish",
        "mappedStatus").contains(routeName)) ["store"] else []
      val dbPart =
        if (workName == "insert" or
          (workName == "send" and not(isOptions(routeName))) or workName == "delete")
        ["database"] else []
      storePart.concat(dbPart).concat(["host", "exclusion"])
    }

  pure def relevantFacts(routeName: str, workName: str): Set[str] =
    if (workName == "cleanup") Set("exact")
    else {
      val base = leaseFacts.union(Set("exact"))
      val ceremony = if (isOptions(routeName) or workName == "commit") ceremonyFacts else Set()
      val invited = if (routeName == "registerOptions" or
        (routeName == "enrollFinish" and workName == "commit")) invitationFacts else Set()
      val subject = if (Set("registerOptions", "enrollFinish", "loginFinish",
        "mappedStatus").contains(routeName)) subjectFacts.union(imageFacts) else Set()
      val session = if ((workName == "send" and isFinish(routeName)) or
        routeName == "mappedStatus") sessionFacts else Set()
      val extras =
        if (workName == "commit" and routeName == "loginFinish")
          Set("backupEligibility", "counterChanged")
        else if (workName == "insert") Set("ttlOverflow", "dbFull", "slotExhausted")
        else if (routeName == "mappedStatus") Set("name")
        else if (routeName == "signedOut") Set("nowMapped")
        else if (routeName == "logoutAck") Set("notRetired", "deleteUnconfirmed", "hash")
        else Set()
      base.union(ceremony).union(invited).union(subject).union(session).union(extras)
    }

  action init = all { s' = cold, inp' = noInput, result' = "Initialized", effect' = noEffect }

  action record(afterCut: Publication, inputs: Input, outcome: str, observation: Observation): bool =
    all { s' = afterCut, inp' = inputs, result' = outcome, effect' = observation }

  // Mapped status and logout import the live mapping from the owning B
  // projection. Finishes must commit and insert here before gaining a row.
  action selectRoute(routeName: str, identityName: str, mappingName: str): bool =
    val mapped = mappingName == "mapped"
    val initialWork = if (isFinish(routeName)) "commit"
      else if (routeName == "logoutAck") "delete" else "stage"
    val afterSelect = s.with("phase", "ready").with("route", routeName)
      .with("work", initialWork).with("identity", identityName).with("issuedRow", mapped)
      .with("slotState", if (routeName == "logoutAck") "retired"
        else if (mapped) "live" else "empty")
      .with("retired", routeName == "logoutAck").with("optionsPending", isOptions(routeName))
    all {
      s.phase == "idle", not(s.lost),
      routes.contains(routeName), identities.contains(identityName),
      if (routeName == "mappedStatus") mapped
      else if (routeName == "logoutAck") Set("mapped", "absent").contains(mappingName)
      else if (routeName == "signedOut") Set("unmapped", "absent").contains(mappingName)
      else mappingName == "na",
      record(afterSelect, noInput.with("op", "selectRoute").with("route", routeName)
        .with("identity", identityName).with("mapping", mappingName), "Selected", noEffect),
    }

  // Abort owns one pre-reserved cleanup credit for an inserted finish.
  // Its hash is distinct from the existing row, even after a failed retry.
  pure def abortPublication(old: Publication, omitDebt: bool): Publication =
    val needsDelete = isFinish(old.route) and old.issuedRow and not(omitDebt)
    old.with("phase", if (needsDelete) "ready" else "done")
      .with("work", if (needsDelete) "cleanup" else "none")
      .with("locks", []).with("nextState", "empty").with("optionsPending", false)
      .with("slotState", if (isFinish(old.route)) "retired" else old.slotState)
      .with("retired", old.retired or isFinish(old.route))
      .with("debtHash", if (needsDelete) "issued" else "none")
      .with("cutResult", "none")

  action stageWithFault(frameInput: str, omitDebt: bool): bool =
    val old = s
    val staged = old.with("work", "send").with("age", 0).with("sendAge", 0)
      .with("offset", 0).with("nextState", if (old.route == "loginFinish") "pending" else "empty")
    val ok = frameInput == "ok" and not(old.lost) and not(old.pendingLoss)
    val failed = abortPublication(old.with("lost", old.lost or old.pendingLoss)
      .with("pendingLoss", false), omitDebt)
    all {
      old.phase == "ready", old.work == "stage", Set("ok", "format", "capacity").contains(frameInput),
      record(if (ok) staged else failed, noInput.with("op", "stage").with("fault", frameInput),
        if (ok) "Staged" else if (failed.debtHash == "issued") "CleanupPending" else "Aborted",
        noEffect.with("priorRow", old.issuedRow)),
    }

  action stageFrame(frameInput: str): bool = stageWithFault(frameInput, false)

  action observeFact(observedFact: str): bool =
    val old = s
    val liveSignal = leaseFacts.contains(observedFact)
    all {
      Set("ready", "acquire", "cut").contains(old.phase),
      relevantFacts(old.route, old.work).contains(observedFact),
      // Storage facts are immutable once their applicable lock is held.
      liveSignal or old.locks.length() == 0,
      record(old.with("fact", observedFact),
        noInput.with("op", "observeFact").with("observed", observedFact), "Observed", noEffect),
    }

  // Each referenced deadline stays original and advances independently,
  // including while storage locks are held. Finish delivery uses the session
  // expiry, never the consumed ceremony or invitation deadline.
  action advanceDeadline(deadlineName: str, boundary: str): bool =
    val old = s
    val nextTime = if (boundary == "equal") 1 else 2
    val checksCeremony = isOptions(old.route) or old.work == "commit"
    val checksInvite = old.route == "registerOptions" or
      (old.route == "enrollFinish" and old.work == "commit")
    val checksSession = (isFinish(old.route) and old.work == "send") or old.route == "mappedStatus"
    val advances =
      if (deadlineName == "ceremony") checksCeremony and nextTime > old.ceremonyTime
      else if (deadlineName == "invitation") checksInvite and nextTime > old.inviteTime
      else checksSession and nextTime > old.sessionTime
    val updated =
      if (deadlineName == "ceremony") old.with("ceremonyTime", nextTime)
      else if (deadlineName == "invitation") old.with("inviteTime", nextTime)
      else old.with("sessionTime", nextTime)
    all {
      Set("ready", "acquire", "cut").contains(old.phase), old.work != "cleanup",
      deadlineKinds.contains(deadlineName), deadlineInputs.contains(boundary), advances,
      record(updated, noInput.with("op", "advanceDeadline").with("resource", deadlineName)
        .with("observed", boundary), "Observed", noEffect),
    }

  action observeOwner(observedOwner: str): bool =
    val old = s
    all {
      Set("ready", "acquire", "cut", "done").contains(old.phase),
      ownerFacts.contains(observedOwner), not(old.locks.indices().exists(i => old.locks.nth(i) == "host")),
      record(old.with("owner", observedOwner),
        noInput.with("op", "observeOwner").with("observed", observedOwner), "Observed", noEffect),
    }

  action observeLoss: bool =
    val old = s
    val held = old.locks.indices().exists(i => old.locks.nth(i) == "exclusion")
    all {
      old.phase != "idle", not(old.lost), not(old.pendingLoss),
      record(old.with("pendingLoss", held).with("lost", not(held)),
        noInput.with("op", "observeLoss").with("observed", "hostLoss"),
        if (held) "LossPending" else "Lost", noEffect),
    }

  action retireSlot: bool =
    val old = s
    all {
      old.phase == "ready", old.work == "send", Set("provisional", "live").contains(old.slotState),
      record(old.with("retired", true).with("slotState", "retired").with("nextState", "empty"),
        noInput.with("op", "retireSlot"), "Retired", noEffect),
    }

  action tick: bool =
    val old = s
    all {
      Set("ready", "acquire", "cut", "release").contains(old.phase),
      old.work == "send", old.age < 3,
      record(old.with("age", old.age + 1)
        .with("sendAge", if (old.sendAge < 3) old.sendAge + 1 else 3),
        noInput.with("op", "tick").with("observed", "advance"), "Observed", noEffect),
    }

  action beginWithLossCheck(ignorePending: bool): bool =
    val old = s
    val pending = old.pendingLoss and not(ignorePending)
    val forbidden = old.work != "cleanup" and (old.lost or pending)
    val denied = abortPublication(old.with("lost", old.lost or pending)
      .with("pendingLoss", false).with("enteredAfterLoss", old.pendingLoss), false)
    val started = old.with("phase", "acquire").with("enteredAfterLoss", old.pendingLoss)
      .with("lost", old.lost or (pending and old.work == "cleanup"))
      .with("pendingLoss", old.pendingLoss and not(pending and old.work == "cleanup"))
      .with("cutResult", "none")
    all {
      old.phase == "ready", Set("send", "commit", "insert", "delete", "cleanup").contains(old.work),
      record(if (forbidden) denied else started, noInput.with("op", "begin"),
        if (forbidden) "Lost" else "Acquiring", noEffect),
    }

  action beginAttempt: bool = beginWithLossCheck(false)

  action acquireWithOrder(lockFault: str, invert: bool): bool =
    val old = s
    val resources = planLocks(old.route, old.work)
    val depth = old.locks.length()
    all {
      old.phase == "acquire", depth < resources.length(), acquireInputs.contains(lockFault),
      {
        val expected = resources.nth(depth)
        val actual = if (invert and expected == "store") "host" else expected
        val success = lockFault == "ok"
        val acquired = if (success) old.locks.append(actual) else old.locks
        val phaseAfter = if (not(success)) "release"
          else if (acquired == resources) "cut" else "acquire"
        val outcome = if (success) "Acquired" else if (lockFault == "busy") "Busy" else "Uncertain"
        val afterAcquire = old.with("phase", phaseAfter).with("locks", acquired)
          .with("cutResult", if (success) "none" else outcome)
        record(afterAcquire, noInput.with("op", "acquire").with("resource", expected)
          .with("fault", lockFault), outcome,
          noEffect.with("acquired", if (success) actual else "none"))
      },
    }

  action acquireLock(lockFault: str): bool = acquireWithOrder(lockFault, false)

  pure def routeFence(old: Publication, change: str): bool =
    val factOk = old.fact == "exact" or
      (change == "staleImage" and imageFacts.contains(old.fact)) or
      (change == "resumeRevoked" and old.offset == 1 and old.fact == "revoked")
    val leaseOk = not(old.retired) or old.route == "logoutAck" or change == "retiredSend"
    val current = old.owner == "exact" and not(old.lost) and factOk and leaseOk
    val ceremonyOk = old.ceremonyTime == 0 or (not(isOptions(old.route)) and old.work != "commit")
    val inviteOk = old.inviteTime == 0 or
      (old.route != "registerOptions" and (old.route != "enrollFinish" or old.work != "commit"))
    val sessionOk = old.sessionTime == 0 or
      (old.route != "mappedStatus" and (not(isFinish(old.route)) or old.work != "send"))
    val timeOk = ceremonyOk and inviteOk and sessionOk and (old.work != "send" or old.sendAge < 2)
    (current and timeOk) or (change == "skipFence" and old.work == "send" and old.offset == 0)

  // The syscall or durable mutation is the only effect in this exclusion.
  // Offset classes are zero, a positive prefix, and the exact full length.
  action effectWithFault(syscallInput: str, change: str): bool =
    val old = s
    val sending = old.work == "send"
    val cleaning = old.work == "cleanup"
    val fenceOk = if (cleaning) syscallInput != "dbSubstituted" else routeFence(old, change)
    val nextOffset = if (not(fenceOk) or not(sending)) old.offset
      else if (syscallInput == "full") 2 else if (syscallInput == "short") 1 else old.offset
    val writeBytes = if (not(fenceOk) or not(sending)) 0
      else if (syscallInput == "full") 2 - old.offset else if (syscallInput == "short") 1 else 0
    val mutation = fenceOk and not(sending) and syscallInput == "ok"
    val deletion = mutation and Set("cleanup", "delete").contains(old.work)
    val hashKey = if (not(deletion)) "none" else if (change == "wrongDelete") "bystander"
      else if (cleaning) old.debtHash else "issued"
    val outcome =
      if (not(fenceOk)) "FenceRefused"
      else if (sending) {
        if (syscallInput == "full") "Full"
        else if (Set("short", "eintr", "eagain").contains(syscallInput)) "Pending"
        else "WriteFailed"
      } else if (mutation) "Applied"
      else if (cleaning and syscallInput == "rowAbsent") "ConfirmedAbsent"
      else "MutationFailed"
    val rowAfter = if (old.work == "insert" and mutation) true
      else if (old.work == "insert" and fenceOk and syscallInput == "uncertain") true
      else if (hashKey == "issued") false
      else old.issuedRow
    val afterEffect = old.with("phase", "release").with("cutResult", outcome)
      .with("offset", nextOffset)
      .with("lost", old.lost or (not(cleaning) and old.owner != "exact"))
      .with("sendAge", if (change == "resetAge" and writeBytes > 0) 0 else old.sendAge)
      .with("committed", old.committed or (mutation and old.work == "commit"))
      .with("issuedRow", rowAfter).with("bystanderRow", old.bystanderRow and hashKey != "bystander")
      .with("slotState", if (mutation and old.work == "insert") "provisional" else old.slotState)
    all {
      old.phase == "cut",
      if (sending) socketInputs.contains(syscallInput)
      else if (cleaning) cleanupInputs.contains(syscallInput) and
        (syscallInput != "rowAbsent" or not(old.issuedRow))
      else durableInputs.contains(syscallInput),
      record(afterEffect, noInput.with("op", "effect").with("syscall", syscallInput), outcome,
        noEffect.with("bytes", writeBytes).with("durable", if (mutation) old.work else "none")
          .with("hash", hashKey).with("priorOffset", old.offset).with("priorAge", old.age)
          .with("priorSendAge", old.sendAge).with("priorRow", old.issuedRow)
          .with("priorDebt", old.debtHash)),
    }

  action attemptEffect(syscallInput: str): bool = effectWithFault(syscallInput, "none")

  pure def unwind(heldLocks: List[str]): List[str] =
    heldLocks.foldl([], (released, resourceName) => [resourceName].concat(released))

  action releaseWithFault(releaseInput: str, change: str): bool =
    val old = s
    val released = unwind(old.locks)
    val cleanRelease = releaseInput == "ok"
    val sending = old.work == "send"
    val cleaning = old.work == "cleanup"
    val completion = sending and old.cutResult == "Full" and
      (cleanRelease or change == "failedRelease")
    val partial = sending and old.cutResult == "Pending" and cleanRelease
    val promotes = completion and isFinish(old.route) and not(old.pendingLoss)
    val activates = (promotes or (partial and change == "earlyNext")) and old.nextState == "pending"
    val base = old.with("locks", []).with("cutResult", "none")
    val finalized = base.with("phase", "done").with("work", "none")
    val aborted = abortPublication(base, false)
    val advances = old.cutResult == "Applied" and cleanRelease
    val cleaned = cleaning and cleanRelease and Set("Applied", "ConfirmedAbsent").contains(old.cutResult)
    val afterRelease =
      if (completion) finalized.with("delivered", true).with("slotState",
        if (promotes) "live" else if (isFinish(old.route)) "retired" else old.slotState)
        .with("nextState", if (activates) "active" else "empty")
        .with("retired", old.retired or (isFinish(old.route) and not(promotes)))
        .with("lost", old.lost or old.pendingLoss).with("pendingLoss", false)
      else if (partial) base.with("phase", "ready")
        .with("nextState", if (activates) "active" else old.nextState)
      else if (cleaned) finalized.with("debtHash", "none")
      else if (cleaning) base.with("phase", "ready").with("cleanupDeferred", true)
      else if (advances) base.with("phase", "ready")
        .with("work", if (old.work == "commit") "insert" else "stage")
      else aborted
    val denied =
      if (old.offset != 0 or old.owner != "exact" or old.lost or old.pendingLoss or (old.retired and old.route != "logoutAck"))
        "Aborted"
      else if (old.cutResult == "FenceRefused" and old.fact == "revoked") "Refused401"
      else if (Set("Busy", "Uncertain", "FenceRefused").contains(old.cutResult)) "Refused503"
      else "Aborted"
    val outcome =
      if (completion) "Complete"
      else if (partial) "Pending"
      else if (cleaned) "Aborted"
      else if (cleaning) "CleanupUnresolved"
      else if (advances) "Committed"
      else if (aborted.debtHash == "issued") "CleanupPending"
      else if (cleanRelease) denied
      else "Aborted"
    all {
      old.phase == "release", releaseInputs.contains(releaseInput),
      releaseInput == "ok" or old.locks.length() > 0,
      record(afterRelease, noInput.with("op", "release").with("fault", releaseInput), outcome,
        noEffect.with("released", released).with("priorLocks", old.locks).with("releaseResult", releaseInput)
          .with("priorOffset", old.offset).with("priorRow", old.issuedRow)
          .with("priorDebt", old.debtHash)),
    }

  action releaseLocks(releaseInput: str): bool = releaseWithFault(releaseInput, "none")

  action pollSocket: bool =
    val old = s
    all {
      old.phase == "ready", old.work == "send", old.locks == [],
      record(old, noInput.with("op", "poll"), "Parked", noEffect),
    }

  action terminal: bool =
    val old = s
    all {
      old.phase == "done",
      record(old.with("lost", old.lost or old.pendingLoss).with("pendingLoss", false),
        noInput.with("op", "terminal"), "Terminal", noEffect),
    }

  action stageStep: bool = {
    nondet frameInput = Set("ok", "format", "capacity").oneOf()
    stageFrame(frameInput)
  }

  action attemptStep: bool =
    if (s.work == "send") {
      nondet sendInput = socketInputs.oneOf()
      attemptEffect(sendInput)
    } else if (s.work == "cleanup") {
      nondet cleanupInput = cleanupInputs.oneOf()
      attemptEffect(cleanupInput)
    } else {
      nondet dbInput = durableInputs.oneOf()
      attemptEffect(dbInput)
    }

  // These replayable refusal probes show what the denied continuation would
  // have attempted. Neither can acquire a lock or call send after denial.
  action probeDenied(inputs: Input): bool =
    val old = s
    all {
      old.phase == "done", old.lost, old.enteredAfterLoss,
      record(old, inputs, "Lost", noEffect),
    }

  action retryAcquire(resourceName: str): bool =
    val old = s
    if (old.phase == "done") probeDenied(noInput.with("op", "acquire")
      .with("resource", resourceName).with("fault", "ok"))
    else {
      val resources = planLocks(old.route, old.work)
      val depth = old.locks.length()
      if (old.phase == "acquire" and depth < resources.length())
        all { resources.nth(depth) == resourceName, acquireLock("ok") }
      else all { false, s' = s, inp' = inp, result' = result, effect' = effect }
    }

  action retrySend: bool =
    if (s.phase == "done") probeDenied(noInput.with("op", "effect").with("syscall", "full"))
    else attemptEffect("full")

  action step: bool = any {
    {
      nondet routeName = routes.oneOf()
      nondet identityName = identities.oneOf()
      val mappings = if (routeName == "logoutAck") Set("mapped", "absent")
        else if (routeName == "mappedStatus") Set("mapped")
        else if (routeName == "signedOut") Set("absent", "unmapped") else Set("na")
      nondet mappingName = mappings.oneOf()
      selectRoute(routeName, identityName, mappingName)
    },
    stageStep,
    {
      nondet observedFact = relevantFacts(s.route, s.work).oneOf()
      observeFact(observedFact)
    },
    {
      nondet observedOwner = ownerFacts.oneOf()
      observeOwner(observedOwner)
    },
    {
      nondet deadlineName = deadlineKinds.oneOf()
      nondet boundary = deadlineInputs.oneOf()
      advanceDeadline(deadlineName, boundary)
    },
    observeLoss,
    retireSlot,
    tick,
    beginAttempt,
    {
      nondet lockFault = acquireInputs.oneOf()
      acquireLock(lockFault)
    },
    attemptStep,
    {
      nondet releaseInput = releaseInputs.oneOf()
      releaseLocks(releaseInput)
    },
    pollSocket,
    {
      nondet resourceName = Set("store", "database", "host", "exclusion").oneOf()
      retryAcquire(resourceName)
    },
    retrySend,
    terminal,
  }

  // Cleanup is authorized by the reserved deletion key and pinned database.
  pure def isProtectedCut(observation: Observation): bool =
    observation.bytes > 0 or (observation.durable != "none" and observation.durable != "cleanup")

  pure def revocationSafeAtCut(observation: Observation, fact: str): bool =
    isProtectedCut(observation) implies fact != "revoked"

  // These obligations read observations at the effect cut, not routeFence
  // or any recorded permission. A loss recorded while excluded is ordered
  // after this cut; one already pending on entry is ordered before it.
  val wrote = effect.bytes > 0
  val mutated = effect.durable != "none"
  val protectedCut = isProtectedCut(effect)
  val invertLocksSafe =
    s.locks == planLocks(s.route, s.work).slice(0, s.locks.length())
  val skipFenceSafe = protectedCut implies all {
    inp.op == "effect",
    s.locks.indices().exists(i => s.locks.nth(i) == "exclusion"),
    s.owner == "exact",
    not(s.lost),
    not(leaseFacts.contains(s.fact)),
    (s.work == "send") implies (effect.priorAge < 2),
    (s.work == "commit" or isOptions(s.route)) implies s.ceremonyTime == 0,
    (s.route == "registerOptions" or (s.route == "enrollFinish" and s.work == "commit"))
      implies s.inviteTime == 0,
    (s.route == "mappedStatus" or (isFinish(s.route) and s.work == "send")) implies s.sessionTime == 0,
  }
  val staleImageSafe = protectedCut implies not(imageFacts.contains(s.fact))
  val retiredSendSafe = wrote implies (not(s.retired) or s.route == "logoutAck")
  val resumeRevokedSafe = revocationSafeAtCut(effect, s.fact)
  val pendingLossSafe = protectedCut implies not(s.enteredAfterLoss)
  val resetAgeSafe = (s.work == "send" and wrote) implies
    (s.age == effect.priorAge and s.sendAge == effect.priorSendAge and s.age == s.sendAge)
  val earlyNextSafe = (inp.op == "release" and s.nextState == "active") implies
    (s.offset == 2 and result == "Complete" and s.route == "loginFinish")
  val failedReleaseSafe = (result == "Complete") implies
    (s.offset == 2 and s.locks == [] and effect.releaseResult == "ok")
  val orphanAbortSafe = (s.phase == "done" and isFinish(s.route) and
    not(s.delivered)) implies not(s.issuedRow)
  val wrongDeleteSafe = s.bystanderRow and
    ((effect.durable == "cleanup") implies
      (effect.priorDebt == "issued" and effect.hash == effect.priorDebt and
        s.locks == ["database"]))
  val routeFactsSafe = protectedCut implies
    (Set("exact", "revoked").contains(s.fact) or imageFacts.contains(s.fact))
  val releaseOrderSafe = (inp.op == "release") implies all {
    s.locks == [],
    effect.priorLocks.length() == effect.released.length(),
    effect.released.indices().forall(i =>
      effect.released.nth(i) == effect.priorLocks.nth(effect.priorLocks.length() - i - 1)),
  }
  val stagedRouteSafe = wrote implies all {
    isOptions(s.route) implies s.optionsPending,
    isFinish(s.route) implies (s.committed and s.issuedRow),
    (s.route == "signedOut" or s.route == "logoutAck") implies (not(s.issuedRow) and s.nextState == "empty"),
    (s.route != "loginFinish") implies s.nextState == "empty",
  }
  val mutationOrderSafe = (effect.durable == "insert") implies
    (s.committed and not(effect.priorRow) and s.issuedRow and s.slotState == "provisional")
  val deleteOrderSafe = (effect.durable == "delete") implies
    (s.route == "logoutAck" and s.retired and not(s.issuedRow))
  val outputOrderSafe = all {
    wrote implies (effect.priorOffset < 2 and s.offset > 0 and
      Set("short", "full").contains(inp.syscall)),
    (inp.op == "release" and s.slotState == "live" and isFinish(s.route)) implies result == "Complete",
    (s.debtHash != "none") implies
      (isFinish(s.route) and s.slotState == "retired" and s.work == "cleanup" and s.nextState == "empty"),
    (s.phase == "ready" or s.phase == "done") implies s.locks == [],
    (s.phase == "done" and isOptions(s.route) and not(s.delivered)) implies not(s.optionsPending),
    (inp.op == "terminal") implies (not(wrote) and not(mutated)),
  }

  val safe = invertLocksSafe and skipFenceSafe and staleImageSafe and retiredSendSafe and
    resumeRevokedSafe and pendingLossSafe and resetAgeSafe and earlyNextSafe and
    failedReleaseSafe and orphanAbortSafe and wrongDeleteSafe and routeFactsSafe and
    releaseOrderSafe and stagedRouteSafe and mutationOrderSafe and deleteOrderSafe and outputOrderSafe

  // Directed witness prefixes use the same actions as exhaustive step.
  action hostCut = acquireLock("ok").then(acquireLock("ok"))
    .expect(s.phase == "cut")
  action storeCut = acquireLock("ok").then(hostCut)
  action databaseCut = acquireLock("ok").then(hostCut)
  action storeDatabaseCut = acquireLock("ok").then(databaseCut)
  action onlyDatabaseCut = acquireLock("ok").expect(s.phase == "cut")
  action registerReady = init.then(selectRoute("registerOptions", "first", "na"))
    .then(stageFrame("ok")).expect(s.work == "send" and s.offset == 0 and safe)
  action loginOptionsReady = init.then(selectRoute("loginOptions", "second", "na"))
    .then(stageFrame("ok")).expect(s.work == "send" and s.offset == 0 and safe)
  action mappedReady = init.then(selectRoute("mappedStatus", "second", "mapped"))
    .then(stageFrame("ok")).expect(s.slotState == "live" and s.nextState == "empty" and safe)
  // Check the invariant with revocation at both observed durable cuts, without
  // changing the nominal inputs recorded for replay.
  action finishInserted(routeName: str): bool =
    init.then(selectRoute(routeName, "first", "na"))
      .then(beginAttempt).then(storeCut).then(attemptEffect("ok"))
      .expect(effect.durable == "commit" and s.committed and not(s.issuedRow) and safe and
        not(revocationSafeAtCut(effect, "revoked")))
      .then(releaseLocks("ok")).expect(s.work == "insert")
      .then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("ok"))
      .expect(effect.durable == "insert" and s.slotState == "provisional" and safe and
        not(revocationSafeAtCut(effect, "revoked")))
      .then(releaseLocks("ok")).expect(s.work == "stage" and s.issuedRow)
  action loginReady = finishInserted("loginFinish").then(stageFrame("ok"))
    .expect(s.nextState == "pending" and s.offset == 0 and safe)
  action loginPrefix = loginReady.then(beginAttempt).then(storeDatabaseCut)
    .then(attemptEffect("short")).expect(effect.bytes == 1 and s.offset == 1 and safe)
    .then(releaseLocks("ok")).expect(result == "Pending" and s.nextState == "pending" and safe)
  action cleanupReady = finishInserted("loginFinish").then(stageFrame("format"))
    .expect(result == "CleanupPending" and s.debtHash == "issued" and s.issuedRow and safe)
  action cleanupBusy = cleanupReady.then(beginAttempt).then(acquireLock("busy"))
    .then(releaseLocks("ok")).expect(result == "CleanupUnresolved" and s.issuedRow and safe)

  run registerOptions_run = registerReady.then(beginAttempt).then(storeCut)
    .then(attemptEffect("full")).expect(effect.bytes == 2 and s.nextState == "empty" and safe)
    .then(releaseLocks("ok")).expect(result == "Complete" and safe)
  run loginOptions_run = loginOptionsReady.then(beginAttempt).then(hostCut)
    .then(attemptEffect("full")).expect(effect.bytes == 2 and s.nextState == "empty" and safe)
    .then(releaseLocks("ok")).expect(result == "Complete" and safe)
  run enrollDelivery_run = finishInserted("enrollFinish").then(stageFrame("ok"))
    .then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("full"))
    .expect(s.slotState == "provisional" and effect.bytes == 2 and safe)
    .then(releaseLocks("ok")).expect(result == "Complete" and s.slotState == "live" and s.nextState == "empty" and safe)
  run loginDelivery_run = loginReady.then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("full"))
    .expect(s.slotState == "provisional" and s.nextState == "pending" and safe)
    .then(releaseLocks("ok")).expect(result == "Complete" and s.slotState == "live" and s.nextState == "active" and safe)
  run mappedStatus_run = mappedReady.then(beginAttempt).then(storeDatabaseCut)
    .then(attemptEffect("full")).then(releaseLocks("ok"))
    .expect(result == "Complete" and s.slotState == "live" and s.nextState == "empty" and safe)
  run signedOut_run = init.then(selectRoute("signedOut", "first", "unmapped")).then(stageFrame("ok"))
    .then(beginAttempt).then(databaseCut).then(attemptEffect("full")).then(releaseLocks("ok"))
    .expect(result == "Complete" and s.slotState == "empty" and s.nextState == "empty" and safe)
  run logoutAck_run = init.then(selectRoute("logoutAck", "second", "mapped"))
    .expect(s.slotState == "retired" and s.issuedRow and safe)
    .then(beginAttempt).then(databaseCut).then(attemptEffect("ok"))
    .expect(effect.durable == "delete" and not(s.issuedRow) and safe)
    .then(releaseLocks("ok")).then(stageFrame("ok"))
    .then(beginAttempt).then(databaseCut).then(attemptEffect("full")).then(releaseLocks("ok"))
    .expect(result == "Complete" and s.slotState == "retired" and s.nextState == "empty" and safe)
  run busyStore_run = registerReady.then(beginAttempt).then(acquireLock("busy"))
    .expect(result == "Busy" and s.locks == [] and safe)
    .then(releaseLocks("ok")).expect(result == "Refused503" and effect.released == [] and safe)
  run busyDatabase_run = mappedReady.then(beginAttempt).then(acquireLock("ok")).then(acquireLock("busy"))
    .expect(result == "Busy" and s.locks == ["store"] and safe)
    .then(releaseLocks("ok")).expect(result == "Refused503" and effect.released == ["store"] and safe)
  run busyHost_run = mappedReady.then(beginAttempt).then(acquireLock("ok")).then(acquireLock("ok"))
    .then(acquireLock("busy")).expect(result == "Busy" and s.locks == ["store", "database"] and safe)
    .then(releaseLocks("ok")).expect(result == "Refused503" and effect.released == ["database", "store"] and safe)
  run shortComplete_run = loginPrefix.then(pollSocket)
    .then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("short")).then(releaseLocks("ok"))
    .expect(result == "Pending" and s.offset == 1 and safe)
    .then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("full"))
    .expect(effect.bytes == 1 and s.offset == 2 and safe)
    .then(releaseLocks("ok")).expect(result == "Complete" and s.nextState == "active" and safe)
  run interrupted_run = loginOptionsReady.then(beginAttempt).then(hostCut).then(attemptEffect("eintr"))
    .expect(effect.bytes == 0 and s.offset == 0 and safe)
    .then(releaseLocks("ok")).expect(result == "Pending" and s.locks == [] and safe)
    .then(beginAttempt).then(hostCut).then(attemptEffect("full")).then(releaseLocks("ok"))
    .expect(result == "Complete" and safe)
  run wouldBlock_run = loginPrefix.then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("eagain"))
    .expect(effect.bytes == 0 and s.offset == 1 and safe)
    .then(releaseLocks("ok")).expect(result == "Pending" and s.locks == [] and s.nextState == "pending" and safe)
  run zeroWrite_run = loginOptionsReady.then(beginAttempt).then(hostCut).then(attemptEffect("zero"))
    .expect(result == "WriteFailed" and effect.bytes == 0 and safe)
    .then(releaseLocks("ok")).expect(result == "Aborted" and safe)
  run fatalWrite_run = loginPrefix.then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("fatal"))
    .expect(result == "WriteFailed" and effect.bytes == 0 and safe)
    .then(releaseLocks("ok")).expect(result == "CleanupPending" and s.nextState == "empty" and safe)
  run agedPrefix_run = loginPrefix.then(tick).then(tick)
    .expect(s.age == 2 and s.sendAge == 2 and safe)
    .then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("full"))
    .expect(result == "FenceRefused" and effect.bytes == 0 and safe)
    .then(releaseLocks("ok")).expect(result == "CleanupPending" and safe)
  run revokeFirst_run = mappedReady.then(observeFact("revoked")).then(beginAttempt)
    .then(storeDatabaseCut).then(attemptEffect("full"))
    .expect(result == "FenceRefused" and effect.bytes == 0 and safe)
    .then(releaseLocks("ok")).expect(result == "Refused401" and safe)
  run revokeResume_run = loginPrefix.then(observeFact("revoked")).then(beginAttempt)
    .then(storeDatabaseCut).then(attemptEffect("full"))
    .expect(result == "FenceRefused" and effect.bytes == 0 and s.offset == 1 and safe)
    .then(releaseLocks("ok")).expect(result == "CleanupPending" and safe)
  run lossFirst_run = registerReady.then(observeLoss).then(beginAttempt)
    .expect(result == "Lost" and s.phase == "done" and effect.bytes == 0 and safe)
  run lossPending_run = registerReady.then(beginAttempt).then(storeCut).then(observeLoss)
    .expect(s.pendingLoss and not(s.lost) and safe)
    .then(attemptEffect("short")).expect(effect.bytes == 1 and safe)
    .then(releaseLocks("ok")).then(beginAttempt)
    .expect(result == "Lost" and s.lost and effect.bytes == 0 and safe)
  run restoreLoss_run = registerReady.then(observeOwner("record")).then(beginAttempt).then(storeCut)
    .then(attemptEffect("full")).expect(result == "FenceRefused" and effect.bytes == 0 and s.lost and safe)
    .then(releaseLocks("ok")).then(observeOwner("exact")).then(terminal)
    .expect(s.lost and s.phase == "done" and effect.bytes == 0 and safe)
  run releaseFailure_run = loginReady.then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("full"))
    .expect(effect.bytes == 2 and s.slotState == "provisional" and safe)
    .then(releaseLocks("error")).expect(result == "CleanupPending" and s.nextState == "empty" and safe)
  run stageFailure_run = cleanupReady.expect(s.offset == 0 and s.committed and s.nextState == "empty" and safe)
  run cleanupRetry_run = cleanupBusy.then(beginAttempt).then(onlyDatabaseCut).then(attemptEffect("ok"))
    .expect(effect.hash == "issued" and not(s.issuedRow) and s.bystanderRow and safe and
      effect.durable == "cleanup" and revocationSafeAtCut(effect, "revoked"))
    .then(releaseLocks("ok")).expect(result == "Aborted" and s.debtHash == "none" and safe)
  run cleanupFailed_run = cleanupReady.then(beginAttempt).then(onlyDatabaseCut).then(attemptEffect("dbSubstituted"))
    .expect(result == "FenceRefused" and effect.hash == "none" and s.issuedRow and safe)
    .then(releaseLocks("ok")).expect(result == "CleanupUnresolved" and s.debtHash == "issued" and safe)

  run resumeIdle_disabled = init.then(beginAttempt.fail())
  run pollLocked_disabled = loginOptionsReady.then(beginAttempt).then(acquireLock("ok"))
    .then(pollSocket.fail())

  action skipFenceCut = loginOptionsReady.then(observeFact("ticket")).then(beginAttempt).then(hostCut)
  action staleImageCut = registerReady.then(observeFact("imageInode")).then(beginAttempt).then(storeCut)
  action retiredSendCut = mappedReady.then(retireSlot).then(beginAttempt).then(storeDatabaseCut)
  action resumeRevokedCut = loginPrefix.then(observeFact("revoked")).then(beginAttempt).then(storeDatabaseCut)
  action pendingLossReady = registerReady.then(beginAttempt).then(storeCut).then(observeLoss)
    .then(attemptEffect("short")).expect(effect.bytes == 1 and safe)
    .then(releaseLocks("ok")).expect(s.pendingLoss and s.offset == 1 and safe)
  action resetAgeCut = loginOptionsReady.then(tick).then(beginAttempt).then(hostCut)
  action earlyNextCut = loginReady.then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("short"))
  action failedReleaseCut = loginReady.then(beginAttempt).then(storeDatabaseCut).then(attemptEffect("full"))
  action wrongDeleteCut = cleanupBusy.then(beginAttempt).then(onlyDatabaseCut)

  run controlinvertLocks_run = registerReady.then(beginAttempt).expect(safe)
    .then(acquireLock("ok")).expect(effect.acquired == "store" and invertLocksSafe)
  run controlskipFence_run = skipFenceCut.expect(safe)
    .then(attemptEffect("full")).expect(result == "FenceRefused" and effect.bytes == 0 and skipFenceSafe)
  run controlstaleImage_run = staleImageCut.expect(safe)
    .then(attemptEffect("full")).expect(result == "FenceRefused" and effect.bytes == 0 and staleImageSafe)
  run controlretiredSend_run = retiredSendCut.expect(safe)
    .then(attemptEffect("full")).expect(result == "FenceRefused" and effect.bytes == 0 and retiredSendSafe)
  run controlresumeRevoked_run = resumeRevokedCut.expect(safe)
    .then(attemptEffect("full")).expect(result == "FenceRefused" and effect.bytes == 0 and resumeRevokedSafe)
  run controlpendingLoss_run = pendingLossReady.expect(safe)
    .then(beginAttempt).expect(result == "Lost" and s.lost and pendingLossSafe and safe)
    .then(retryAcquire("store")).then(retryAcquire("host")).then(retryAcquire("exclusion"))
    .then(retrySend).expect(result == "Lost" and effect.bytes == 0 and pendingLossSafe and safe)
  run controlresetAge_run = resetAgeCut.expect(safe)
    .then(attemptEffect("short")).expect(effect.bytes == 1 and s.sendAge == 1 and resetAgeSafe)
  run controlearlyNext_run = earlyNextCut.expect(safe)
    .then(releaseLocks("ok")).expect(result == "Pending" and s.nextState == "pending" and earlyNextSafe)
  run controlfailedRelease_run = failedReleaseCut.expect(safe)
    .then(releaseLocks("error")).expect(result == "CleanupPending" and s.nextState == "empty" and failedReleaseSafe)
  run controlorphanAbort_run = finishInserted("loginFinish").expect(safe)
    .then(stageFrame("format")).expect(result == "CleanupPending" and s.debtHash == "issued" and orphanAbortSafe)
  run controlwrongDelete_run = wrongDeleteCut.expect(safe)
    .then(attemptEffect("ok")).expect(effect.hash == "issued" and s.bystanderRow and wrongDeleteSafe)

  run invertLocks_counterexample_run = registerReady.then(beginAttempt).expect(safe)
    .then(acquireWithOrder("ok", true)).expect(effect.acquired == "host" and not(invertLocksSafe))
  run skipFence_counterexample_run = skipFenceCut.expect(safe)
    .then(effectWithFault("full", "skipFence")).expect(effect.bytes == 2 and not(skipFenceSafe))
  run staleImage_counterexample_run = staleImageCut.expect(safe)
    .then(effectWithFault("full", "staleImage")).expect(effect.bytes == 2 and not(staleImageSafe))
  run retiredSend_counterexample_run = retiredSendCut.expect(safe)
    .then(effectWithFault("full", "retiredSend")).expect(effect.bytes == 2 and not(retiredSendSafe))
  run resumeRevoked_counterexample_run = resumeRevokedCut.expect(safe)
    .then(effectWithFault("full", "resumeRevoked")).expect(effect.bytes == 1 and not(resumeRevokedSafe))
  run pendingLoss_counterexample_run = pendingLossReady.expect(safe)
    .then(beginWithLossCheck(true)).then(retryAcquire("store")).then(retryAcquire("host"))
    .then(retryAcquire("exclusion")).expect(safe)
    .then(retrySend).expect(effect.bytes == 1 and not(pendingLossSafe))
  run resetAge_counterexample_run = resetAgeCut.expect(safe)
    .then(effectWithFault("short", "resetAge")).expect(s.sendAge == 0 and not(resetAgeSafe))
  run earlyNext_counterexample_run = earlyNextCut.expect(safe)
    .then(releaseWithFault("ok", "earlyNext")).expect(s.nextState == "active" and not(earlyNextSafe))
  run failedRelease_counterexample_run = failedReleaseCut.expect(safe)
    .then(releaseWithFault("error", "failedRelease")).expect(result == "Complete" and not(failedReleaseSafe))
  run orphanAbort_counterexample_run = finishInserted("loginFinish").expect(safe)
    .then(stageWithFault("format", true)).expect(result == "Aborted" and not(orphanAbortSafe))
  run wrongDelete_counterexample_run = wrongDeleteCut.expect(safe)
    .then(effectWithFault("ok", "wrongDelete")).expect(effect.hash == "bystander" and not(wrongDeleteSafe))

  // Guided drivers for Rust refutation. The prefixes share the same
  // concrete edges as the directed controls; only the named cut changes.
  action guideSend(routeName: str): bool =
    if (s.phase == "idle") selectRoute(routeName, if (routeName == "registerOptions") "first" else "second",
      if (routeName == "mappedStatus") "mapped" else "na")
    else if (s.work == "stage") stageFrame("ok")
    else if (s.phase == "ready") beginAttempt
    else if (s.phase == "acquire") acquireLock("ok")
    else attemptEffect("full")

  action guideFinish: bool =
    if (s.phase == "idle") selectRoute("loginFinish", "first", "na")
    else if (s.work == "stage") stageFrame("ok")
    else if (s.phase == "ready") beginAttempt
    else if (s.phase == "acquire") acquireLock("ok")
    else if (s.phase == "release") releaseLocks("ok")
    else attemptEffect("ok")

  action invertLocksStep: bool =
    if (s.phase == "acquire") acquireWithOrder("ok", true)
    else guideSend("registerOptions")

  action skipFenceStep: bool =
    if (s.phase == "ready" and s.work == "send" and s.fact == "exact") observeFact("ticket")
    else if (s.phase == "cut") effectWithFault("full", "skipFence")
    else guideSend("loginOptions")

  action staleImageStep: bool =
    if (s.phase == "ready" and s.work == "send" and s.fact == "exact") observeFact("imageInode")
    else if (s.phase == "cut") effectWithFault("full", "staleImage")
    else guideSend("registerOptions")

  action retiredSendStep: bool =
    if (s.phase == "ready" and s.work == "send" and not(s.retired)) retireSlot
    else if (s.phase == "cut") effectWithFault("full", "retiredSend")
    else guideSend("mappedStatus")

  action resumeRevokedStep: bool =
    if (s.work != "send") guideFinish
    else if (s.phase == "ready" and s.offset == 1 and s.fact == "exact") observeFact("revoked")
    else if (s.phase == "cut" and s.offset == 0) attemptEffect("short")
    else if (s.phase == "cut") effectWithFault("full", "resumeRevoked")
    else guideFinish

  action pendingLossStep: bool =
    if (s.phase == "cut" and s.offset == 0 and not(s.pendingLoss)) observeLoss
    else if (s.phase == "cut" and s.offset == 0) attemptEffect("short")
    else if (s.phase == "release") releaseLocks("ok")
    else if (s.offset == 1 and s.phase == "ready") beginWithLossCheck(true)
    else if (s.offset == 1 and s.phase == "cut") retrySend
    else guideSend("registerOptions")

  action resetAgeStep: bool =
    if (s.phase == "ready" and s.work == "send" and s.age == 0) tick
    else if (s.phase == "cut") effectWithFault("short", "resetAge")
    else guideSend("loginOptions")

  action earlyNextStep: bool =
    if (s.work == "send" and s.phase == "cut") attemptEffect("short")
    else if (s.work == "send" and s.phase == "release") releaseWithFault("ok", "earlyNext")
    else guideFinish

  action failedReleaseStep: bool =
    if (s.work == "send" and s.phase == "cut") attemptEffect("full")
    else if (s.work == "send" and s.phase == "release") releaseWithFault("error", "failedRelease")
    else guideFinish

  action orphanAbortStep: bool =
    if (s.phase == "ready" and s.work == "stage") stageWithFault("format", true)
    else guideFinish

  action wrongDeleteStep: bool =
    if (s.phase == "ready" and s.work == "stage") stageFrame("format")
    else if (s.work != "cleanup") guideFinish
    else if (s.phase == "ready") beginAttempt
    else if (s.phase == "acquire") acquireLock(if (s.cleanupDeferred) "ok" else "busy")
    else if (s.phase == "release") releaseLocks("ok")
    else effectWithFault("ok", "wrongDelete")
}
