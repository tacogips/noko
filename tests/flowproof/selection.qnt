// Finite saved-plan and selector domain. Inputs name concrete fixture choices;
// the replay owns the bytes, parses independently, and observes each boundary.
module selection {
  pure val wrike = "wrike.tasks.create"
  pure val wrikeUpdate = "wrike.tasks.update"
  pure val batch = "resend.emails.batch"
  pure val update = "resend.emails.update"
  pure val ocr = "google-document-ocr.processors.batchProcess"
  pure val draft = "gmail.draft_create"
  pure val send = "gmail.send_message"
  pure val collectMail = "gmail.collect"
  pure val resumeMail = "gmail.resume"
  pure val projects = "google-service.projects.list"
  pure val savedRows = Set(wrike, batch, update, ocr, draft, send, collectMail, resumeMail, projects)
  pure val mutationRows = Set(wrike, batch, update, ocr, draft, send)
  pure val serviceRows = Set(wrike, batch, update, ocr, send)
  pure val legacyMail = Set(draft, collectMail, resumeMail)
  pure val selectorRows = savedRows.union(Set(wrikeUpdate))

  type Input = { op: str, saved: str, location: str, coordinate: str, sequence: int,
                 selector: str, variant: str }
  type Lowered = { tag: str, arm: str, operation: str, account: str }
  type Preview = { service: bool, gmail: bool, google: bool,
                   stepId: str, source: str, instance: str, sequence: int }
  type Grant = { arm: str, operation: str, account: str, readerAccount: str, readerRight: str,
                 readPath: str, storageAccount: str, bucketRight: str, objectRight: str,
                 listRight: str, payment: str, approvalId: str, confirmation: str }
  type Dispatch = { serviceOnly: bool, activePresent: bool, livePresent: bool, cancelPresent: bool,
                    startedPresent: bool, deadlinePresent: bool, previewValid: bool,
                    policyPresent: bool, inode: int, runId: int, serial: int, wave: int,
                    item: int, productivityBound: bool }
  type Observation = { parseKind: str, grant: Grant, structural: str, binding: str,
                       preparation: str, guardResult: str, dispatch: Dispatch,
                       remainingMs: int, budgetMs: int, anchoredBeforeSample: bool, workerEntries: int }

  pure val initialInput: Input = { op: "init", saved: "", location: "", coordinate: "",
    sequence: 0, selector: "", variant: "" }
  pure val emptyLowered: Lowered = { tag: "Invalid", arm: "None", operation: "", account: "" }
  pure val emptyPreview: Preview = { service: false, gmail: false, google: false,
    stepId: "", source: "", instance: "", sequence: 0 }
  pure val emptyGrant: Grant = { arm: "None", operation: "", account: "", readerAccount: "",
    readerRight: "", readPath: "", storageAccount: "", bucketRight: "", objectRight: "",
    listRight: "", payment: "", approvalId: "", confirmation: "" }
  pure val noDispatch: Dispatch = { serviceOnly: false, activePresent: false, livePresent: false,
    cancelPresent: false, startedPresent: false, deadlinePresent: false, previewValid: false,
    policyPresent: false, inode: 0, runId: 0, serial: 0, wave: 0, item: 0, productivityBound: false }
  pure val noProbe: Observation = { parseKind: "", grant: emptyGrant, structural: "",
    binding: "", preparation: "", guardResult: "", dispatch: noDispatch, remainingMs: 0,
    budgetMs: 0, anchoredBeforeSample: false, workerEntries: 0 }

  var inp: Input
  var saved: str
  var lowered: Lowered
  var preview: Preview
  var observed: Observation
  // Only the immediately preceding applicable observation is usable.
  var draftBeforeSend: bool
  var previousExact: bool

  pure def classify(row: str): { tag: str, arm: str } =
    if (row == wrike or row == wrikeUpdate) { tag: "Wrike", arm: "Wrike_View" }
    else if (row == batch or row == update) { tag: "Resend", arm: "Resend_View" }
    else if (row == ocr) { tag: "DocumentOCR", arm: "DocumentOCR_View" }
    else if (row == draft) { tag: "Gmail_Draft_Create", arm: "Gmail_View" }
    else if (row == collectMail) { tag: "Gmail_Collect", arm: "Gmail_View" }
    else if (row == resumeMail) { tag: "Gmail_Resume", arm: "Gmail_View" }
    else if (row == send) { tag: "Gmail_Action", arm: "Gmail_Action_View" }
    else { tag: "Google_Service", arm: "Google_Service_View" }

  pure def pick(a: Input): Lowered =
    if (a.location == "native") {
      val view = classify(a.saved)
      { tag: view.tag, arm: view.arm, operation: a.saved, account: "saved" }
    } else emptyLowered

  pure def pin(a: Input, node: Lowered): Preview =
    if (node.arm == "None" or a.coordinate != "saved") emptyPreview
    else { service: node.arm != "Gmail_View" and node.arm != "Google_Service_View",
           gmail: node.arm == "Gmail_View", google: node.arm == "Google_Service_View",
           stepId: "native", source: "saved-revision", instance: "compiled-instance", sequence: a.sequence }

  pure def canonicalGrant(row: str): Grant = {
    val g = { ...emptyGrant, operation: row, account: "saved",
      approvalId: if (mutationRows.contains(row) or row == wrikeUpdate) "approved" else "",
      confirmation: if (mutationRows.contains(row) or row == wrikeUpdate) "approved" else "" }
    if (row == wrike or row == wrikeUpdate)
      { ...g, arm: "Wrike", readerAccount: "reader", readerRight: if (row == wrike) "tasks.list" else "tasks.get" }
    else if (row == batch) { ...g, arm: "Resend", readPath: "input", payment: "paid-send" }
    else if (row == update)
      { ...g, arm: "Resend", readerAccount: "reader", readerRight: "emails.get", readPath: "input" }
    else if (row == ocr) { ...g, arm: "DocumentOCR", readerAccount: "reader", readerRight: "operations.get",
      storageAccount: "storage", bucketRight: "buckets.get", objectRight: "objects.get",
      listRight: "objects.list", payment: "ocr-paid" }
    else if (row == send) { ...g, arm: "Gmail_Action", payment: "Send" }
    else if (row == projects) { ...g, arm: "Google_Service" }
    else { ...g, arm: "Gmail" }
  }

  // Wrike's reader pair is optional in grammar but exact in the saved view.
  // Different valid accounts or absolute paths also survive syntax checking.
  pure def parse(row: str, variation: str): Grant = {
    val g = canonicalGrant(row)
    if (variation == "exact" or variation == "changed_file") g
    else if (variation == "other_account") { ...g, account: "other" }
    else if (variation == "changed_confirmation") { ...g, confirmation: "changed" }
    else if (variation == "omit_wrike_reader") { ...g, readerAccount: "", readerRight: "" }
    else if (variation == "other_reader_account") { ...g, readerAccount: "other-reader" }
    else if (variation == "other_read_path") { ...g, readPath: "other-input" }
    else emptyGrant
  }

  pure def structuralMatch(row: str, g: Grant): bool = {
    val expected = canonicalGrant(row)
    and {
      g.arm == expected.arm, g.operation == row, g.account == "saved",
      // Resend's saved view has no reader alias; the approval binds it.
      if (row == update) g.readerAccount != "" and g.readerAccount != g.account
      else g.readerAccount == expected.readerAccount,
      g.readerRight == expected.readerRight,
      g.readPath == expected.readPath, g.storageAccount == expected.storageAccount,
      g.bucketRight == expected.bucketRight, g.objectRight == expected.objectRight,
      g.listRight == expected.listRight, g.payment == expected.payment,
    }
  }

  pure def selectorProbe(a: Input): Observation = {
    val g = parse(a.selector, a.variant)
    if (g.arm == "None") { ...noProbe, parseKind: "Usage" }
    else { ...noProbe, parseKind: "Ok", grant: g,
           structural: if (structuralMatch(a.saved, g)) "Matched" else "Mismatch" }
  }

  pure val commonGuardDefects = Set("mixed_grant", "missing_active", "missing_live",
    "nil_cancel", "zero_start", "zero_deadline", "invalid_preview", "zero_policy",
    "zero_inode", "zero_run", "zero_serial", "nonzero_wave", "nonzero_item")

  pure def guardVariants(row: str): Set[str] = {
    val common = commonGuardDefects.union(Set("exact"))
    if (row == send) common.union(Set("absent_productivity_binding")) else common
  }

  pure def dispatchFor(a: Input): Dispatch =
    { serviceOnly: a.variant != "mixed_grant", activePresent: a.variant != "missing_active",
      livePresent: a.variant != "missing_live", cancelPresent: a.variant != "nil_cancel",
      startedPresent: a.variant != "zero_start", deadlinePresent: a.variant != "zero_deadline",
      previewValid: a.variant != "invalid_preview", policyPresent: a.variant != "zero_policy",
      inode: if (a.variant == "zero_inode") 0 else 1,
      runId: if (a.variant == "zero_run") 0 else 1,
      serial: if (a.variant == "zero_serial") 0 else 1,
      wave: if (a.variant == "nonzero_wave") 1 else 0,
      item: if (a.variant == "nonzero_item") 1 else 0,
      productivityBound: a.saved == send and a.variant != "absent_productivity_binding" }

  pure def guardProbe(a: Input): Observation = {
    val d = dispatchFor(a)
    val accepted = d.serviceOnly and d.activePresent and d.livePresent and d.cancelPresent
      and d.startedPresent and d.deadlinePresent and d.previewValid and d.policyPresent
      and d.inode != 0 and d.runId != 0 and d.serial != 0 and d.wave == 0 and d.item == 0
      and (a.saved != send or d.productivityBound)
    { ...noProbe, grant: canonicalGrant(a.saved), dispatch: d,
      guardResult: if (accepted) "Accepted" else "Refused" }
  }

  pure def hostProbe(a: Input): Observation = {
    val parsed = parse(a.saved, a.variant)
    val g = if (parsed.arm == "None") canonicalGrant(a.saved) else parsed
    val matched = structuralMatch(a.saved, g)
    val authorized = matched and g.confirmation != "changed" and a.variant != "changed_file"
      and a.sequence == 1 and (a.saved != update or g.readerAccount == "reader")
    val current = authorized and a.variant != "foreign_run" and a.variant != "other_step" and a.variant != "not_fresh"
    val left = if (not(current)) 0 else if (a.variant == "budget_one") 1
      else if (a.variant == "long_mail_budget") 600002 else 2
    val prepared = left > 1
    val budget = if (not(prepared)) 0 else if (left > 600001 and Set(draft, send).contains(a.saved))
      600000 else left - 1
    { ...noProbe, grant: g, parseKind: "Ok", structural: if (matched) "Matched" else "Mismatch",
      binding: if (not(matched)) "" else if (authorized) "Accepted" else "Refused",
      preparation: if (not(authorized)) "" else if (prepared) "Prepared" else "Refused",
      remainingMs: left, budgetMs: budget, anchoredBeforeSample: current,
      workerEntries: if (prepared) 1 else 0 }
  }

  action init = all {
    inp' = initialInput, saved' = "", lowered' = emptyLowered, preview' = emptyPreview,
    observed' = noProbe, draftBeforeSend' = false, previousExact' = false,
  }

  action selectRow(a: Input): bool = {
    val node = pick(a)
    val selected = pin(a, node)
    val draftSeen = inp.op == "select" and saved == draft and preview.gmail
      and a.saved == send and selected.service and preview.sequence == selected.sequence
    all {
      inp' = a, saved' = a.saved, lowered' = node, preview' = selected,
      observed' = noProbe, draftBeforeSend' = draftSeen, previousExact' = false,
    }
  }

  pure def secondaryProbe(a: Input): bool =
    a.op == "selector" and a.saved == update and a.selector == update and a.variant == "wrong_reader_right"

  pure def storageProbe(a: Input): bool =
    a.op == "selector" and a.saved == ocr and a.selector == ocr and a.variant == "duplicate_storage"

  action probe(a: Input): bool = {
    val result = if (a.op == "selector") selectorProbe(a)
      else if (a.op == "guard") guardProbe(a) else hostProbe(a)
    val draftCross = draftBeforeSend and inp.op == "select" and a.op == "selector"
      and a.saved == send and a.selector == draft and a.variant == "exact"
    val consecutive = inp.saved == a.saved and inp.op == a.op and inp.variant == "exact"
    val priorMatch = consecutive and inp.selector == a.selector and observed.structural == "Matched"
    val priorGuard = consecutive and observed.guardResult == "Accepted"
    val prior = (priorMatch and (secondaryProbe(a) or storageProbe(a)))
      or (priorGuard and a.op == "guard" and a.variant == "nonzero_item")
    all {
      inp' = a, saved' = saved, lowered' = lowered, preview' = preview,
      observed' = result, draftBeforeSend' = draftCross, previousExact' = prior,
    }
  }

  pure def selectionInput(row: str, location: str, coordinate: str, seq: int): Input =
    { ...initialInput, op: "select", saved: row, location: location, coordinate: coordinate, sequence: seq }

  pure def probeInput(op: str, row: str, selector: str, variation: str, seq: int): Input =
    { ...initialInput, op: op, saved: row, selector: selector, variant: variation, sequence: seq }

  pure def selectorDefects(row: str): Set[str] = {
    val common = Set("other_account", "duplicate_right", "extra_right")
    val withApproval = if (mutationRows.contains(row))
      common.union(Set("bad_id", "bad_confirmation", "missing_approval", "changed_confirmation", "mixed_legacy_service"))
      else common
    if (row == wrike)
      withApproval.union(Set("omit_wrike_reader", "missing_reader", "missing_reader_right",
                             "other_reader_account", "wrong_reader_right", "reader_alias"))
    else if (row == batch) withApproval.union(Set("missing_paid", "other_read_path", "missing_read_path"))
    else if (row == update)
      withApproval.union(Set("unexpected_paid", "wrong_reader_right", "other_reader_account", "reader_alias",
                             "missing_reader", "other_read_path", "missing_read_path"))
    else if (row == ocr)
      withApproval.union(Set("missing_paid", "missing_reader", "wrong_reader_right", "other_reader_account",
                             "reader_alias", "storage_writer_alias", "storage_reader_alias",
                             "missing_storage", "wrong_storage", "duplicate_storage"))
    else if (row == send) withApproval.union(Set("missing_send", "bare_gmail_send"))
    else withApproval
  }

  pure def hostVariants(row: str, seq: int): Set[str] =
    if (seq == 2) Set("exact")
    else if (row == batch or row == update) {
      val common = Set("exact", "changed_confirmation", "changed_file", "foreign_run", "other_step", "not_fresh", "budget_one")
      if (row == update) common.union(Set("other_reader_account")) else common
    }
    else if (row == draft or row == send)
      Set("exact", "changed_confirmation", "changed_file", "foreign_run", "other_step",
          "not_fresh", "budget_one", "long_mail_budget")
    else Set("exact", "changed_confirmation", "foreign_run", "other_step", "not_fresh", "budget_one")

  action chooseSelection = {
    nondet row = savedRows.oneOf()
    nondet location = Set("native", "literal").oneOf()
    nondet coordinate = (if (location == "literal") Set("saved") else Set("saved", "foreign")).oneOf()
    nondet seq = (if (location == "native" and coordinate == "saved") Set(1, 2) else Set(1)).oneOf()
    selectRow(selectionInput(row, location, coordinate, seq))
  }

  action chooseProbe = all {
    preview.sequence != 0,
    {
      nondet kind = (if (serviceRows.contains(saved)) Set("selector", "guard", "host")
        else if (saved == draft) Set("selector", "host") else Set("selector")).oneOf()
      nondet row = (if (kind == "selector") selectorRows else Set(saved)).oneOf()
      nondet variation = (if (kind == "guard") guardVariants(saved)
        else if (kind == "host") hostVariants(saved, preview.sequence)
        else if (row == saved) selectorDefects(row).union(Set("exact"))
        else Set("exact")).oneOf()
      probe(probeInput(kind, saved, row, variation, preview.sequence))
    },
  }

  // Repeated probes remain enabled on selected and denied rows. Bias toward
  // exact probes and the four witness continuations without excluding cases.
  action exactProbe = all {
    preview.sequence != 0,
    {
      nondet kind = (if (serviceRows.contains(saved)) Set("selector", "guard") else Set("selector")).oneOf()
      probe(probeInput(kind, saved, saved, "exact", preview.sequence))
    },
  }

  action inspectSelection = all {
    saved != "",
    inp' = { ...initialInput, op: "status", saved: saved },
    saved' = saved, lowered' = lowered, preview' = preview,
    observed' = noProbe, draftBeforeSend' = false, previousExact' = false,
  }

  action step = any {
    chooseSelection,
    chooseProbe,
    exactProbe,
    inspectSelection,
    all { saved == draft, preview.gmail,
          selectRow(selectionInput(send, "native", "saved", preview.sequence)) },
    all { draftBeforeSend, inp.op == "select",
          probe(probeInput("selector", send, draft, "exact", preview.sequence)) },
    all { saved == update, inp.op == "selector", inp.variant == "exact", observed.structural == "Matched",
          probe(probeInput("selector", update, update, "wrong_reader_right", preview.sequence)) },
    all { saved == ocr, inp.op == "selector", inp.variant == "exact", observed.structural == "Matched",
          probe(probeInput("selector", ocr, ocr, "duplicate_storage", preview.sequence)) },
    all { inp.op == "guard", observed.guardResult == "Accepted",
          probe(probeInput("guard", saved, saved, "nonzero_item", preview.sequence)) },
  }

  // Check tags, preview classes and accepted operands without invoking the
  // transition helpers. An ordinal is an approval coordinate, not a digest.
  val loweringSafe = {
    val nativeChosen = saved != "" and lowered.tag != "Invalid"
    val pinned = preview.sequence != 0
    and {
      if (inp.op == "select") nativeChosen == (inp.location == "native") else true,
      if (inp.op == "select") pinned == (inp.location == "native" and inp.coordinate == "saved") else true,
      if (inp.op == "select" and pinned) preview.sequence == inp.sequence else true,
      (lowered.tag == "Invalid") == (lowered.arm == "None"),
      if (nativeChosen) lowered.operation == saved and lowered.account == "saved"
      else lowered.operation == "" and lowered.account == "",
      nativeChosen implies (savedRows.contains(saved) and or {
          lowered.tag == "Wrike" and lowered.arm == "Wrike_View" and saved == wrike,
          lowered.tag == "Resend" and lowered.arm == "Resend_View" and Set(batch, update).contains(saved),
          lowered.tag == "DocumentOCR" and lowered.arm == "DocumentOCR_View" and saved == ocr,
          lowered.tag == "Gmail_Action" and lowered.arm == "Gmail_Action_View" and saved == send,
          lowered.tag == "Google_Service" and lowered.arm == "Google_Service_View" and saved == projects,
          lowered.arm == "Gmail_View" and ((saved == draft and lowered.tag == "Gmail_Draft_Create") or
            (saved == collectMail and lowered.tag == "Gmail_Collect") or
            (saved == resumeMail and lowered.tag == "Gmail_Resume"))
        }),
      preview.service == (pinned and serviceRows.contains(saved)),
      preview.gmail == (pinned and legacyMail.contains(saved)),
      preview.google == (pinned and saved == projects),
      if (pinned) nativeChosen and preview.stepId == "native" and
        preview.source == "saved-revision" and preview.instance == "compiled-instance"
        and Set(1, 2).contains(preview.sequence)
      else preview.stepId == "" and preview.source == "" and preview.instance == "",
    }
  }

  val acceptedOperands = {
    val g = observed.grant
    val rightArm =
      (g.arm == "Wrike" and saved == wrike) or
      (g.arm == "Resend" and Set(batch, update).contains(saved)) or
      (g.arm == "DocumentOCR" and saved == ocr) or
      (g.arm == "Gmail_Action" and saved == send) or
      (g.arm == "Gmail" and legacyMail.contains(saved)) or
      (g.arm == "Google_Service" and saved == projects)
    val accepts = observed.structural == "Matched" or observed.guardResult == "Accepted"
    accepts implies and {
      rightArm, g.operation == saved, g.account == "saved",
      if (saved == wrike) g.readerAccount == "reader" and g.readerRight == "tasks.list"
      else if (saved == update) Set("reader", "other-reader").contains(g.readerAccount) and g.readerRight == "emails.get"
      else if (saved == ocr) g.readerAccount == "reader" and g.readerRight == "operations.get"
      else g.readerAccount == "" and g.readerRight == "",
      g.readPath == (if (Set(batch, update).contains(saved)) "input" else ""),
      g.payment == (if (saved == batch) "paid-send" else if (saved == ocr) "ocr-paid" else if (saved == send) "Send" else ""),
      if (saved == ocr) g.storageAccount == "storage" and g.bucketRight == "buckets.get"
        and g.objectRight == "objects.get" and g.listRight == "objects.list"
      else g.storageAccount == "" and g.bucketRight == "" and g.objectRight == "" and g.listRight == "",
      g.approvalId == (if (mutationRows.contains(saved)) "approved" else ""),
      if (mutationRows.contains(saved)) Set("approved", "changed").contains(g.confirmation) else g.confirmation == "",
    }
  }

  val readerBindingSafe = {
    val substituted = saved == update and inp.selector == update and inp.variant == "other_reader_account"
    if (substituted) and {
      observed.parseKind == "Ok", observed.structural == "Matched",
      observed.grant.readerAccount == "other-reader", observed.grant.readerRight == "emails.get",
      if (inp.op == "host") observed.binding == "Refused" else observed.binding == "",
      observed.preparation == "", observed.guardResult == "", observed.workerEntries == 0,
    } else true
  }

  val safe = and {
    loweringSafe, acceptedOperands, readerBindingSafe,
    if (observed.parseKind == "Usage") observed.grant.arm == "None" and observed.structural == "" else true,
    if (inp.op == "guard") (observed.guardResult == "Accepted") == (inp.variant == "exact") else true,
    if (inp.op == "host" and observed.remainingMs <= 1) observed.workerEntries == 0 and observed.budgetMs == 0 else true,
    if (observed.binding == "Refused") observed.preparation == "" and observed.workerEntries == 0 else true,
    if (saved == update and (observed.binding == "Accepted" or observed.guardResult == "Accepted"))
      observed.grant.readerAccount == "reader" else true,
    observed.workerEntries >= 0 and observed.workerEntries <= 1,
    (observed.workerEntries == 1) == (observed.preparation == "Prepared"),
    if (observed.workerEntries > 0) observed.parseKind == "Ok" and observed.structural == "Matched"
      and observed.binding == "Accepted" and preview.sequence == 1
      and Set("exact", "long_mail_budget").contains(inp.variant) and observed.anchoredBeforeSample
      and observed.budgetMs > 0 and observed.budgetMs < observed.remainingMs
      and (not(Set(draft, send).contains(saved)) or observed.budgetMs <= 600000)
    else true,
  }

  val noScopeSplit = not(inp.op == "selector" and draftBeforeSend and saved == send and preview.service
    and observed.grant.arm == "Gmail" and observed.structural == "Mismatch" and observed.workerEntries == 0)
  val noSecondaryMatch = not(secondaryProbe(inp) and previousExact and observed.parseKind == "Usage")
  val noTicketRefusal = not(inp.op == "guard" and inp.variant == "nonzero_item" and previousExact
    and observed.dispatch.item == 1 and observed.guardResult == "Refused" and observed.workerEntries == 0)
  val noStorageBoundary = not(storageProbe(inp) and previousExact and observed.parseKind == "Usage")

  run scope_run = init
    .then(selectRow(selectionInput(draft, "native", "saved", 1))).expect(safe and preview.gmail)
    .then(selectRow(selectionInput(send, "native", "saved", 1))).expect(safe and preview.service)
    .then(probe(probeInput("selector", send, draft, "exact", 1))).expect(safe and not(noScopeSplit))

  run secondary_run = init
    .then(selectRow(selectionInput(update, "native", "saved", 1)))
    .then(probe(probeInput("selector", update, update, "exact", 1))).expect(safe and observed.structural == "Matched")
    .then(probe(probeInput("selector", update, update, "wrong_reader_right", 1))).expect(safe and not(noSecondaryMatch))
    .then(probe(probeInput("selector", update, update, "other_reader_account", 1)))
    .expect(safe and observed.structural == "Matched" and observed.binding == "")
    .then(probe(probeInput("host", update, update, "other_reader_account", 1)))
    .expect(safe and observed.structural == "Matched" and observed.binding == "Refused" and observed.workerEntries == 0)

  run ticket_run = init
    .then(selectRow(selectionInput(wrike, "native", "saved", 1)))
    .then(probe(probeInput("guard", wrike, wrike, "exact", 1))).expect(safe and observed.guardResult == "Accepted")
    .then(probe(probeInput("guard", wrike, wrike, "nonzero_item", 1))).expect(safe and not(noTicketRefusal))

  run storage_run = init
    .then(selectRow(selectionInput(ocr, "native", "saved", 1)))
    .then(probe(probeInput("selector", ocr, ocr, "exact", 1))).expect(safe and observed.structural == "Matched")
    .then(probe(probeInput("selector", ocr, ocr, "duplicate_storage", 1))).expect(safe and not(noStorageBoundary))
}
