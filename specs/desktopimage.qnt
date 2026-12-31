// Finite projection of docs/migration/desktop-release-image.md.
// One successful boundary consumes the currently requested effect. Tool exit,
// parsed output, and later independently read evidence are different inputs.
// A failed invocation is recorded even when it cannot be counted as completed.
module desktopimage {
  pure val absent = 0
  pure val a = 1
  pure val b = 2
  pure val good = 3
  pure val stageBytes = 4
  pure val signedApp = 5
  pure val stapledApp = 6
  pure val unsignedImage = 7
  pure val signedImage = 8
  pure val stapledImageA = 9
  pure val changedBytes = 10
  pure val occupied = 11
  pure val approvedEffects = 12
  pure val destinationBinding = 13
  pure val archivedZip = 14
  pure val reviewedBuild = 15
  pure val sealedPins = 16
  pure val heldCustody = 17
  pure val pinnedKeychain = 18
  pure val frozenAppA = 19
  pure val frozenAppB = 20
  pure val stapledImageB = 21

  pure def frozenApp(attempt: int): int = if (attempt == a) frozenAppA else frozenAppB
  pure def finalImage(attempt: int): int = if (attempt == a) stapledImageA else stapledImageB

  // Stable effect IDs are also the successful-prefix lengths. They are
  // 1-based so zero can mean there is no requested effect.
  pure val produceGrant = 1
  pure val buildArgv = 2
  pure val darwinStage = 3
  pure val creationPins = 4
  pure val sourceCustody = 5
  pure val explicitKeychain = 6
  pure val sourceRecheck = 7
  pure val privateCopy = 8
  pure val signStorage = 9
  pure val signCli = 10
  pure val signMain = 11
  pure val signOuter = 12
  pure val verifyStorage = 13
  pure val verifyCli = 14
  pure val verifyMain = 15
  pure val verifyOuter = 16
  pure val appZip = 17
  pure val appAccept = 18
  pure val appStaple = 19
  pure val appTicket = 20
  pure val appRecheck = 21
  pure val appAssess = 22
  pure val freezeApp = 23
  pure val createDmg = 24
  pure val signDmg = 25
  pure val verifyDmgSignature = 26
  pure val dmgAccept = 27
  pure val dmgStaple = 28
  pure val dmgTicket = 29
  pure val dmgRecheck = 30
  pure val dmgAssess = 31
  pure val verifyImage = 32
  pure val attachProduction = 33
  pure val observeProduction = 34
  pure val detachProduction = 35
  pure val measureFinal = 36
  pure val checksum = 37
  pure val manifest = 38
  pure val candidateClose = 39
  pure val verifyGrant = 40
  pure val candidateRecords = 41
  pure val candidateImage = 42
  pure val attachCandidate = 43
  pure val observeCandidate = 44
  pure val detachCandidate = 45
  pure val candidateReopen = 46
  pure val reviewApproval = 47
  pure val handoffGrant = 48
  pure val copyRecords = 49
  pure val copyImage = 50
  pure val attachCopy = 51
  pure val observeCopy = 52
  pure val detachCopy = 53
  pure val copyReopen = 54
  pure val cask = 55
  pure val sealSet = 56
  pure val move = 57
  pure val parentSync = 58
  pure val durableReopen = 59
  pure val childExit = 60
  pure val launcherReinspect = 61
  pure val receipt = 62

  type Input = {
    attempt: int,
    effect: int,
    outcome: str,
    observed: int,
    binding: int,
    explicitKeychain: bool,
  }
  type Progress = {
    count: int,
    last: int,
    stoppedAt: int,
    cut: int,
    custody: bool,
    // Highest one-use grant consumed: 1 produce, 2 verify, 3 handoff.
    consumed: int,
  }
  type Ticket = { id: int, submitted: int, validated: bool }
  type Content = {
    app: int,
    frozen: int,
    zip: int,
    image: int,
    measured: int,
    checksumRevision: int,
    caskRevision: int,
    manifestAttempt: int,
    manifestRevision: int,
  }
  type Publication = {
    // Absent, occupied by another owner, our moved set, or an unknown rename.
    destination: str,
    moves: int,
    approvedAttempt: int,
    approvedDestination: int,
    receiptAttempt: int,
  }
  type Mount = { status: str, observed: int, detaches: int }
  type Reconciliation = { submission: int, id: int, drift: int }
  type State = {
    phase: str,
    attempt: int,
    progress: Progress,
    content: Content,
    appResult: Ticket,
    dmgResult: Ticket,
    mounted: Mount,
    publication: Publication,
    cleanup: str,
    reconciliation: Reconciliation,
    // These roots are outside the write set in every attempt.
    origStage: int,
    origInstall: int,
  }

  var op: str
  var input: Input
  var s: State
  var reply: str
  var requested: int

  pure val emptyInput: Input = {
    attempt: absent, effect: absent, outcome: "none",
    observed: absent, binding: absent, explicitKeychain: false,
  }
  pure val noTicket: Ticket = { id: absent, submitted: absent, validated: false }
  pure val initial: State = {
    phase: "idle", attempt: absent,
    progress: { count: 0, last: 0, stoppedAt: 0, cut: 0, custody: false, consumed: 0 },
    content: {
      app: absent, frozen: absent, zip: absent, image: absent, measured: absent,
      checksumRevision: absent, caskRevision: absent,
      manifestAttempt: absent, manifestRevision: absent,
    },
    appResult: noTicket, dmgResult: noTicket,
    mounted: { status: "none", observed: absent, detaches: 0 },
    publication: {
      destination: "absent", moves: 0, approvedAttempt: absent,
      approvedDestination: absent, receiptAttempt: absent,
    },
    cleanup: "none", reconciliation: { submission: absent, id: absent, drift: absent },
    origStage: stageBytes, origInstall: a,
  }

  pure def nextEffect(state: State): int =
    if (state.phase == "active" and state.progress.custody) state.progress.count + 1
    else absent

  action recordEvent(name: str, args: Input, state: State, result: str): bool = {
    val eventName = name
    val eventInput = args
    val eventState = state
    val eventReply = result
    val eventRequest = nextEffect(eventState)
    all {
      op' = eventName,
      input' = eventInput,
      s' = eventState,
      reply' = eventReply,
      requested' = eventRequest,
    }
  }

  action init: bool = recordEvent("init", emptyInput, initial, "ready")

  action begin(attempt: int): bool = {
    val args = emptyInput.with("attempt", attempt)
    if (s.phase == "idle")
      recordEvent("begin", args, s.with("phase", "active").with("attempt", attempt)
        .with("progress", s.progress.with("custody", true)), "started")
    else recordEvent("begin", args, s, "refused")
  }

  pure def isAttach(e: int): bool =
    e == attachProduction or e == attachCandidate or e == attachCopy

  pure def isObserve(e: int): bool =
    e == observeProduction or e == observeCandidate or e == observeCopy

  pure def isDetach(e: int): bool =
    e == detachProduction or e == detachCandidate or e == detachCopy

  pure def usesKeychain(e: int): bool =
    (signStorage <= e and e <= signOuter) or e == appAccept or e == signDmg or e == dmgAccept

  pure def isSourceRead(e: int): bool =
    e == buildArgv or e == darwinStage or e == creationPins or e == sourceCustody
      or e == explicitKeychain or e == sourceRecheck or e == privateCopy

  // Each clean image read covers the reviewed regular image and its exact
  // signature/ticket/assessment observations where required. The later mount
  // result still has to provide a separate image and complete app observation.
  pure def isImageRead(e: int): bool =
    e == dmgTicket or e == dmgRecheck or e == dmgAssess or e == verifyImage
      or e == candidateImage or e == copyImage or e == candidateReopen or e == copyReopen
      or e == parentSync or e == durableReopen or e == launcherReinspect

  pure def otherAttempt(attempt: int): int = if (attempt == a) b else a

  // The binding coordinate is interpreted by the operation: for a submission
  // it is the independently read submitted byte class, for a scoped grant or
  // approval it denotes the full matching authority tuple, including the
  // exact request/manifest/asset/destination for handoff. A generation in
  // observed distinguishes a matching tuple from another attempt's tuple.
  pure def validObservation(state: State, args: Input, mutation: str): bool = {
    val e = args.effect
    val value = args.observed
    val bytes = args.binding
    val c = state.content
    val publication = state.publication
    val keychainOK = not(usesKeychain(e)) or args.explicitKeychain
    keychainOK and (
      if (e == produceGrant)
        value == state.attempt and bytes == approvedEffects
      else if (e == verifyGrant)
        value == state.attempt and bytes == c.manifestRevision
      else if (e == handoffGrant)
        value == state.attempt and value == publication.approvedAttempt
          and bytes == publication.approvedDestination
      else if (e == buildArgv)
        value == state.attempt and bytes == reviewedBuild
      else if (e == creationPins)
        value == state.attempt and bytes == sealedPins
      else if (e == sourceCustody)
        value == state.attempt and bytes == heldCustody
      else if (e == explicitKeychain)
        value == state.attempt and bytes == pinnedKeychain
      else if (isSourceRead(e))
        value == state.attempt and bytes == stageBytes
      else if (e == appZip)
        value == archivedZip and bytes == signedApp and bytes == c.app
      else if (e == appAccept)
        (value == a or value == b) and bytes == archivedZip and bytes == c.zip
      else if (e == appStaple)
        state.appResult.id != absent and value == stapledApp and bytes == signedApp and bytes == c.app
      else if (e == freezeApp)
        value == frozenApp(state.attempt) and bytes == stapledApp and bytes == c.app
      else if (e == appTicket or e == appRecheck or e == appAssess)
        value == stapledApp and value == c.app
      else if (e == verifyDmgSignature)
        value == signedImage and value == c.image
      else if (e == dmgAccept)
        (value == a or value == b) and bytes == signedImage and bytes == c.image
          and (value != state.appResult.id or mutation == "reuseAppAcceptance")
      else if (e == dmgStaple)
        state.dmgResult.id != absent and value == finalImage(state.attempt) and bytes == signedImage and bytes == c.image
      else if (e == candidateReopen or e == copyReopen)
        value == finalImage(state.attempt) and value == c.image and bytes == c.manifestAttempt
      else if (e == durableReopen or e == launcherReinspect)
        value == finalImage(state.attempt) and value == c.image and value == c.caskRevision
          and bytes == publication.approvedAttempt and bytes == c.manifestAttempt
      else if (isImageRead(e))
        value == finalImage(state.attempt) and value == c.image
      else if (isAttach(e))
        value == finalImage(state.attempt) and value == c.image and bytes == good
          and (state.mounted.status == "none" or state.mounted.status == "detached")
      else if (isObserve(e))
        state.mounted.status == "open" and value == c.frozen and value == frozenApp(state.attempt)
          and bytes == c.image
      else if (isDetach(e))
        state.mounted.status == "checked" and value == good
      else if (e == measureFinal)
        (value == finalImage(state.attempt) and value == c.image)
          or (mutation == "hashBeforeStaple" and value == signedImage)
      else if (e == checksum or e == manifest or e == cask or e == sealSet)
        value == c.measured and value == c.image and bytes == state.attempt
      else if (e == candidateRecords or e == copyRecords)
        value == c.manifestAttempt and bytes == c.manifestRevision and bytes == c.image
      else if (e == reviewApproval)
        (value == c.manifestAttempt or mutation == "acceptForeignManifest")
          and (value == a or value == b) and bytes == destinationBinding
      else if (e == move)
        value == absent and bytes == publication.approvedDestination
          and publication.destination == "absent" and publication.approvedAttempt == state.attempt
      else if (e == receipt)
        value == state.attempt and bytes == c.manifestRevision
      else value == good
    )
  }

  pure def completedContent(c: Content, args: Input): Content = {
    val e = args.effect
    {
      app: if (e == privateCopy) stageBytes else if (e == signOuter) signedApp
        else if (e == appStaple) args.observed else c.app,
      frozen: if (e == freezeApp) args.observed else c.frozen,
      zip: if (e == appZip) args.observed else c.zip,
      image: if (e == createDmg) unsignedImage else if (e == signDmg) signedImage
        else if (e == dmgStaple) args.observed else c.image,
      measured: if (e == measureFinal) args.observed else c.measured,
      checksumRevision: if (e == checksum) args.observed else c.checksumRevision,
      caskRevision: if (e == cask) args.observed else c.caskRevision,
      manifestAttempt: if (e == manifest) args.binding else c.manifestAttempt,
      manifestRevision: if (e == manifest) args.observed else c.manifestRevision,
    }
  }

  pure def completedMount(m: Mount, args: Input): Mount =
    if (isAttach(args.effect)) m.with("status", "open").with("observed", absent)
    else if (isObserve(args.effect)) m.with("status", "checked").with("observed", args.observed)
    else if (isDetach(args.effect)) m.with("status", "detached").with("detaches", m.detaches + 1)
    else m

  pure def completedPublication(p: Publication, args: Input): Publication =
    if (args.effect == reviewApproval)
      p.with("approvedAttempt", args.observed).with("approvedDestination", args.binding)
    else if (args.effect == move) p.with("destination", "moved").with("moves", p.moves + 1)
    else if (args.effect == receipt) p.with("receiptAttempt", args.observed)
    else p

  pure def successful(state: State, args: Input): State = {
    val e = args.effect
    val progress = state.progress
    val consumed = if (e == produceGrant) 1 else if (e == verifyGrant) 2
      else if (e == handoffGrant) 3 else progress.consumed
    {
      ...state,
      phase: if (e == receipt) "received" else state.phase,
      progress: progress.with("count", progress.count + 1).with("last", e).with("consumed", consumed),
      content: completedContent(state.content, args),
      appResult: if (e == appAccept) { id: args.observed, submitted: args.binding, validated: false }
        else if (e == appTicket) state.appResult.with("validated", true) else state.appResult,
      dmgResult: if (e == dmgAccept) { id: args.observed, submitted: args.binding, validated: false }
        else if (e == dmgTicket) state.dmgResult.with("validated", true) else state.dmgResult,
      mounted: completedMount(state.mounted, args),
      publication: completedPublication(state.publication, args),
    }
  }

  pure def interrupted(state: State, args: Input, reason: str, invoked: bool): State = {
    val e = args.effect
    val p = state.publication
    val uncertain = reason == "unknown"
    val mountAtRisk = state.mounted.status == "open" or state.mounted.status == "checked"
      or (invoked and isAttach(e) and (uncertain or reason == "refused"))
    val mounted = if ((invoked and isDetach(e) and uncertain) or
        (invoked and isAttach(e) and (uncertain or reason == "refused")))
      state.mounted.with("status", "unknown")
      else state.mounted
    val destination = if (invoked and e == move and uncertain) "unknown"
      else if (e == move and reason == "refused" and args.observed == occupied) "occupied"
      else p.destination
    val recovery = uncertain or mountAtRisk or p.moves == 1
    val uncertainSubmission = invoked and uncertain and (e == appAccept or e == dmgAccept)
    val drift = invoked and reason == "refused" and args.observed == changedBytes
    val reconciliation = {
      submission: if (uncertainSubmission) e else state.reconciliation.submission,
      id: if (uncertainSubmission and (args.observed == a or args.observed == b)) args.observed
        else state.reconciliation.id,
      drift: if (drift) e else state.reconciliation.drift,
    }
    {
      ...state,
      phase: if (recovery) "recovery" else reason,
      progress: state.progress.with("stoppedAt", e).with("cut", state.progress.count),
      mounted: mounted,
      publication: p.with("destination", destination),
      cleanup: if (recovery) "pending" else "none",
      reconciliation: reconciliation,
    }
  }

  pure def eligible(state: State, args: Input, mutation: str): bool = {
    val e = args.effect
    val n = state.progress.count
    val ordered = e == n + 1
      or (mutation == "outerFirst" and n == privateCopy and e == signOuter)
      or (mutation == "skipAppTicket" and n == appZip and e == createDmg)
    val active = state.phase == "active"
      or (mutation == "publishAfterFailure" and state.phase == "failed" and e == move)
    val right = if (e <= produceGrant) state.progress.consumed == 0
      else if (e <= verifyGrant) state.progress.consumed == 1
      else if (e <= handoffGrant) state.progress.consumed == 2
      else state.progress.consumed == 3
    active and state.progress.custody and args.attempt == state.attempt and ordered and right
  }

  action complete(args: Input, mutation: str): bool =
    if (not(eligible(s, args, mutation)))
      recordEvent("complete", args, s, "refused")
    else if (args.outcome != "clean")
      recordEvent("complete", args, interrupted(s, args, args.outcome, true), args.outcome)
    else if (not(validObservation(s, args, mutation)))
      recordEvent("complete", args, interrupted(s, args, "refused", true), "refused")
    else recordEvent("complete", args, successful(s, args), "accepted")

  // The external event has no effect-completion operand. Its interruption
  // boundary is inferred from the outstanding request, without claiming that
  // a move or attach was actually invoked.
  action stop(name: str): bool =
    if (s.phase == "active") {
      val reason = if (name == "crash" or name == "lostAcknowledgement") "unknown" else "failed"
      val location = emptyInput.with("effect", requested)
      val stopped = interrupted(s, location, reason, false)
      val result = if (name == "custodyLost" or name == "crash")
        stopped.with("progress", stopped.progress.with("custody", false))
        else stopped
      recordEvent(name, emptyInput, result, result.phase)
    } else recordEvent(name, emptyInput, s, "refused")

  action restart: bool =
    if (s.phase == "active") stop("crash")
    else recordEvent("restart", emptyInput,
      s.with("progress", s.progress.with("custody", false)), "observed")

  // Quarantine remains in force after containment. A confirmed detach during
  // cleanup cannot become a successful production detach or re-enable a grant.
  action contain(outcome: str): bool = {
    val args = emptyInput.with("outcome", outcome)
    if (s.phase == "recovery" and s.cleanup == "pending")
      recordEvent("contain", args, if (outcome == "clean")
        s.with("cleanup", "contained").with("mounted",
          if (s.mounted.status == "none") s.mounted else s.mounted.with("status", "detached"))
        else s, if (outcome == "clean") "contained" else outcome)
    else recordEvent("contain", args, s, "refused")
  }

  action observe: bool = recordEvent("observe", emptyInput, s, "observed")

  // Fixtures provide the actual callback inputs. They are separate from both
  // the acceptance predicate and the state updates. Substitution within the
  // attempt is a bad observation. A result from another attempt is late.
  pure def matchingInput(e: int, attempt: int, appId: int): Input = {
    val value =
      if (e == produceGrant or e == verifyGrant or e == handoffGrant or isSourceRead(e)
          or e == candidateRecords or e == copyRecords or e == reviewApproval or e == receipt) attempt
      else if (e == appZip) archivedZip
      else if (e == appAccept) appId
      else if (e == appStaple or e == appTicket or e == appRecheck or e == appAssess) stapledApp
      else if (e == freezeApp or isObserve(e)) frozenApp(attempt)
      else if (e == verifyDmgSignature) signedImage
      else if (e == dmgAccept) otherAttempt(appId)
      else if (e == dmgStaple or isImageRead(e) or isAttach(e) or e == measureFinal
          or e == checksum or e == manifest or e == cask or e == sealSet) finalImage(attempt)
      else if (e == move) absent
      else good
    val binding =
      if (e == produceGrant) approvedEffects
      else if (e == verifyGrant or e == candidateRecords or e == copyRecords or e == receipt
          or isObserve(e)) finalImage(attempt)
      else if (e == reviewApproval or e == handoffGrant or e == move) destinationBinding
      else if (e == buildArgv) reviewedBuild
      else if (e == creationPins) sealedPins
      else if (e == sourceCustody) heldCustody
      else if (e == explicitKeychain) pinnedKeychain
      else if (isSourceRead(e)) stageBytes
      else if (e == appZip or e == appStaple) signedApp
      else if (e == freezeApp) stapledApp
      else if (e == appAccept) archivedZip
      else if (e == dmgAccept or e == dmgStaple) signedImage
      else if (e == checksum or e == manifest or e == cask or e == sealSet
          or e == candidateReopen or e == copyReopen or e == durableReopen or e == launcherReinspect) attempt
      else if (isAttach(e)) good
      else absent
    {
      attempt: attempt, effect: e, outcome: "clean", observed: value,
      binding: binding, explicitKeychain: usesKeychain(e),
    }
  }

  val activeAppId = if (s.appResult.id == absent) a else s.appResult.id
  val current = matchingInput(requested, s.attempt, activeAppId)

  // Fixed-width choices bias simulation toward long prefixes. Every negative
  // class is still enabled at its boundary in exhaustive search. The sampler
  // is shared across all seven relations, including every guard probe.
  action liveInput(mutation: str): bool = {
    nondet choice = 0.to(19).oneOf()
    if (choice == 0) complete(current.with("outcome", "failed"), mutation)
    else if (choice == 1) complete(current.with("outcome", "unknown"), mutation)
    else if (choice == 2) complete(current.with("observed", changedBytes), mutation)
    else if (choice == 3) complete(current.with("binding", absent), mutation)
    else if (choice == 4) complete(current.with("attempt", otherAttempt(s.attempt)), mutation)
    else if (choice == 5) complete(current.with("effect", s.progress.last), mutation)
    else if (choice == 6 and requested < receipt) complete(current.with("effect", requested + 1), mutation)
    else if (choice == 7) stop("cancel")
    else if (choice == 8) restart
    else if (choice == 9) stop("custodyLost")
    else if (choice == 10 and usesKeychain(requested))
      complete(current.with("explicitKeychain", false), mutation)
    else if (choice == 11 and requested == appAccept)
      complete(matchingInput(appAccept, s.attempt, b), mutation)
    else if (choice == 12 and requested == move)
      complete(current.with("observed", occupied), mutation)
    else if (choice == 13 and s.publication.moves == 1) stop("lostAcknowledgement")
    else if (choice == 14 and isSourceRead(requested))
      complete(current.with("observed", otherAttempt(s.attempt)), mutation)
    else if (choice == 15 and requested == appAccept)
      complete(current.with("binding", signedImage), mutation)
    else if (choice == 16 and requested == dmgAccept)
      complete(current.with("binding", archivedZip), mutation)
    else if (choice == 17 and requested == reviewApproval)
      complete(current.with("observed", absent), mutation)
    else if (choice == 18) stop("expired")
    else if (choice == 19 and isObserve(requested))
      complete(current.with("observed", frozenApp(otherAttempt(s.attempt))), mutation)
    else complete(current, mutation)
  }

  action live(mutation: str): bool = {
    nondet route = 0.to(7).oneOf()
    if (route == 0) liveInput(mutation)
    else if (route == 1 or route == 2)
      if (requested == signStorage)
        complete(matchingInput(signOuter, s.attempt, activeAppId), mutation)
      else if (requested == appAccept)
        complete(matchingInput(createDmg, s.attempt, activeAppId), mutation)
      else if (requested == dmgAccept)
        complete(current.with("observed", s.appResult.id), mutation)
      else if (requested == measureFinal)
        complete(current.with("observed", signedImage), mutation)
      else if (requested == reviewApproval)
        complete(current.with("observed", otherAttempt(s.attempt)), mutation)
      else if (requested == move)
        complete(current.with("outcome", "failed"), mutation)
      else complete(current, mutation)
    else complete(current, mutation)
  }

  action terminal(mutation: str): bool = {
    nondet choice = Set("observe", "late", "restart", "contain", "cleanupUnknown", "cleanupFailed", "begin").oneOf()
    if (choice == "observe") observe
    else if (choice == "late")
      complete(matchingInput(s.progress.stoppedAt, s.attempt, activeAppId), mutation)
    else if (choice == "restart") restart
    else if (choice == "contain") contain("clean")
    else if (choice == "cleanupUnknown") contain("unknown")
    else if (choice == "cleanupFailed") contain("failed")
    else begin(otherAttempt(s.attempt))
  }

  action relation(mutation: str): bool =
    if (s.phase == "idle") {
      nondet attempt = Set(a, b).oneOf()
      begin(attempt)
    } else if (s.phase == "active") live(mutation)
    else terminal(mutation)

  action step: bool = relation("none")
  action outerFirst: bool = relation("outerFirst")
  action skipAppTicket: bool = relation("skipAppTicket")
  action reuseAppAcceptance: bool = relation("reuseAppAcceptance")
  action hashBeforeStaple: bool = relation("hashBeforeStaple")
  action acceptForeignManifest: bool = relation("acceptForeignManifest")
  action publishAfterFailure: bool = relation("publishAfterFailure")

  // The audit counts successful milestones and records the actual effect at
  // the end of the prefix. From empty history, an omitted, repeated, or
  // reordered milestone makes this equality fail on the first bad edge.
  val auditCount = s.progress.count
  val observedContent = s.content
  val publicationRecord = s.publication

  val orderedPrefix = all {
    0 <= auditCount and auditCount <= receipt,
    s.progress.last == auditCount,
    (s.phase == "active") implies (s.progress.custody and requested == auditCount + 1 and auditCount < receipt),
    (s.phase != "active") implies (requested == absent),
    (auditCount >= signStorage) implies (s.attempt == a or s.attempt == b),
    s.progress.consumed ==
      (if (auditCount >= handoffGrant) 3 else if (auditCount >= verifyGrant) 2 else if (auditCount >= produceGrant) 1 else 0),
    (s.progress.stoppedAt != absent) implies (auditCount == s.progress.cut and publicationRecord.receiptAttempt == absent),
  }

  val nestedEvidence = all {
    (auditCount >= signOuter and auditCount < appStaple) implies (observedContent.app == signedApp),
    (observedContent.app == signedApp or observedContent.app == stapledApp) implies (auditCount >= signOuter),
    (auditCount >= appZip) implies (observedContent.zip == archivedZip),
    (auditCount >= appAccept) implies (s.appResult.id != absent and s.appResult.submitted == archivedZip
      and s.appResult.submitted == observedContent.zip),
    s.appResult.validated == (auditCount >= appTicket),
    (observedContent.image != absent) implies (s.appResult.validated and observedContent.frozen == frozenApp(s.attempt)),
    (auditCount >= appStaple) implies (observedContent.app == stapledApp),
    (auditCount >= dmgAccept) implies (s.dmgResult.id != absent and s.dmgResult.submitted == signedImage
      and s.dmgResult.id != s.appResult.id),
    s.dmgResult.validated == (auditCount >= dmgTicket),
    (auditCount >= signDmg and auditCount < dmgStaple) implies (observedContent.image == signedImage),
    (auditCount >= dmgStaple) implies (observedContent.image == finalImage(s.attempt)),
    (auditCount >= observeProduction and auditCount < attachCandidate
      or auditCount >= observeCandidate and auditCount < attachCopy
      or auditCount >= observeCopy) implies (s.mounted.observed == observedContent.frozen and observedContent.frozen == frozenApp(s.attempt)),
    s.mounted.detaches == (if (auditCount >= detachCopy) 3 else if (auditCount >= detachCandidate) 2
      else if (auditCount >= detachProduction) 1 else 0),
    (auditCount >= measureFinal) implies (observedContent.measured == finalImage(s.attempt) and observedContent.measured == observedContent.image),
    (auditCount >= checksum) implies (observedContent.checksumRevision == observedContent.image),
    (auditCount >= manifest) implies (observedContent.manifestAttempt == s.attempt and observedContent.manifestRevision == observedContent.image),
    (auditCount >= cask) implies (observedContent.caskRevision == observedContent.image),
  }

  val handoffEvidence = all {
    (auditCount >= reviewApproval) implies (publicationRecord.approvedAttempt == observedContent.manifestAttempt
      and publicationRecord.approvedAttempt == s.attempt and publicationRecord.approvedDestination == destinationBinding),
    publicationRecord.moves == (if (auditCount >= move) 1 else 0),
    (publicationRecord.destination == "moved") == (publicationRecord.moves == 1),
    (publicationRecord.destination == "unknown") implies (publicationRecord.moves == 0 and s.phase == "recovery"),
    (publicationRecord.receiptAttempt != absent) == (auditCount == receipt),
    (auditCount == receipt) implies (s.phase == "received" and publicationRecord.receiptAttempt == s.attempt
      and publicationRecord.moves == 1 and publicationRecord.approvedAttempt == publicationRecord.receiptAttempt and s.progress.consumed == 3
      and auditCount >= durableReopen and auditCount >= childExit and auditCount >= launcherReinspect
      and s.mounted.status == "detached" and s.mounted.detaches == 3
      and s.progress.stoppedAt == absent and s.cleanup == "none"
      and observedContent.checksumRevision == observedContent.caskRevision and observedContent.caskRevision == observedContent.image),
    (s.phase == "recovery" or s.phase == "failed" or s.phase == "refused")
      implies (s.progress.stoppedAt != absent and publicationRecord.receiptAttempt == absent),
    (s.reconciliation.submission != absent) implies (s.phase == "recovery"
      and publicationRecord.receiptAttempt == absent and s.reconciliation.submission == s.progress.stoppedAt),
    (s.reconciliation.drift != absent) implies (s.reconciliation.drift == s.progress.stoppedAt),
    s.origStage == stageBytes and s.origInstall == a,
  }

  val safe = orderedPrefix and nestedEvidence and handoffEvidence

  // Directed fixtures use the same operations as the step relations.
  action prefix(attempt: int, id: int, end: int): bool =
    if (end == 0) init.then(begin(attempt))
    else init.then(begin(attempt))
      .then(end.reps(i => complete(matchingInput(i + 1, attempt, id), "none")))

  val noReceipt = publicationRecord.receiptAttempt == absent and safe

  pure def stoppedAt(state: State, boundary: int): bool =
    state.progress.last == boundary - 1 and state.progress.stoppedAt == boundary

  action boundaryFailure(boundary: int): bool =
    prefix(a, a, boundary - 1)
      .then(complete(matchingInput(boundary, a, a).with("outcome", "failed"), "none"))
      .expect(stoppedAt(s, boundary) and reply == "failed" and requested == absent
        and (s.phase == "failed" or s.phase == "recovery") and noReceipt)
      .then(complete(matchingInput(boundary, a, a), "none"))
      .expect(stoppedAt(s, boundary) and reply == "refused" and requested == absent and noReceipt)

  action mismatch(boundary: int, bad: Input): bool =
    prefix(a, a, boundary - 1)
      .then(complete(bad, "none"))
      .expect(stoppedAt(s, boundary) and reply == "refused" and requested == absent
        and (s.phase == "refused" or s.phase == "recovery") and noReceipt)

  run release_a_run = prefix(a, a, receipt)
    .expect(s.phase == "received" and publicationRecord.receiptAttempt == a and publicationRecord.moves == 1
      and s.appResult.id == a and s.dmgResult.id == b and s.mounted.detaches == 3
      and observedContent.checksumRevision == stapledImageA and observedContent.caskRevision == stapledImageA and safe)

  run release_b_run = prefix(b, b, receipt)
    .expect(s.phase == "received" and publicationRecord.receiptAttempt == b and publicationRecord.moves == 1
      and s.appResult.id == b and s.dmgResult.id == a and observedContent.manifestAttempt == b and safe)

  run absent_produce_authority_run =
    mismatch(produceGrant, matchingInput(produceGrant, a, a).with("binding", absent))
  run b_build_substitution_run =
    mismatch(buildArgv, matchingInput(buildArgv, a, a).with("observed", b))
  run b_stage_substitution_run =
    mismatch(darwinStage, matchingInput(darwinStage, a, a).with("observed", b))
  run build_argv_disagreement_run =
    mismatch(buildArgv, matchingInput(buildArgv, a, a).with("binding", absent))
  run darwin_stage_disagreement_run =
    mismatch(darwinStage, matchingInput(darwinStage, a, a).with("binding", absent))
  run missing_creation_evidence_run =
    mismatch(creationPins, matchingInput(creationPins, a, a).with("binding", absent))
  run missing_custody_run =
    mismatch(sourceCustody, matchingInput(sourceCustody, a, a).with("binding", absent))
  run missing_explicit_keychain_run =
    mismatch(explicitKeychain, matchingInput(explicitKeychain, a, a).with("binding", absent))
  run changed_source_at_recheck_run =
    mismatch(sourceRecheck, matchingInput(sourceRecheck, a, a).with("observed", changedBytes))
  run custody_loss_between_observations_run = prefix(a, a, sourceCustody).then(stop("custodyLost"))
    .expect(stoppedAt(s, explicitKeychain) and s.phase == "failed" and not(s.progress.custody)
      and requested == absent and noReceipt)
    .then(complete(matchingInput(explicitKeychain, a, a), "none"))
    .expect(stoppedAt(s, explicitKeychain) and reply == "refused" and requested == absent and noReceipt)
  run keychain_drift_at_signing_run =
    mismatch(signStorage, matchingInput(signStorage, a, a).with("explicitKeychain", false))
  run keychain_drift_at_app_submission_run =
    mismatch(appAccept, matchingInput(appAccept, a, a).with("explicitKeychain", false))
  run keychain_drift_at_image_submission_run =
    mismatch(dmgAccept, matchingInput(dmgAccept, a, a).with("explicitKeychain", false))

  run outer_first_refused_run = prefix(a, a, privateCopy)
    .then(complete(matchingInput(signOuter, a, a), "none"))
    .expect(reply == "refused" and s.progress.last == privateCopy and observedContent.app == stageBytes
      and requested == signStorage and noReceipt)
  run image_before_ticket_refused_run = prefix(a, a, appZip)
    .then(complete(matchingInput(createDmg, a, a), "none"))
    .expect(reply == "refused" and s.progress.last == appZip and observedContent.image == absent
      and requested == appAccept and noReceipt)
  run app_acceptance_wrong_bytes_run =
    mismatch(appAccept, matchingInput(appAccept, a, a).with("binding", signedImage))
  run dmg_acceptance_wrong_bytes_run =
    mismatch(dmgAccept, matchingInput(dmgAccept, a, a).with("binding", archivedZip))
  run reused_submission_id_run =
    mismatch(dmgAccept, matchingInput(dmgAccept, a, a).with("observed", a))
  run uncertain_app_submission_run = prefix(a, a, appZip)
    .then(complete(matchingInput(appAccept, a, a).with("outcome", "unknown"), "none"))
    .expect(stoppedAt(s, appAccept) and s.phase == "recovery" and requested == absent
      and s.reconciliation.submission == appAccept and s.reconciliation.id == a
      and s.appResult.id == absent and noReceipt)
    .then(complete(matchingInput(appAccept, a, a), "none"))
    .expect(stoppedAt(s, appAccept) and reply == "refused" and s.appResult.id == absent and noReceipt)

  run ambiguous_attach_run =
    mismatch(attachProduction, matchingInput(attachProduction, a, a).with("binding", absent))
  run wrong_production_mount_run =
    mismatch(observeProduction, matchingInput(observeProduction, a, a).with("observed", changedBytes))
  run b_mounted_app_substitution_run =
    mismatch(observeProduction, matchingInput(observeProduction, a, a).with("observed", frozenAppB))
  run wrong_candidate_mount_run =
    mismatch(observeCandidate, matchingInput(observeCandidate, a, a).with("observed", changedBytes))
  run wrong_destination_mount_run =
    mismatch(observeCopy, matchingInput(observeCopy, a, a).with("observed", changedBytes))
  run failed_detach_run = prefix(a, a, observeProduction)
    .then(complete(matchingInput(detachProduction, a, a).with("outcome", "failed"), "none"))
    .expect(stoppedAt(s, detachProduction) and s.phase == "recovery" and s.mounted.status == "checked"
      and s.mounted.detaches == 0 and requested == absent and noReceipt)
    .then(contain("clean"))
    .expect(stoppedAt(s, detachProduction) and s.phase == "recovery" and s.mounted.status == "detached"
      and s.mounted.detaches == 0 and requested == absent and noReceipt)
  run uncertain_detach_run = prefix(a, a, observeProduction)
    .then(complete(matchingInput(detachProduction, a, a).with("outcome", "unknown"), "none"))
    .expect(stoppedAt(s, detachProduction) and s.phase == "recovery" and s.mounted.status == "unknown"
      and s.mounted.detaches == 0 and requested == absent and noReceipt)
    .then(complete(matchingInput(detachProduction, a, a), "none"))
    .expect(stoppedAt(s, detachProduction) and reply == "refused" and s.mounted.status == "unknown"
      and requested == absent and noReceipt)

  run stale_pre_staple_measurement_run =
    mismatch(measureFinal, matchingInput(measureFinal, a, a).with("observed", signedImage))
  run stale_checksum_run =
    mismatch(checksum, matchingInput(checksum, a, a).with("observed", signedImage))
  run stale_cask_run =
    mismatch(cask, matchingInput(cask, a, a).with("observed", signedImage))
  run changed_candidate_image_run =
    mismatch(candidateReopen, matchingInput(candidateReopen, a, a).with("observed", changedBytes))
  run absent_review_approval_run =
    mismatch(reviewApproval, matchingInput(reviewApproval, a, a).with("observed", absent))
  run foreign_manifest_approval_run =
    mismatch(reviewApproval, matchingInput(reviewApproval, a, a).with("observed", b))
  run stale_handoff_authority_run =
    mismatch(handoffGrant, matchingInput(handoffGrant, a, a).with("observed", b))
  run candidate_changed_after_approval_run =
    mismatch(copyRecords, matchingInput(copyRecords, a, a).with("binding", changedBytes))
  run occupied_destination_run = prefix(a, a, sealSet)
    .then(complete(matchingInput(move, a, a).with("observed", occupied), "none"))
    .expect(stoppedAt(s, move) and s.phase == "refused" and publicationRecord.destination == "occupied"
      and publicationRecord.moves == 0 and requested == absent and noReceipt)

  run duplicate_completion_run = prefix(a, a, signOuter)
    .then(complete(matchingInput(signOuter, a, a), "none"))
    .expect(reply == "refused" and s.progress.last == signOuter and requested == verifyStorage and noReceipt)
  run late_b_completion_run = prefix(a, a, signOuter)
    .then(complete(matchingInput(verifyStorage, b, b), "none"))
    .expect(reply == "refused" and s.progress.last == signOuter and requested == verifyStorage and noReceipt)
  run cancelled_after_approval_run = prefix(a, a, handoffGrant).then(stop("cancel"))
    .then(complete(matchingInput(copyRecords, a, a), "none"))
    .expect(stoppedAt(s, copyRecords) and reply == "refused" and publicationRecord.moves == 0
      and requested == absent and noReceipt)
  run expired_before_handoff_run = prefix(a, a, reviewApproval).then(stop("expired"))
    .then(complete(matchingInput(handoffGrant, a, a), "none"))
    .expect(stoppedAt(s, handoffGrant) and reply == "refused" and s.progress.consumed == 2
      and publicationRecord.moves == 0 and requested == absent and noReceipt)
  run crash_before_move_run = prefix(a, a, sealSet).then(restart)
    .expect(stoppedAt(s, move) and s.phase == "recovery" and not(s.progress.custody)
      and publicationRecord.destination == "absent" and publicationRecord.moves == 0 and requested == absent and noReceipt)
    .then(complete(matchingInput(move, a, a), "none"))
    .expect(stoppedAt(s, move) and reply == "refused" and publicationRecord.destination == "absent"
      and publicationRecord.moves == 0 and requested == absent and noReceipt)
  run uncertain_move_run = prefix(a, a, sealSet)
    .then(complete(matchingInput(move, a, a).with("outcome", "unknown"), "none"))
    .then(restart).then(observe)
    .expect(stoppedAt(s, move) and s.phase == "recovery" and not(s.progress.custody)
      and publicationRecord.destination == "unknown" and publicationRecord.moves == 0 and requested == absent and noReceipt)
  run crash_after_move_run = prefix(a, a, move).then(restart).then(begin(b))
    .expect(stoppedAt(s, parentSync) and s.phase == "recovery" and reply == "refused"
      and not(s.progress.custody) and publicationRecord.destination == "moved" and publicationRecord.moves == 1
      and requested == absent and noReceipt)
  run lost_acknowledgement_run = prefix(a, a, launcherReinspect).then(stop("lostAcknowledgement"))
    .then(complete(matchingInput(receipt, a, a), "none"))
    .expect(stoppedAt(s, receipt) and s.phase == "recovery" and reply == "refused"
      and publicationRecord.destination == "moved" and publicationRecord.moves == 1 and requested == absent and noReceipt)

  // One named trace per boundary, yielding an individual ITF file for replay.
  run failed_produce_grant_run = boundaryFailure(produceGrant)
  run failed_build_argv_run = boundaryFailure(buildArgv)
  run failed_darwin_stage_run = boundaryFailure(darwinStage)
  run failed_creation_pins_run = boundaryFailure(creationPins)
  run failed_source_custody_run = boundaryFailure(sourceCustody)
  run failed_explicit_keychain_run = boundaryFailure(explicitKeychain)
  run failed_source_recheck_run = boundaryFailure(sourceRecheck)
  run failed_private_copy_run = boundaryFailure(privateCopy)
  run failed_sign_storage_run = boundaryFailure(signStorage)
  run failed_sign_cli_run = boundaryFailure(signCli)
  run failed_sign_main_run = boundaryFailure(signMain)
  run failed_sign_outer_run = boundaryFailure(signOuter)
  run failed_verify_storage_run = boundaryFailure(verifyStorage)
  run failed_verify_cli_run = boundaryFailure(verifyCli)
  run failed_verify_main_run = boundaryFailure(verifyMain)
  run failed_verify_outer_run = boundaryFailure(verifyOuter)
  run failed_app_zip_run = boundaryFailure(appZip)
  run failed_app_accept_run = boundaryFailure(appAccept)
  run failed_app_staple_run = boundaryFailure(appStaple)
  run failed_app_ticket_run = boundaryFailure(appTicket)
  run failed_app_recheck_run = boundaryFailure(appRecheck)
  run failed_app_assess_run = boundaryFailure(appAssess)
  run failed_freeze_app_run = boundaryFailure(freezeApp)
  run failed_create_dmg_run = boundaryFailure(createDmg)
  run failed_sign_dmg_run = boundaryFailure(signDmg)
  run failed_verify_dmg_signature_run = boundaryFailure(verifyDmgSignature)
  run failed_dmg_accept_run = boundaryFailure(dmgAccept)
  run failed_dmg_staple_run = boundaryFailure(dmgStaple)
  run failed_dmg_ticket_run = boundaryFailure(dmgTicket)
  run failed_dmg_recheck_run = boundaryFailure(dmgRecheck)
  run failed_dmg_assess_run = boundaryFailure(dmgAssess)
  run failed_verify_image_run = boundaryFailure(verifyImage)
  run failed_attach_production_run = boundaryFailure(attachProduction)
  run failed_observe_production_run = boundaryFailure(observeProduction)
  run failed_detach_production_run = boundaryFailure(detachProduction)
  run failed_measure_final_run = boundaryFailure(measureFinal)
  run failed_checksum_run = boundaryFailure(checksum)
  run failed_manifest_run = boundaryFailure(manifest)
  run failed_candidate_close_run = boundaryFailure(candidateClose)
  run failed_verify_grant_run = boundaryFailure(verifyGrant)
  run failed_candidate_records_run = boundaryFailure(candidateRecords)
  run failed_candidate_image_run = boundaryFailure(candidateImage)
  run failed_attach_candidate_run = boundaryFailure(attachCandidate)
  run failed_observe_candidate_run = boundaryFailure(observeCandidate)
  run failed_detach_candidate_run = boundaryFailure(detachCandidate)
  run failed_candidate_reopen_run = boundaryFailure(candidateReopen)
  run failed_review_approval_run = boundaryFailure(reviewApproval)
  run failed_handoff_grant_run = boundaryFailure(handoffGrant)
  run failed_copy_records_run = boundaryFailure(copyRecords)
  run failed_copy_image_run = boundaryFailure(copyImage)
  run failed_attach_copy_run = boundaryFailure(attachCopy)
  run failed_observe_copy_run = boundaryFailure(observeCopy)
  run failed_detach_copy_run = boundaryFailure(detachCopy)
  run failed_copy_reopen_run = boundaryFailure(copyReopen)
  run failed_cask_run = boundaryFailure(cask)
  run failed_seal_set_run = boundaryFailure(sealSet)
  run failed_move_run = boundaryFailure(move)
  run failed_parent_sync_run = boundaryFailure(parentSync)
  run failed_durable_reopen_run = boundaryFailure(durableReopen)
  run failed_child_exit_run = boundaryFailure(childExit)
  run failed_launcher_reinspect_run = boundaryFailure(launcherReinspect)
  run failed_receipt_run = boundaryFailure(receipt)
}
