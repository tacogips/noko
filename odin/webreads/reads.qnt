// Console reads over two connection slots. The expected route, status, code and
// keys are stated here independently of production. tests/web_reads/replay
// decodes `inp`, runs the public webreads decisions and compares every field.
// Fixed grant: source "report", run 7 owned by alpha, run 9 owned by beta.
module reads {
  type Slot = {
    phase: str,
    route: str,
    first: str,
    second: str,
    syntax: str,
    profileOk: bool,
    body: int,
    reads: int,
    status: int,
    code: str,
    shown: str,
  }

  type State = { configured: bool, row: str, a: Slot, b: Slot }

  type Input = {
    op: str,
    slot: str,
    method: str,
    target: str,
    profile: str,
    bytes: int,
    configured: bool,
    row: str,
  }

  type Shape = { route: str, first: str, second: str, syntax: str }
  type Reply = { status: int, code: str, shown: str }

  var s: State
  var inp: Input

  pure val idle: Slot = {
    phase: "idle", route: "none", first: "", second: "", syntax: "other",
    profileOk: true, body: 0, reads: 0, status: 0, code: "", shown: "",
  }
  pure val noInput: Input = {
    op: "init", slot: "", method: "", target: "", profile: "", bytes: 0,
    configured: true, row: "",
  }

  pure val targets = Set(
    "/api/v1/workflows/sources",
    "/api/v1/workflows/sources/report/definition",
    "/api/v1/workflows/sources/nonexistent-source/definition",
    "/api/v1/instances/alpha/executions",
    "/api/v1/instances/gamma/executions",
    "/api/v1/instances/nope/executions",
    "/api/v1/instances/alpha/executions/7",
    "/api/v1/instances/alpha/executions/9",
    "/api/v1/executions/7",
    "/api/v1/executions/nonexistent-session",
    "/api/v1/instances/alpha/environment",
    "/api/v1/instances/nope/environment",
    "/api/v1/workflows/sources?x=1",
    "/api/v1/workflows"
  )

  pure def shape(route: str, first: str, second: str): Shape =
    { route: route, first: first, second: second, syntax: "read" }

  pure def shapeOf(target: str): Shape =
    if (target == "/api/v1/workflows/sources") shape("sources", "", "")
    else if (target == "/api/v1/workflows/sources/report/definition") shape("definition", "report", "")
    else if (target == "/api/v1/workflows/sources/nonexistent-source/definition")
      shape("definition", "nonexistent-source", "")
    else if (target == "/api/v1/instances/alpha/executions") shape("executions", "alpha", "")
    else if (target == "/api/v1/instances/gamma/executions") shape("executions", "gamma", "")
    else if (target == "/api/v1/instances/nope/executions") shape("executions", "nope", "")
    else if (target == "/api/v1/instances/alpha/executions/7") shape("detail", "alpha", "7")
    else if (target == "/api/v1/instances/alpha/executions/9") shape("detail", "alpha", "9")
    else if (target == "/api/v1/executions/7") shape("global", "", "7")
    else if (target == "/api/v1/executions/nonexistent-session") shape("global", "", "nonexistent-session")
    else if (target == "/api/v1/instances/alpha/environment") shape("environment", "alpha", "")
    else if (target == "/api/v1/instances/nope/environment") shape("environment", "nope", "")
    else if (target == "/api/v1/workflows/sources?x=1")
      { route: "none", first: "", second: "", syntax: "invalid" }
    else { route: "none", first: "", second: "", syntax: "other" }

  pure def answered(status: int, code: str, shown: str): Reply = { status: status, code: code, shown: shown }
  pure val conflict: Reply = answered(409, "profile_or_instance_conflict", "")
  pure val noInstance: Reply = answered(404, "instance_not_found", "")
  pure val noSession: Reply = answered(404, "session_not_found", "")
  pure val unavailable: Reply = answered(503, "unavailable", "")

  pure def granted(session: str): bool = session == "7" or session == "9"

  pure def needsRead(configured: bool, slot: Slot): bool =
    configured and (slot.route == "executions" or slot.route == "detail" or slot.route == "environment"
      or (slot.route == "global" and granted(slot.second)))

  pure def answerOf(configured: bool, row: str, slot: Slot): Reply =
    if (slot.route == "sources") answered(200, "ok", if (configured) "report" else "")
    else if (slot.route == "definition")
      (if (configured and slot.first == "report") answered(200, "ok", "report")
       else answered(404, "workflow_source_not_found", ""))
    else if (slot.route == "global")
      (if (not(configured) or not(granted(slot.second))) noSession
       else if (row == "failed") unavailable
       else if (row == "removed") noSession
       else if (row == "changed") conflict
       else answered(200, "ok", slot.second))
    else if (not(configured)) (if (slot.route == "environment") conflict else noInstance)
    else if (row == "failed") unavailable
    else if (slot.first == "nope" or row == "removed")
      (if (slot.route == "environment") conflict else noInstance)
    else if (slot.route == "environment") answered(200, "ok", if (slot.first == "alpha") "A,B" else "")
    else if (slot.route == "executions")
      (if (slot.first != "alpha") answered(200, "ok", "")
       else if (row == "changed") conflict
       else answered(200, "ok", "7"))
    else if (not(slot.first == "alpha" and slot.second == "7")) noSession
    else if (row == "changed") conflict
    else answered(200, "ok", "7")

  pure def slotOf(state: State, which: str): Slot = if (which == "a") state.a else state.b

  pure def storeSlot(state: State, which: str, value: Slot): State =
    if (which == "a") state.with("a", value) else state.with("b", value)

  pure def replied(slot: Slot, reply: Reply): Slot =
    slot.with("phase", "replied").with("status", reply.status).with("code", reply.code).with("shown", reply.shown)

  action init: bool = all {
    s' = { configured: true, row: "same", a: idle, b: idle },
    inp' = noInput,
  }

  action launch(configured: bool): bool = all {
    s.a.phase == "idle",
    s.b.phase == "idle",
    inp' = noInput.with("op", "grant").with("configured", configured),
    s' = s.with("configured", configured),
  }

  action admit(which: str, method: str, target: str, profile: str, bytes: int): bool = {
    val found = shapeOf(target)
    val syntax = if (method == "GET") found.syntax else "other"
    val kept = if (syntax == "read") found else { route: "none", first: "", second: "", syntax: syntax }
    all {
      slotOf(s, which).phase == "idle",
      inp' = noInput.with("op", "admit").with("slot", which).with("method", method).with("target", target)
        .with("profile", profile).with("bytes", bytes),
      s' = storeSlot(s, which, idle.with("phase", "pending").with("route", kept.route)
        .with("first", kept.first).with("second", kept.second).with("syntax", syntax)
        .with("profileOk", profile == "" or profile == "default").with("body", bytes)),
    }
  }

  action fragment(which: str, bytes: int): bool = all {
    val slot = slotOf(s, which)
    all {
      slot.phase == "pending",
      inp' = noInput.with("op", "fragment").with("slot", which).with("bytes", bytes),
      s' = storeSlot(s, which, slot.with("body", slot.body + bytes)),
    },
  }

  action finish(which: str): bool = all {
    val slot = slotOf(s, which)
    val finishedSlot =
      if (slot.syntax == "other") replied(slot, answered(404, "unknown", ""))
      else if (slot.syntax == "invalid" or slot.body > 0) replied(slot, answered(400, "invalid_request", ""))
      else if (not(slot.profileOk)) replied(slot, conflict)
      else if (needsRead(s.configured, slot)) slot.with("phase", "lookup")
      else replied(slot, answerOf(s.configured, s.row, slot))
    all {
      slot.phase == "pending",
      inp' = noInput.with("op", "finish").with("slot", which),
      s' = storeSlot(s, which, finishedSlot),
    },
  }

  action lookup(which: str): bool = all {
    val slot = slotOf(s, which)
    all {
      slot.phase == "lookup",
      inp' = noInput.with("op", "lookup").with("slot", which),
      s' = storeSlot(s, which, replied(slot.with("reads", slot.reads + 1), answerOf(s.configured, s.row, slot))),
    },
  }

  action observeChange(row: str): bool = all {
    inp' = noInput.with("op", "change").with("row", row),
    s' = s.with("row", row),
  }

  action deliver(which: str): bool = all {
    slotOf(s, which).phase == "replied",
    inp' = noInput.with("op", "deliver").with("slot", which),
    s' = storeSlot(s, which, idle),
  }

  action disconnect(which: str): bool = all {
    slotOf(s, which).phase == "pending" or slotOf(s, which).phase == "lookup",
    inp' = noInput.with("op", "disconnect").with("slot", which),
    s' = storeSlot(s, which, idle),
  }

  action step: bool = {
    nondet which = Set("a", "b").oneOf()
    any {
      nondet configured = Set(true, false).oneOf()
      launch(configured),
      nondet method = Set("GET", "POST", "HEAD").oneOf()
      nondet target = targets.oneOf()
      nondet profile = Set("", "default", "other").oneOf()
      nondet bytes = Set(0, 0, 1).oneOf()
      admit(which, method, target, profile, bytes),
      nondet bytes = Set(0, 1).oneOf()
      fragment(which, bytes),
      finish(which),
      lookup(which),
      nondet row = Set("same", "changed", "removed", "failed").oneOf()
      observeChange(row),
      deliver(which),
      disconnect(which),
    }
  }

  pure def sound(configured: bool, slot: Slot): bool = all {
    slot.reads <= 1,
    // A refusal or a foreign request never reads.
    slot.code != "invalid_request" or slot.reads == 0,
    slot.code != "unknown" or slot.reads == 0,
    slot.profileOk or slot.reads == 0,
    // Success keys stay inside the grant and its owner.
    slot.status != 200 or slot.route != "executions" or slot.shown == "" or (slot.shown == "7" and slot.first == "alpha"),
    slot.status != 200 or slot.route != "detail" or (slot.shown == "7" and slot.first == "alpha"),
  }

  val safe: bool = all { sound(s.configured, s.a), sound(s.configured, s.b) }

  action ask(which: str, target: str): bool = admit(which, "GET", target, "", 0).then(finish(which))
  action fetch(which: str, target: str): bool = ask(which, target).then(lookup(which))

  run sources_run = init.then(ask("a", "/api/v1/workflows/sources"))
    .expect(s.a.status == 200 and s.a.reads == 0)

  run definition_run = init.then(ask("a", "/api/v1/workflows/sources/report/definition"))
    .expect(s.a.shown == "report")

  run definitionMissing_run = init.then(ask("a", "/api/v1/workflows/sources/nonexistent-source/definition"))
    .expect(s.a.status == 404 and s.a.reads == 0)

  run executions_run = init.then(fetch("a", "/api/v1/instances/alpha/executions"))
    .expect(s.a.shown == "7" and s.a.reads == 1)

  run executionsEmpty_run = init.then(fetch("a", "/api/v1/instances/gamma/executions"))
    .expect(s.a.status == 200 and s.a.shown == "")

  run instanceMissing_run = init.then(fetch("a", "/api/v1/instances/nope/executions"))
    .expect(s.a.code == "instance_not_found")

  run detail_run = init.then(fetch("a", "/api/v1/instances/alpha/executions/7"))
    .expect(s.a.route == "detail" and s.a.shown == "7")

  run wrongOwner_run = init.then(fetch("a", "/api/v1/instances/alpha/executions/9"))
    .expect(s.a.code == "session_not_found")

  run global_run = init.then(fetch("a", "/api/v1/executions/7"))
    .expect(s.a.status == 200)

  run globalUnknown_run = init.then(ask("a", "/api/v1/executions/nonexistent-session"))
    .expect(s.a.status == 404 and s.a.reads == 0)

  run environment_run = init.then(fetch("a", "/api/v1/instances/alpha/environment"))
    .expect(s.a.shown == "A,B")

  run environmentAbsent_run = init.then(fetch("a", "/api/v1/instances/nope/environment"))
    .expect(s.a.status == 409)

  run query_run = init.then(ask("a", "/api/v1/workflows/sources?x=1"))
    .expect(s.a.status == 400)

  run body_run = init.then(admit("a", "GET", "/api/v1/instances/alpha/environment", "", 0))
    .then(fragment("a", 0)).then(fragment("a", 1)).then(finish("a"))
    .expect(s.a.status == 400 and s.a.reads == 0)

  run profile_run = init.then(admit("a", "GET", "/api/v1/instances/alpha/executions", "other", 0))
    .then(finish("a"))
    .expect(s.a.status == 409 and s.a.reads == 0)

  run unknownPath_run = init.then(ask("a", "/api/v1/workflows"))
    .expect(s.a.code == "unknown")

  run postMethod_run = init.then(admit("a", "POST", "/api/v1/executions/7", "", 0)).then(finish("a"))
    .expect(s.a.code == "unknown" and s.a.reads == 0)

  run changed_run = init.then(ask("a", "/api/v1/executions/7")).then(observeChange("changed"))
    .then(lookup("a"))
    .expect(s.a.status == 409)

  run removed_run = init.then(observeChange("removed")).then(fetch("a", "/api/v1/executions/7"))
    .expect(s.a.code == "session_not_found")

  run failed_run = init.then(observeChange("failed")).then(fetch("a", "/api/v1/instances/alpha/executions"))
    .expect(s.a.status == 503)

  run unconfigured_run = init.then(launch(false)).then(ask("a", "/api/v1/instances/alpha/environment"))
    .expect(s.a.status == 409 and s.a.reads == 0)

  run twoSlots_run = init.then(admit("a", "GET", "/api/v1/instances/alpha/executions", "", 0))
    .then(admit("b", "GET", "/api/v1/workflows/sources", "default", 0))
    .then(finish("b")).then(finish("a")).then(deliver("b")).then(lookup("a")).then(deliver("a"))
    .expect(s.a.phase == "idle" and s.b.phase == "idle")

  run disconnect_run = init.then(ask("a", "/api/v1/executions/7")).then(disconnect("a"))
    .then(fetch("b", "/api/v1/executions/7"))
    .expect(s.a.reads == 0 and s.b.status == 200)
}
