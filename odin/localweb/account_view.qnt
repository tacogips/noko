module account_view {
  // V observes the browser only. A complete client reply can precede a
  // failed server release; nextAccepted says nothing about server activation.
  type Input = { op: str, ticket: int, choice: str }
  type View = {
    phase: str, fragment: str, scrubResult: str,
    issued: int, active: int, intent: str, invitation: bool,
    frame: str, optionsSchema: str, nextPending: bool, nextAccepted: int,
    loginHeaders: Set[int],
    detail: str, advisory: str, rendered: int, outcome: str,
  }

  var inp: Input
  var view: View
  var effect: str
  var priorActive: int
  var retiredBefore: View

  pure val cold: View = {
    phase: "cold", fragment: "na", scrubResult: "na",
    issued: 0, active: 0, intent: "na", invitation: false,
    frame: "na", optionsSchema: "na", nextPending: false, nextAccepted: 0,
    loginHeaders: Set(),
    detail: "na", advisory: "na", rendered: 0, outcome: "na",
  }

  pure val fragments = Set("empty", "canonical", "invalid")
  pure val scrubResults = Set("removed", "failed")
  pure val intents = Set("register", "login", "status", "logout")
  pure val contexts = Set("explicitSecureTop", "insecure", "embedded", "automatic")
  pure val credentials = Set("valid", "missingHandle", "badCredential", "cancelled", "unsupported")
  pure val headersSeen = Set("absent", "canonical", "invalid", "wrongStatus", "wrongUrl", "wrongMedia")
  // Each bad options class changes one field of an otherwise valid reply.
  pure val badOptions = Set("badCeremony", "badRp", "badChallenge", "badTimeout",
    "badVerification", "badUserId", "badDescriptor", "badResident",
    "badAttestation", "badAlgorithm", "badAllowList", "badLists")
  pure val badBodies = Set("truncated", "oversized", "invalidUtf8", "duplicateKey", "badSchema")
  pure val details = Set("userU", "userV")
  pure val failures = Set("disconnect", "timeout", "conflict", "refusal", "cookieSwap", "bindingLoss")
  pure val resets = Set("pagehide", "restore", "abandon", "disconnect", "bindingLoss", "cookieSwap")
  pure val replyPhases = Set("options", "finish", "status", "logout")
  pure val frameProgress = Set("headers", "prefix")
  pure val requests = Set("registerOptions", "loginOptions", "registerFinish", "loginFinish",
    "statusGet", "logoutPost")

  pure def clear(old: View): View = cold
    .with("scrubResult", old.scrubResult)
    .with("issued", old.issued)
    .with("loginHeaders", old.loginHeaders)

  pure def lossOutcome(old: View, reason: str): str =
    if (old.phase == "logout" or old.outcome == "logoutUnconfirmed") "logoutUnconfirmed"
    else if ((old.phase == "finish" and old.intent == "register") or
        old.outcome == "enrollmentUncertain") "enrollmentUncertain"
    else reason

  pure def invalidate(old: View, reason: str): View =
    clear(old).with("phase", "invalidated").with("outcome", lossOutcome(old, reason))

  pure def allocated(old: View, ticket: int): bool = ticket > 0 and ticket <= old.issued

  pure def requestFor(intent: str): str =
    if (intent == "register") "registerOptions"
    else if (intent == "login") "loginOptions"
    else if (intent == "status") "statusGet"
    else "logoutPost"

  pure def phaseFor(intent: str): str =
    if (intent == "status" or intent == "logout") intent else "options"

  action record(event: Input, updated: View, emitted: str): bool = {
    val before = view
    val observed = event
    val postView = updated
    val emission = emitted
    val oldActive = before.active
    val stale = observed.ticket != 0 and observed.ticket != oldActive
    val beforeRetired = if (stale) before else cold
    all {
      inp' = observed,
      view' = postView,
      effect' = emission,
      priorActive' = oldActive,
      retiredBefore' = beforeRetired,
    }
  }

  action init: bool = all {
    inp' = { op: "init", ticket: 0, choice: "na" },
    view' = cold,
    effect' = "none",
    priorActive' = 0,
    retiredBefore' = cold,
  }

  action capture(fragment: str): bool = {
    val before = view
    all {
      before.phase == "cold" and before.fragment == "na",
      record({ op: "capture", ticket: 0, choice: fragment },
        before.with("fragment", fragment), "replaceHistory"),
    }
  }

  action scrub(observed: str): bool = {
    val before = view
    val cleared = clear(before).with("scrubResult", observed)
    all {
      before.phase == "cold" and before.fragment != "na",
      record({ op: "scrub", ticket: 0, choice: observed },
        if (observed == "removed")
          cleared.with("phase", "scrubbed").with("invitation", before.fragment == "canonical")
            .with("outcome", if (before.fragment == "invalid") "invalidInvitation" else "scrubbed")
        else cleared.with("phase", "invalidated").with("outcome", "scrubFailed"), "none"),
    }
  }

  action ready: bool = {
    val before = view
    all {
      before.phase == "scrubbed",
      record({ op: "ready", ticket: 0, choice: "na" }, before.with("phase", "idle"), "none"),
    }
  }

  action begin(intent: str, contextClass: str, requireScrub: bool): bool = {
    val before = view
    val event = { op: intent, ticket: 0, choice: contextClass }
    val fresh = before.issued + 1
    val invitation = intent == "register" and before.invitation
    val clean = clear(before)
    all {
      if ((requireScrub and before.scrubResult != "removed") or before.phase == "scrubbed")
        record(event, before, "none")
      else if (contextClass != "explicitSecureTop" or (intent == "register" and not(invitation)))
        record(event, before, "none")
      else if (before.issued == 2)
        record(event, invalidate(before, "exhausted"), "none")
      else record(event, clean.with("phase", phaseFor(intent)).with("issued", fresh)
        .with("active", fresh).with("intent", intent).with("outcome", "pending"), requestFor(intent)),
    }
  }

  action start(intent: str, contextClass: str): bool = begin(intent, contextClass, true)

  pure def promptView(old: View, schema: str): View =
    old.with("phase", "prompt").with("frame", "complete")
      .with("optionsSchema", schema).with("nextPending", false)

  // A passive prompt attempt is observable, unlike the disabled options
  // completion primitive used by promptCold_disabled.
  action passivePrompt(allowAutomatic: bool): bool = {
    val before = view
    all {
      before.phase == "idle",
      record({ op: "passivePrompt", ticket: 0, choice: "na" },
        if (allowAutomatic) promptView(before, "na") else before,
        if (allowAutomatic) "prompt" else "none"),
    }
  }

  action receiveHeaders(ticket: int, headerClass: str): bool = {
    val before = view
    val event = { op: "headers", ticket: ticket, choice: headerClass }
    val canonical = headerClass == "canonical"
    val pending = canonical and Set("finish", "status").contains(before.phase)
    val witnessed = if (canonical and before.phase == "finish" and before.intent == "login")
      before.loginHeaders.union(Set(ticket)) else before.loginHeaders
    all {
      allocated(before, ticket),
      if (ticket != before.active) record(event, before, "none")
      else all {
        replyPhases.contains(before.phase) and before.frame == "na",
        if (Set("wrongStatus", "wrongUrl", "wrongMedia", "invalid").contains(headerClass))
          record(event, invalidate(before, headerClass), "none")
        else record(event, before.with("frame", "headers").with("nextPending", pending)
          .with("loginHeaders", witnessed), "none"),
      },
    }
  }

  pure def show(old: View, ticket: int, nameClass: str, accepted: int): View =
    old.with("phase", "settled").with("detail", nameClass).with("rendered", ticket)
      .with("nextPending", false).with("nextAccepted", accepted).with("outcome", "shown")

  action receiveChunk(ticket: int, chunkClass: str, allowPrefix: bool): bool = {
    val before = view
    val event = { op: "chunk", ticket: ticket, choice: chunkClass }
    val progress = before.with("frame", "prefix")
    all {
      allocated(before, ticket),
      if (ticket != before.active) record(event, before, "none")
      else all {
        replyPhases.contains(before.phase) and frameProgress.contains(before.frame),
        if (allowPrefix and before.phase == "finish" and before.intent == "login" and
            before.nextPending and details.contains(chunkClass))
          record(event, show(progress, ticket, chunkClass, 0), "render")
        else record(event, progress, "none"),
      },
    }
  }

  action optionsEnd(ticket: int, schema: str, allowBadLists: bool): bool = {
    val before = view
    val event = { op: "optionsEnd", ticket: ticket, choice: schema }
    all {
      allocated(before, ticket),
      if (ticket != before.active) record(event, before, "none")
      else all {
        before.phase == "options" and frameProgress.contains(before.frame),
        if (schema == "valid" or (allowBadLists and schema == "badLists"))
          record(event, promptView(before, schema), "prompt")
        else record(event, invalidate(before, schema), "none"),
      },
    }
  }

  action credential(ticket: int, credentialClass: str, allowMissingHandle: bool): bool = {
    val before = view
    val event = { op: "credential", ticket: ticket, choice: credentialClass }
    all {
      allocated(before, ticket),
      if (ticket != before.active) record(event, before, "none")
      else all {
        before.phase == "prompt",
        if (credentialClass == "valid" or
            (allowMissingHandle and before.intent == "login" and credentialClass == "missingHandle"))
          record(event, before.with("phase", "finish").with("frame", "na"),
            if (before.intent == "login") "loginFinish" else "registerFinish")
        else record(event, invalidate(before, credentialClass), "none"),
      },
    }
  }

  action finishEnd(ticket: int, schema: str, allowLateSuccess: bool): bool = {
    val before = view
    val event = { op: "finishEnd", ticket: ticket, choice: schema }
    val complete = before.with("frame", "complete")
    all {
      allocated(before, ticket),
      if (ticket != before.active) {
        if (allowLateSuccess and before.intent == "logout" and before.loginHeaders.contains(ticket) and details.contains(schema))
          record(event, before.with("nextAccepted", ticket), "none")
        else record(event, before, "none")
      } else all {
        before.phase == "finish" and frameProgress.contains(before.frame),
        if (details.contains(schema) and (before.intent == "register" or before.nextPending))
          record(event, show(complete, ticket, schema, if (before.intent == "login") ticket else 0), "render")
        else record(event, invalidate(before, if (details.contains(schema)) "missingNext" else schema), "none"),
      },
    }
  }

  action statusEnd(ticket: int, schema: str, allowAdoption: bool): bool = {
    val before = view
    val event = { op: "statusEnd", ticket: ticket, choice: schema }
    val settled = before.with("phase", "settled").with("frame", "complete").with("nextPending", false)
    all {
      allocated(before, ticket),
      if (ticket != before.active) record(event, before, "none")
      else all {
        before.phase == "status" and frameProgress.contains(before.frame),
        if (schema == "signedOut") record(event, settled.with("outcome", "signedOut"), "none")
        else if (details.contains(schema))
          record(event, settled.with("advisory", schema).with("rendered", ticket).with("outcome", "advisory")
            .with("nextAccepted", if (allowAdoption and before.nextPending) ticket else 0), "render")
        else record(event, invalidate(before, schema), "none"),
      },
    }
  }

  action logoutEnd(ticket: int, schema: str): bool = {
    val before = view
    val event = { op: "logoutEnd", ticket: ticket, choice: schema }
    all {
      allocated(before, ticket),
      if (ticket != before.active) record(event, before, "none")
      else all {
        before.phase == "logout" and frameProgress.contains(before.frame),
        if (schema == "ack") record(event,
          before.with("phase", "settled").with("frame", "complete").with("outcome", "logoutConfirmed"), "none")
        else record(event, invalidate(before, schema), "none"),
      },
    }
  }

  action callbackError(ticket: int, reason: str, requireTicket: bool): bool = {
    val before = view
    all {
      allocated(before, ticket),
      record({ op: "error", ticket: ticket, choice: reason },
        if ((not(requireTicket) or ticket == before.active) and before.active != 0 and before.phase != "settled")
          invalidate(before, reason) else before, "none"),
    }
  }

  action callbackFinally(ticket: int): bool = {
    val before = view
    all {
      allocated(before, ticket),
      record({ op: "finally", ticket: ticket, choice: "na" }, before, "none"),
    }
  }

  action reset(reason: str, erase: bool): bool = {
    val before = view
    val cleared = invalidate(before, reason)
    record({ op: reason, ticket: 0, choice: "na" },
      if (erase) cleared else cleared.with("detail", before.detail).with("rendered", before.rendered), "none")
  }

  action idlePoll: bool = {
    val before = view
    record({ op: "poll", ticket: 0, choice: "na" }, before, "none")
  }

  action step: bool = any {
    nondet fragment = fragments.oneOf()
    capture(fragment),
    nondet observed = scrubResults.oneOf()
    scrub(observed),
    ready,
    nondet intent = intents.oneOf()
    nondet contextClass = contexts.oneOf()
    start(intent, contextClass),
    passivePrompt(false),
    nondet ticket = Set(1, 2).oneOf()
    nondet headerClass = headersSeen.oneOf()
    receiveHeaders(ticket, headerClass),
    nondet ticket = Set(1, 2).oneOf()
    nondet chunkClass = Set("positive").union(details).oneOf()
    receiveChunk(ticket, chunkClass, false),
    nondet ticket = Set(1, 2).oneOf()
    nondet schema = Set("valid").union(badOptions).union(badBodies).oneOf()
    optionsEnd(ticket, schema, false),
    nondet ticket = Set(1, 2).oneOf()
    nondet credentialClass = credentials.oneOf()
    credential(ticket, credentialClass, false),
    nondet ticket = Set(1, 2).oneOf()
    nondet schema = details.union(badBodies).oneOf()
    finishEnd(ticket, schema, false),
    nondet ticket = Set(1, 2).oneOf()
    nondet schema = details.union(Set("signedOut")).union(badBodies).oneOf()
    statusEnd(ticket, schema, false),
    nondet ticket = Set(1, 2).oneOf()
    nondet schema = Set("ack").union(badBodies).oneOf()
    logoutEnd(ticket, schema),
    nondet ticket = Set(1, 2).oneOf()
    nondet reason = failures.oneOf()
    callbackError(ticket, reason, true),
    nondet ticket = Set(1, 2).oneOf()
    callbackFinally(ticket),
    nondet reason = resets.oneOf()
    reset(reason, true),
    all { view.phase == "invalidated", idlePoll },
  }

  val skipScrubSafe = requests.contains(effect) implies view.scrubResult == "removed"
  val autoPromptSafe = effect == "prompt" implies all {
    inp.op == "optionsEnd",
    inp.ticket == priorActive and view.active == priorActive and priorActive != 0,
    Set("register", "login").contains(view.intent),
  }
  val badListsSafe = effect == "prompt" implies inp.choice != "badLists"
  val missingHandleSafe = effect == "loginFinish" implies
    (inp.op == "credential" and inp.choice == "valid" and inp.ticket == priorActive and priorActive != 0)
  val omitTicketSafe = (inp.ticket != 0 and inp.ticket != priorActive) implies
    (view == retiredBefore and effect == "none")
  val lateSuccessSafe = view.intent == "logout" implies view.nextAccepted == 0
  val retainRevokedSafe = view.phase == "invalidated" implies
    (view.detail == "na" and view.advisory == "na" and view.rendered == 0)
  val partialRenderSafe = (effect == "render" or view.rendered != 0) implies view.frame == "complete"
  val statusAdoptSafe = view.intent == "status" implies view.nextAccepted == 0

  val lifecycleSafe = all {
    view.issued >= 0 and view.issued <= 2,
    view.active != 0 implies (view.active == view.issued and intents.contains(view.intent)),
    view.active == 0 implies (view.intent == "na" and not(view.nextPending) and view.nextAccepted == 0),
    view.invitation implies (view.scrubResult == "removed" and Set("scrubbed", "idle").contains(view.phase)),
    view.phase == "invalidated" implies
      (view.active == 0 and not(view.invitation) and view.fragment == "na" and view.frame == "na"),
    view.phase == "prompt" implies (view.frame == "complete" and view.active != 0 and view.optionsSchema == "valid"),
    view.nextPending implies (Set("finish", "status").contains(view.phase) and frameProgress.contains(view.frame)),
    view.rendered != 0 implies (view.rendered == view.active and view.phase == "settled" and
      (details.contains(view.detail) or details.contains(view.advisory))),
    effect == "render" implies ((inp.op == "finishEnd" or inp.op == "statusEnd") and
      details.contains(inp.choice) and inp.ticket == view.rendered and inp.ticket == priorActive),
    view.nextAccepted != 0 implies (view.intent == "login" and view.outcome == "shown" and
      view.nextAccepted == view.active and view.nextAccepted == view.rendered and view.frame == "complete"),
    effect == "prompt" implies inp.choice == "valid",
    effect == "registerFinish" implies (inp.op == "credential" and inp.choice == "valid" and inp.ticket == priorActive),
    effect == "logoutPost" implies (view.detail == "na" and view.advisory == "na" and
      view.rendered == 0 and not(view.nextPending)),
    Set("none", "replaceHistory", "prompt", "render").union(requests).contains(effect),
  }

  val safe = skipScrubSafe and autoPromptSafe and badListsSafe and missingHandleSafe and
    omitTicketSafe and lateSuccessSafe and retainRevokedSafe and partialRenderSafe and statusAdoptSafe and lifecycleSafe

  action openPage(fragment: str): bool = init
    .then(capture(fragment)).expect(effect == "replaceHistory" and view.phase == "cold")
    .then(scrub("removed")).expect(view.phase == "scrubbed" and view.fragment == "na" and safe)
    .then(ready).expect(view.phase == "idle" and effect == "none")

  action loginPrompt: bool = openPage("empty")
    .then(start("login", "explicitSecureTop")).expect(effect == "loginOptions" and view.active == 1)
    .then(receiveHeaders(1, "absent")).expect(view.frame == "headers" and not(view.nextPending))
    .then(optionsEnd(1, "valid", false)).expect(view.phase == "prompt" and effect == "prompt" and safe)

  action loginPending: bool = loginPrompt
    .then(credential(1, "valid", false)).expect(view.phase == "finish" and effect == "loginFinish")
    .then(receiveHeaders(1, "canonical")).expect(view.nextPending and view.nextAccepted == 0 and view.rendered == 0)

  action loginShown: bool = loginPending
    .then(finishEnd(1, "userU", false)).expect(view.detail == "userU" and view.rendered == 1 and
      view.nextAccepted == 1 and not(view.nextPending) and effect == "render" and safe)

  action logoutWon: bool = loginPending
    .then(start("logout", "explicitSecureTop")).expect(view.active == 2 and effect == "logoutPost" and not(view.nextPending))
    .then(receiveHeaders(2, "absent")).expect(view.phase == "logout" and view.frame == "headers")
    .then(logoutEnd(2, "ack")).expect(view.outcome == "logoutConfirmed" and view.nextAccepted == 0 and safe)

  action registerOptions: bool = openPage("canonical").expect(view.invitation)
    .then(start("register", "explicitSecureTop")).expect(view.active == 1 and not(view.invitation) and effect == "registerOptions")
    .then(receiveHeaders(1, "absent")).expect(view.frame == "headers" and safe)

  action switchedLogin: bool = openPage("empty")
    .then(start("login", "explicitSecureTop")).expect(view.active == 1 and effect == "loginOptions")
    .then(start("login", "explicitSecureTop")).expect(view.active == 2 and effect == "loginOptions" and safe)

  action statusPending: bool = openPage("empty")
    .then(start("status", "explicitSecureTop")).expect(view.active == 1 and effect == "statusGet")
    .then(receiveHeaders(1, "canonical")).expect(view.phase == "status" and view.nextPending and view.nextAccepted == 0 and safe)

  run emptyScrub_run = openPage("empty").expect(not(view.invitation) and view.scrubResult == "removed")
    .then(start("register", "explicitSecureTop")).expect(view.phase == "idle" and effect == "none" and view.issued == 0 and safe)

  run inviteRegister_run = registerOptions
    .then(optionsEnd(1, "valid", false)).expect(view.phase == "prompt" and effect == "prompt")
    .then(credential(1, "valid", false)).expect(view.phase == "finish" and effect == "registerFinish")
    .then(receiveHeaders(1, "absent"))
    .then(finishEnd(1, "userV", false)).expect(view.detail == "userV" and view.rendered == 1 and view.nextAccepted == 0 and safe)

  run invalidScrub_run = openPage("invalid").expect(view.outcome == "invalidInvitation" and not(view.invitation))
    .then(start("register", "explicitSecureTop")).expect(view.issued == 0 and effect == "none" and safe)
    .then(start("login", "explicitSecureTop")).expect(effect == "loginOptions" and safe)

  run scrubFailure_run = init.then(capture("canonical")).expect(effect == "replaceHistory")
    .then(scrub("failed")).expect(view.phase == "invalidated" and view.outcome == "scrubFailed" and not(view.invitation))
    .then(start("login", "explicitSecureTop")).expect(view.issued == 0 and effect == "none" and safe)

  run verifiedLogin_run = loginShown
    .then(start("logout", "explicitSecureTop"))
    .expect(view.active == 2 and view.detail == "na" and view.nextAccepted == 0 and effect == "logoutPost" and safe)
    .then(receiveHeaders(2, "absent")).then(logoutEnd(2, "ack"))
    .expect(view.outcome == "logoutConfirmed" and safe)

  run advisoryStatus_run = statusPending
    .then(statusEnd(1, "userV", false)).expect(view.advisory == "userV" and view.rendered == 1 and
      view.detail == "na" and view.nextAccepted == 0 and not(view.nextPending) and safe)
    .then(start("status", "explicitSecureTop")).expect(view.advisory == "na" and effect == "statusGet")
    .then(receiveHeaders(2, "absent"))
    .then(statusEnd(2, "signedOut", false)).expect(view.outcome == "signedOut" and view.rendered == 0 and safe)

  run cancelPrompt_run = loginPrompt
    .then(credential(1, "cancelled", false))
    .expect(view.phase == "invalidated" and view.outcome == "cancelled" and effect == "none" and safe)

  run lateFinish_run = logoutWon
    .then(finishEnd(1, "userU", false)).expect(view.outcome == "logoutConfirmed" and view.nextAccepted == 0 and
      view.detail == "na" and effect == "none" and safe)

  run staleFinally_run = switchedLogin
    .then(callbackFinally(1)).expect(view.active == 2 and view.phase == "options" and effect == "none" and safe)
    .then(receiveHeaders(2, "absent")).then(optionsEnd(2, "valid", false))
    .expect(view.active == 2 and effect == "prompt" and safe)

  run partialBody_run = loginPending
    .then(receiveChunk(1, "userU", false)).expect(view.frame == "prefix" and view.nextPending and view.rendered == 0 and safe)
    .then(receiveChunk(1, "positive", false)).expect(view.frame == "prefix" and view.nextAccepted == 0 and effect == "none")
    .then(finishEnd(1, "truncated", false)).expect(view.phase == "invalidated" and
      view.outcome == "truncated" and not(view.nextPending) and view.rendered == 0 and safe)

  run invalidOptions_run = registerOptions
    .then(optionsEnd(1, "badLists", false))
    .expect(view.phase == "invalidated" and view.outcome == "badLists" and effect == "none" and safe)

  run cookieSwap_run = loginShown
    .then(reset("cookieSwap", true))
    .expect(view.active == 0 and view.detail == "na" and view.nextAccepted == 0 and effect == "none" and safe)
    .then(start("status", "explicitSecureTop")).then(receiveHeaders(2, "canonical"))
    .then(statusEnd(2, "userV", false)).expect(view.advisory == "userV" and view.nextAccepted == 0 and safe)

  run logoutLost_run = loginShown
    .then(start("logout", "explicitSecureTop")).expect(view.active == 2 and view.rendered == 0 and effect == "logoutPost")
    .then(callbackError(2, "disconnect", true))
    .expect(view.phase == "invalidated" and view.outcome == "logoutUnconfirmed" and view.nextAccepted == 0 and safe)
    .then(callbackFinally(2)).expect(view.outcome == "logoutUnconfirmed" and effect == "none" and safe)

  run hideRestore_run = registerOptions
    .then(optionsEnd(1, "valid", false)).then(credential(1, "valid", false))
    .expect(effect == "registerFinish" and safe)
    .then(reset("pagehide", true)).expect(view.active == 0 and view.outcome == "enrollmentUncertain" and safe)
    .then(reset("restore", true)).expect(view.detail == "na" and view.outcome == "enrollmentUncertain" and effect == "none")
    .then(finishEnd(1, "userV", false)).expect(view.rendered == 0 and view.nextAccepted == 0 and safe)
    .then(start("login", "explicitSecureTop")).expect(effect == "loginOptions" and view.active == 2 and safe)

  run exhaustedIntent_run = switchedLogin
    .then(start("login", "explicitSecureTop")).expect(view.outcome == "exhausted" and
      view.issued == 2 and view.active == 0 and effect == "none" and safe)
    .then(start("login", "explicitSecureTop")).expect(view.issued == 2 and view.active == 0 and effect == "none" and safe)

  run promptCold_disabled = init.then(optionsEnd(1, "valid", false).fail())
  run finishCold_disabled = init.then(credential(1, "valid", false).fail())

  action unscrubbedCapture: bool = init.then(capture("empty"))
    .expect(view.phase == "cold" and view.scrubResult == "na" and effect == "replaceHistory" and safe)

  run controlskipScrub_run = unscrubbedCapture
    .then(start("login", "explicitSecureTop")).expect(view.active == 0 and effect == "none" and safe)
  run skipScrub_counterexample_run = unscrubbedCapture
    .then(begin("login", "explicitSecureTop", false)).expect(effect == "loginOptions" and not(skipScrubSafe))

  run controlautoPrompt_run = openPage("empty").expect(safe)
    .then(passivePrompt(false)).expect(view.phase == "idle" and effect == "none" and safe)
  run autoPrompt_counterexample_run = openPage("empty").expect(safe)
    .then(passivePrompt(true)).expect(effect == "prompt" and not(autoPromptSafe))

  run controlbadLists_run = registerOptions.expect(safe)
    .then(optionsEnd(1, "badLists", false)).expect(effect == "none" and safe)
  run badLists_counterexample_run = registerOptions.expect(safe)
    .then(optionsEnd(1, "badLists", true)).expect(effect == "prompt" and not(badListsSafe))

  run controlmissingHandle_run = loginPrompt.expect(safe)
    .then(credential(1, "missingHandle", false)).expect(view.outcome == "missingHandle" and effect == "none" and safe)
  run missingHandle_counterexample_run = loginPrompt.expect(safe)
    .then(credential(1, "missingHandle", true)).expect(effect == "loginFinish" and not(missingHandleSafe))

  run controlomitTicket_run = switchedLogin.expect(safe)
    .then(callbackError(1, "timeout", true)).expect(view.active == 2 and view.phase == "options" and safe)
  run omitTicket_counterexample_run = switchedLogin.expect(safe)
    .then(callbackError(1, "timeout", false)).expect(view.active == 0 and view.phase == "invalidated" and not(omitTicketSafe))

  run controllateSuccess_run = logoutWon.expect(safe)
    .then(finishEnd(1, "userU", false)).expect(view.nextAccepted == 0 and safe)
  run lateSuccess_counterexample_run = logoutWon.expect(safe)
    .then(finishEnd(1, "userU", true)).expect(view.nextAccepted == 1 and not(lateSuccessSafe))

  run controlretainRevoked_run = loginShown.expect(safe)
    .then(reset("bindingLoss", true)).expect(view.detail == "na" and safe)
  run retainRevoked_counterexample_run = loginShown.expect(safe)
    .then(reset("bindingLoss", false)).expect(view.detail == "userU" and not(retainRevokedSafe))

  run controlpartialRender_run = loginPending.expect(safe)
    .then(receiveChunk(1, "userU", false)).expect(view.frame == "prefix" and view.rendered == 0 and effect == "none" and safe)
  run partialRender_counterexample_run = loginPending.expect(safe)
    .then(receiveChunk(1, "userU", true)).expect(view.frame == "prefix" and effect == "render" and not(partialRenderSafe))

  run controlstatusAdopt_run = statusPending.expect(safe)
    .then(statusEnd(1, "userV", false)).expect(view.advisory == "userV" and view.nextAccepted == 0 and safe)
  run statusAdopt_counterexample_run = statusPending.expect(safe)
    .then(statusEnd(1, "userV", true)).expect(view.nextAccepted == 1 and not(statusAdoptSafe))

  // Deterministic Rust refutation drivers choose the same ordinary events as
  // the directed runs before taking one opt-in decision. No driver assigns
  // a state or constructs a ticket.
  action guidePage(fragment: str): bool = {
    val before = view
    if (before.phase == "cold" and before.fragment == "na") capture(fragment)
    else if (before.phase == "cold") scrub("removed")
    else ready
  }

  action guideLogin: bool = {
    val before = view
    if (Set("cold", "scrubbed").contains(before.phase)) guidePage("empty")
    else if (before.phase == "idle") start("login", "explicitSecureTop")
    else if (before.phase == "options" and before.frame == "na") receiveHeaders(1, "absent")
    else if (before.phase == "options") optionsEnd(1, "valid", false)
    else if (before.phase == "prompt") credential(1, "valid", false)
    else if (before.phase == "finish" and before.frame == "na") receiveHeaders(1, "canonical")
    else finishEnd(1, "userU", false)
  }

  action skipScrubStep: bool = {
    val before = view
    if (before.phase != "cold") idlePoll
    else if (before.fragment == "na") capture("empty")
    else begin("login", "explicitSecureTop", false)
  }

  action autoPromptStep: bool = {
    val phase = view.phase
    if (phase == "idle") passivePrompt(true)
    else if (phase == "prompt") idlePoll
    else guidePage("empty")
  }

  action badListsStep: bool = {
    val before = view
    if (Set("cold", "scrubbed").contains(before.phase)) guidePage("canonical")
    else if (before.phase == "idle") start("register", "explicitSecureTop")
    else if (before.phase == "options" and before.frame == "na") receiveHeaders(1, "absent")
    else if (before.phase == "options") optionsEnd(1, "badLists", true)
    else idlePoll
  }

  action missingHandleStep: bool = {
    val phase = view.phase
    if (phase == "prompt") credential(1, "missingHandle", true)
    else if (phase == "finish") idlePoll
    else guideLogin
  }

  action omitTicketStep: bool = {
    val before = view
    if (Set("cold", "scrubbed").contains(before.phase)) guidePage("empty")
    else if (before.issued < 2) start("login", "explicitSecureTop")
    else if (before.phase == "options") callbackError(1, "timeout", false)
    else idlePoll
  }

  action lateSuccessStep: bool = {
    val before = view
    if (before.phase == "finish" and before.nextPending) start("logout", "explicitSecureTop")
    else if (before.phase == "logout" and before.frame == "na") receiveHeaders(2, "absent")
    else if (before.phase == "logout") logoutEnd(2, "ack")
    else if (before.phase == "settled" and before.nextAccepted == 0) finishEnd(1, "userU", true)
    else if (before.phase == "settled") idlePoll
    else guideLogin
  }

  action retainRevokedStep: bool = {
    val phase = view.phase
    if (phase == "settled") reset("bindingLoss", false)
    else if (phase == "invalidated") idlePoll
    else guideLogin
  }

  action partialRenderStep: bool = {
    val before = view
    if (before.phase == "finish" and before.nextPending) receiveChunk(1, "userU", true)
    else if (before.phase == "settled") idlePoll
    else guideLogin
  }

  action statusAdoptStep: bool = {
    val before = view
    if (Set("cold", "scrubbed").contains(before.phase)) guidePage("empty")
    else if (before.phase == "idle") start("status", "explicitSecureTop")
    else if (before.phase == "status" and before.frame == "na") receiveHeaders(1, "canonical")
    else if (before.phase == "status") statusEnd(1, "userV", true)
    else idlePoll
  }
}
