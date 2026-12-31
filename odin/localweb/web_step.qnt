// Finite single-step preservation for the frozen web.step relation.
module web_step {
  type State = {
    phase: str,
    requested: int,
    port: int,
    generation: int,
    record: int,
    inventory: str,
    profile: str,
    status: int,
    code: str,
  }

  type Input = {
    op: str,
    requested: int,
    assigned: int,
    ok: bool,
    method: str,
    path: str,
    hostPort: int,
    token: int,
    announced: int,
    accumulated: int,
    elapsed: int,
    inventory: str,
    mounted: bool,
    navigation: bool,
  }

  type Pair = { s: State, inp: Input }
  type Transition = { enabled: bool, s: State, inp: Input }
  type Reply = { status: int, code: str }

  // Row identity is family + (before.s.phase, generation, record, inventory) + args.
  // Host arguments to web.send and web.send_root are derived from offset and port.
  type Operands = {
    wanted: int, assigned: int, ok: bool,
    method: str, path: str, offset: int, token: int, announced: int,
    accumulated: int, incoming: int, elapsed: int, found: str,
    mounted: bool, navigation: bool,
  }
  type Row = { family: str, before: Pair, args: Operands, actual: Transition }
  var row: Row

  // BEGIN SOURCE EXPRESSIONS (web.qnt).
  // Each action below returns its guard and both primed values. The sampler
  // does not use this guard to filter choices.
  pure val successor = 99
  pure val noInput: Input = {
    op: "init", requested: 0, assigned: 0, ok: true, method: "GET", path: "/healthz",
    hostPort: 0, token: -1, announced: 0, accumulated: 0, elapsed: 0, inventory: "empty",
    mounted: false, navigation: false,
  }

  pure def rootRequestPath(path: str): bool =
    path == "/" or path == "/?x" or path == "/nope"

  pure def capOf(path: str): int =
    if (path == "/healthz" or path == "/overview") 0
    else if (path == "/api/v1/auth/status") 65536
    else if (rootRequestPath(path)) 0
    else 2097152

  // token -1 is absent. A browser POST needs the live generation.
  pure def expected(state: State, input: Input): { status: int, code: str } =
    if (input.hostPort != state.port) { status: 403, code: "invalid_host" }
    else if (input.method != "GET" and (input.path == "/healthz" or input.path == "/overview"))
      { status: 405, code: "method_not_allowed" }
    else if (rootRequestPath(input.path) and input.method != "GET" and input.method != "HEAD")
      { status: 405, code: "method_not_allowed" }
    else if (input.announced > capOf(input.path)) { status: 413, code: "body_too_large" }
    else if (input.method == "POST" and input.token >= 0 and input.token != state.generation)
      { status: 403, code: "invalid_csrf" }
    else if (input.path == "/healthz") { status: 200, code: "health" }
    else if (input.path == "/overview")
      (if (state.inventory == "empty") { status: 200, code: "empty" } else { status: 503, code: "unavailable" })
    else if (input.path == "/api/v1/auth/status") { status: 503, code: "service_unavailable" }
    else if (input.path == "/api/v1/bootstrap" and input.method == "GET") { status: 200, code: "bootstrap" }
    else if (input.path == "/" and input.method == "GET" and input.mounted and input.navigation)
      { status: 200, code: "console_html" }
    else { status: 404, code: "not_found" }

  pure val initial: Pair = {
    s: {
      phase: "stopped", requested: 0, port: 0, generation: 1, record: 0,
      inventory: "empty", profile: "default", status: 0, code: "",
    },
    inp: noInput,
  }

  pure def bind(s: State, wanted: int, assigned: int, ok: bool): Transition = {
    enabled: s.phase == "stopped",
    inp: noInput.with("op", "bind").with("requested", wanted).with("assigned", assigned).with("ok", ok),
    s: s.with("phase", if (ok) "bound" else "stopped")
      .with("requested", wanted)
      .with("port", if (not(ok)) 0 else if (wanted == 0) assigned else wanted)
      .with("status", 0)
      .with("code", if (ok) "" else "bind_failed"),
  }

  pure def publish(s: State, ok: bool): Transition = {
    enabled: s.phase == "bound",
    inp: noInput.with("op", "publish").with("ok", ok),
    s: s.with("phase", if (ok) "published" else "stopped")
      .with("port", if (ok) s.port else 0)
      .with("record", if (ok) s.generation else s.record)
      .with("status", 0)
      .with("code", if (ok) "" else "publish_failed"),
  }

  pure def send(s: State, method: str, path: str, hostPort: int, token: int, announced: int): Transition = {
    val input = noInput.with("op", "request").with("method", method).with("path", path)
      .with("hostPort", hostPort).with("token", token).with("announced", announced)
    val reply = expected(s, input)
    {
      enabled: s.phase == "published" or s.phase == "replaced",
      inp: input,
      s: s.with("status", reply.status).with("code", reply.code),
    }
  }

  pure def send_root(s: State, method: str, path: str, hostPort: int, announced: int, mounted: bool, navigation: bool): Transition = {
    val input = noInput.with("op", "request").with("method", method).with("path", path)
      .with("hostPort", hostPort).with("announced", announced)
      .with("mounted", mounted).with("navigation", navigation)
    val reply = expected(s, input)
    {
      enabled: s.phase == "published" or s.phase == "replaced",
      inp: input,
      s: s.with("status", reply.status).with("code", reply.code),
    }
  }

  pure def stream(s: State, path: str, accumulated: int, incoming: int): Transition = {
    enabled: s.phase == "published",
    inp: noInput.with("op", "stream").with("path", path).with("accumulated", accumulated).with("announced", incoming),
    s: s.with("status", if (accumulated + incoming <= capOf(path)) 0 else 413)
      .with("code", if (accumulated + incoming <= capOf(path)) "" else "body_too_large"),
  }

  pure def stream_root(s: State, incoming: int): Transition = {
    val fits = incoming <= capOf("/")
    {
      enabled: s.phase == "published",
      inp: noInput.with("op", "stream").with("method", "GET").with("path", "/")
        .with("hostPort", s.port).with("announced", incoming),
      s: s.with("status", if (fits) 0 else 413)
        .with("code", if (fits) "" else "body_too_large"),
    }
  }

  pure def expire(s: State, elapsed: int): Transition = {
    enabled: s.phase == "published",
    inp: noInput.with("op", "expire").with("elapsed", elapsed),
    s: s.with("status", if (elapsed >= 15000) 408 else 0)
      .with("code", if (elapsed >= 15000) "read_timeout" else ""),
  }

  pure def change(s: State, found: str): Transition = {
    enabled: true,
    inp: noInput.with("op", "inventory").with("inventory", found),
    s: s.with("inventory", found).with("status", 0).with("code", ""),
  }

  pure def probe(s: State): Transition = {
    enabled: true,
    inp: noInput.with("op", "probe"),
    s: if (s.record == 0) s.with("status", 0).with("code", "no_state")
      else if (s.phase == "published" and s.record == s.generation) s.with("status", 200).with("code", "health")
      else s.with("status", 0).with("code", "refused"),
  }

  pure def replace(s: State): Transition = {
    enabled: s.phase == "published",
    inp: noInput.with("op", "replace"),
    s: s.with("phase", "replaced").with("record", successor).with("status", 0).with("code", ""),
  }

  pure def stop(s: State): Transition = {
    enabled: s.phase == "published" or s.phase == "replaced",
    inp: noInput.with("op", "stop"),
    s: s.with("phase", "stopping")
      .with("record", if (s.record == s.generation) 0 else s.record)
      .with("status", 0).with("code", ""),
  }

  pure def exit_host(s: State): Transition = {
    enabled: s.phase == "stopping",
    inp: noInput.with("op", "exit"),
    s: s.with("phase", "stopped").with("port", 0).with("generation", s.generation + 1)
      .with("status", 0).with("code", ""),
  }

  pure def safe(s: State, inp: Input): bool = all {
    s.phase == "stopped" or s.port > 0,
    s.status != 200 or s.code != "empty" or s.inventory == "empty",
    s.phase != "published" or s.record == s.generation,
    ((s.phase == "published" or s.phase == "replaced") and inp.op == "request" and rootRequestPath(inp.path))
      implies ((s.status == 200 and s.code == "console_html") ==
        (inp.path == "/" and inp.method == "GET" and inp.hostPort == s.port and inp.announced == 0
          and inp.mounted and inp.navigation)),
  }

  // END SOURCE EXPRESSIONS.

  pure def inv(s: State, inp: Input): bool = all {
    safe(s, inp),
    s.generation > 0,
    Set("empty", "present", "unreadable").contains(s.inventory),
    if (s.phase == "stopped") s.port == 0 else Set(4100, 8787).contains(s.port),
    if (s.phase == "published") s.record == s.generation
    else if (s.phase == "replaced") s.record == 99
    else Set("stopped", "bound", "stopping").contains(s.phase) and Set(0, 99).contains(s.record),
  }

  // Independent oracle. Explicit defaults make unwritten input fields part of
  // the comparison, even when neither the guard nor the reply reads them.
  pure def recorded(op: str): Input = {
    op: op, requested: 0, assigned: 0, ok: true, method: "GET", path: "/healthz",
    hostPort: 0, token: -1, announced: 0, accumulated: 0, elapsed: 0, inventory: "empty",
    mounted: false, navigation: false,
  }

  pure def answer(status: int, code: str): Reply = { status: status, code: code }

  pure def ordinaryReply(s: State, a: Operands): Reply = {
    val readOnly = Set("/healthz", "/overview").contains(a.path)
    val limit = if (a.path == "/api/v1/auth/status") 65536 else 2097152
    val authorized = a.method == "GET" or a.token == -1 or a.token == s.generation
    if (a.offset == 1) answer(403, "invalid_host")
    else if (readOnly) {
      if (a.method == "POST") answer(405, "method_not_allowed")
      else if (a.announced != 0) answer(413, "body_too_large")
      else if (a.path == "/healthz") answer(200, "health")
      else if (s.inventory == "empty") answer(200, "empty")
      else answer(503, "unavailable")
    } else {
      if (a.announced > limit) answer(413, "body_too_large")
      else if (not(authorized)) answer(403, "invalid_csrf")
      else if (a.path == "/api/v1/auth/status") answer(503, "service_unavailable")
      else if (a.path == "/api/v1/bootstrap" and a.method == "GET") answer(200, "bootstrap")
      else answer(404, "not_found")
    }
  }

  pure def rootReply(a: Operands): Reply =
    if (a.offset == 1) answer(403, "invalid_host")
    else if (a.method == "POST") answer(405, "method_not_allowed")
    else if (a.announced == 1) answer(413, "body_too_large")
    else if (a.method == "HEAD" or a.path != "/" or not(a.mounted) or not(a.navigation))
      answer(404, "not_found")
    else answer(200, "console_html")

  pure def withReply(s: State, reply: Reply): State =
    { ...s, status: reply.status, code: reply.code }

  pure def streamReply(tooLarge: bool): Reply =
    if (tooLarge) answer(413, "body_too_large") else answer(0, "")

  pure def agrees(r: Row): bool = {
    val s = r.before.s
    val a = r.args
    val out = r.actual.s
    val input = r.actual.inp
    val reset = { ...s, status: 0, code: "" }
    if (r.family == "bind") {
      val selected = if (a.wanted == 8787) a.wanted else a.assigned
      val attempt = { ...reset, requested: a.wanted }
      val i = recorded("bind")
      all {
        input == { ...i, requested: a.wanted, assigned: a.assigned, ok: a.ok },
        out == (if (a.ok) { ...attempt, phase: "bound", port: selected }
          else { ...attempt, phase: "stopped", port: 0, code: "bind_failed" }),
      }
    } else if (r.family == "publish") {
      val i = recorded("publish")
      all {
        input == { ...i, ok: a.ok },
        out == (if (a.ok) { ...reset, phase: "published", record: s.generation }
          else { ...reset, phase: "stopped", port: 0, code: "publish_failed" }),
      }
    } else if (r.family == "send") {
      val i = recorded("request")
      all {
        input == { ...i, method: a.method, path: a.path, hostPort: s.port + a.offset,
          token: a.token, announced: a.announced },
        out == withReply(s, ordinaryReply(s, a)),
      }
    } else if (r.family == "send_root") {
      val i = recorded("request")
      all {
        input == { ...i, method: a.method, path: a.path, hostPort: s.port + a.offset,
          token: a.token, announced: a.announced, mounted: a.mounted, navigation: a.navigation },
        out == withReply(s, rootReply(a)),
      }
    } else if (r.family == "stream") {
      val i = recorded("stream")
      all {
        input == { ...i, path: "/api/v1/auth/status", accumulated: a.accumulated, announced: a.incoming },
        a.path == "/api/v1/auth/status",
        out == withReply(s, streamReply(a.incoming > 65536 - a.accumulated)),
      }
    } else if (r.family == "stream_root") {
      val i = recorded("stream")
      all {
        input == { ...i, path: "/", hostPort: s.port, announced: a.incoming },
        out == withReply(s, streamReply(a.incoming == 1)),
      }
    } else if (r.family == "expire") {
      val i = recorded("expire")
      all {
        input == { ...i, elapsed: a.elapsed },
        out == (if (a.elapsed == 15000) { ...reset, status: 408, code: "read_timeout" } else reset),
      }
    } else if (r.family == "change") {
      val i = recorded("inventory")
      all {
        input == { ...i, inventory: a.found },
        out == { ...reset, inventory: a.found },
      }
    } else if (r.family == "probe") {
      val reply =
        if (s.record != 0 and s.phase == "published" and s.generation == s.record) answer(200, "health")
        else if (s.record != 0) answer(0, "refused")
        else answer(0, "no_state")
      input == recorded("probe") and out == withReply(s, reply)
    } else if (r.family == "replace") {
      input == recorded("replace") and out == { ...reset, phase: "replaced", record: 99 }
    } else if (r.family == "stop") {
      val retained = if (s.generation != s.record) s.record else 0
      input == recorded("stop") and out == { ...reset, phase: "stopping", record: retained }
    } else if (r.family == "exit_host") {
      input == recorded("exit")
        and out == { ...reset, phase: "stopped", port: 0, generation: 1 + s.generation }
    } else false
  }

  pure val noOperands: Operands = {
    wanted: 0, assigned: 0, ok: true, method: "GET", path: "", offset: 0, token: -1,
    announced: 0, accumulated: 0, incoming: 0, elapsed: 0, found: "empty",
    mounted: false, navigation: false,
  }

  pure def representative(phase: str, generation: int, record: int, inventory: str): Pair = {
    s: {
      phase: phase, requested: 0, port: if (phase == "stopped") 0 else 4100,
      generation: generation, record: record, inventory: inventory, profile: "default",
      status: 0, code: "",
    },
    inp: recorded("init"),
  }

  action init: bool = row' = {
    family: "init", before: initial, args: noOperands,
    actual: { enabled: true, s: initial.s, inp: initial.inp },
  }

  action selectRow(family: str, before: Pair, args: Operands, actual: Transition): bool = all {
    row.family == "init",
    row' = { family: family, before: before, args: args, actual: actual },
  }

  action stutter: bool = all { row.family != "init", row' = row }

  val preserved: bool = all {
    inv(row.before.s, row.before.inp),
    row.actual.enabled,
    inv(row.actual.s, row.actual.inp),
    if (row.family == "init") {
      val blank = representative("stopped", 1, 0, "empty")
      row.before == blank and row.actual.s == blank.s and row.actual.inp == blank.inp
        and row.args == noOperands
    } else agrees(row),
  }

  // BEGIN CHOICE RELATION.
  pure val generations = Set(1, 2, 3, 98, 99, 100)
  pure val inventories = Set("empty", "present", "unreadable")
  pure val phases = Set("stopped", "bound", "published", "replaced", "stopping")

  pure def recordsFor(phase: str, generation: int): Set[int] =
    if (phase == "published") Set(generation)
    else if (phase == "replaced") Set(99)
    else Set(0, 99)

  pure def lifecycle(phase: str, generation: int, record: int): Pair =
    representative(phase, generation, record, "empty")

  pure def ordinary(generation: int, inventory: str): Pair =
    representative("published", generation, generation, inventory)

  pure val root = representative("published", 1, 1, "empty")

  action takeBind(before: Pair, wanted: int, assigned: int, ok: bool): bool =
    selectRow("bind", before,
      { ...noOperands, wanted: wanted, assigned: assigned, ok: ok },
      bind(before.s, wanted, assigned, ok))

  action takePublish(before: Pair, ok: bool): bool =
    selectRow("publish", before,
      { ...noOperands, ok: ok },
      publish(before.s, ok))

  action takeSend(before: Pair, method: str, path: str, offset: int, token: int, announced: int): bool =
    selectRow("send", before,
      { ...noOperands, method: method, path: path, offset: offset, token: token, announced: announced },
      send(before.s, method, path, before.s.port + offset, token, announced))

  action takeSendRoot(before: Pair, method: str, path: str, offset: int, announced: int, mounted: bool, navigation: bool): bool =
    selectRow("send_root", before,
      { ...noOperands, method: method, path: path, offset: offset, token: -1,
        announced: announced, mounted: mounted, navigation: navigation },
      send_root(before.s, method, path, before.s.port + offset, announced, mounted, navigation))

  action takeStream(before: Pair, path: str, accumulated: int, incoming: int): bool =
    selectRow("stream", before,
      { ...noOperands, path: path, accumulated: accumulated, incoming: incoming },
      stream(before.s, path, accumulated, incoming))

  action takeStreamRoot(before: Pair, incoming: int): bool =
    selectRow("stream_root", before,
      { ...noOperands, incoming: incoming },
      stream_root(before.s, incoming))

  action takeExpire(before: Pair, elapsed: int): bool =
    selectRow("expire", before,
      { ...noOperands, elapsed: elapsed },
      expire(before.s, elapsed))

  action takeChange(before: Pair, found: str): bool =
    selectRow("change", before,
      { ...noOperands, found: found },
      change(before.s, found))

  action takeProbe(before: Pair): bool =
    selectRow("probe", before, noOperands, probe(before.s))

  action takeReplace(before: Pair): bool =
    selectRow("replace", before, noOperands, replace(before.s))

  action takeStop(before: Pair): bool =
    selectRow("stop", before, noOperands, stop(before.s))

  action takeExitHost(before: Pair): bool =
    selectRow("exit_host", before, noOperands, exit_host(before.s))

  // Lifecycle rows by phase (all six generations in each phase):
  // stopped   {0,99}: bind 48, change 36, probe 12.
  // bound     {0,99}: publish 24, change 36, probe 12.
  // published {g}:    stream 54, stream_root 12, expire 18, change 18,
  //                   probe 6, replace 6, stop 6.
  // replaced  {99}:   change 18, probe 6, stop 6.
  // stopping  {0,99}: change 36, probe 12, exit_host 12.
  // Total: 378 lifecycle rows.
  action sampleBind: bool = {
    nondet g = generations.oneOf()
    nondet record = Set(0, 99).oneOf()
    nondet wanted = Set(0, 8787).oneOf()
    nondet ok = Set(true, false).oneOf()
    takeBind(lifecycle("stopped", g, record), wanted, 4100, ok)
  }

  action samplePublish: bool = {
    nondet g = generations.oneOf()
    nondet record = Set(0, 99).oneOf()
    nondet ok = Set(true, false).oneOf()
    takePublish(lifecycle("bound", g, record), ok)
  }

  action sampleStream: bool = {
    nondet g = generations.oneOf()
    nondet accumulated = Set(0, 65535, 65536).oneOf()
    nondet incoming = Set(0, 1, 2).oneOf()
    takeStream(lifecycle("published", g, g), "/api/v1/auth/status", accumulated, incoming)
  }

  action sampleStreamRoot: bool = {
    nondet g = generations.oneOf()
    nondet incoming = Set(0, 1).oneOf()
    takeStreamRoot(lifecycle("published", g, g), incoming)
  }

  action sampleExpire: bool = {
    nondet g = generations.oneOf()
    nondet elapsed = Set(0, 14999, 15000).oneOf()
    takeExpire(lifecycle("published", g, g), elapsed)
  }

  action sampleChange: bool = {
    nondet phase = phases.oneOf()
    nondet g = generations.oneOf()
    nondet record = recordsFor(phase, g).oneOf()
    nondet found = inventories.oneOf()
    takeChange(lifecycle(phase, g, record), found)
  }

  action sampleProbe: bool = {
    nondet phase = phases.oneOf()
    nondet g = generations.oneOf()
    nondet record = recordsFor(phase, g).oneOf()
    takeProbe(lifecycle(phase, g, record))
  }

  action sampleReplace: bool = {
    nondet g = generations.oneOf()
    takeReplace(lifecycle("published", g, g))
  }

  action sampleStop: bool = {
    nondet phase = Set("published", "replaced").oneOf()
    nondet g = generations.oneOf()
    val record = if (phase == "published") g else 99
    takeStop(lifecycle(phase, g, record))
  }

  action sampleExitHost: bool = {
    nondet g = generations.oneOf()
    nondet record = Set(0, 99).oneOf()
    takeExitHost(lifecycle("stopping", g, record))
  }

  // 360 source tuples. Overview contributes 72 tuples for each of the two
  // extra inventories, giving (360 + 2 * 72) * 3 = 1512 rows.
  action sampleSend: bool = {
    nondet g = Set(1, 2, 3).oneOf()
    nondet method = Set("GET", "POST").oneOf()
    nondet path = Set("/healthz", "/overview", "/api/v1/bootstrap", "/api/v1/auth/status", "/api/v1/x").oneOf()
    nondet inventory = oneOf(if (path == "/overview") inventories else Set("empty"))
    nondet offset = Set(0, 1).oneOf()
    nondet token = Set(-1, 1, 2).oneOf()
    nondet announced = Set(0, 1, 65536, 65537, 2097152, 2097153).oneOf()
    takeSend(ordinary(g, inventory), method, path, offset, token, announced)
  }

  // 3 methods * 3 paths * 2 offsets * 2 sizes * 2 mounted * 2 navigation = 144.
  action sampleSendRoot: bool = {
    nondet method = Set("GET", "HEAD", "POST").oneOf()
    nondet path = Set("/", "/?x", "/nope").oneOf()
    nondet offset = Set(0, 1).oneOf()
    nondet announced = Set(0, 1).oneOf()
    nondet mounted = Set(false, true).oneOf()
    nondet navigation = Set(false, true).oneOf()
    takeSendRoot(root, method, path, offset, announced, mounted, navigation)
  }

  action step: bool =
    if (row.family == "init") any {
      sampleBind, samplePublish, sampleSend, sampleStream, sampleSendRoot, sampleStreamRoot,
      sampleExpire, sampleChange, sampleProbe, sampleReplace, sampleStop, sampleExitHost,
    } else stutter
  // END CHOICE RELATION.

  // Directed coverage uses the same row constructors as the full product.
  // A witnessed "never" claim must fail on its designated row.
  pure def replies(r: Row, status: int, code: str): bool =
    r.actual.s.status == status and r.actual.s.code == code

  pure def readOnlyPost(r: Row): bool =
    r.args.method == "POST" and Set("/healthz", "/overview").contains(r.args.path)

  pure def stalePost(r: Row): bool =
    r.args.method == "POST" and r.args.token != -1 and r.args.token != r.before.s.generation

  action witnessBindFailure: bool = any {
    takeBind(lifecycle("stopped", 99, 99), 8787, 4100, false), stutter,
  }
  val neverBindFailure: bool = not(
    row.family == "bind" and replies(row, 0, "bind_failed")
    and row.actual.s.port == 0 and row.actual.s.record == 99
  )
  run bindFailure_run = init.then(witnessBindFailure).expect(preserved and not(neverBindFailure))

  action witnessPublishRollback: bool = any {
    takePublish(lifecycle("bound", 99, 99), false), stutter,
  }
  val neverPublishRollback: bool = not(
    row.family == "publish" and replies(row, 0, "publish_failed")
    and row.actual.s.phase == "stopped" and row.actual.s.record == 99
  )
  run publishRollback_run = init.then(witnessPublishRollback).expect(preserved and not(neverPublishRollback))

  action witnessSendHostPriority: bool = any {
    takeSend(ordinary(1, "present"), "POST", "/overview", 1, 2, 1), stutter,
  }
  val neverSendHostPriority: bool = not(
    row.family == "send" and row.args.offset == 1 and readOnlyPost(row)
    and row.args.announced > 0 and stalePost(row) and replies(row, 403, "invalid_host")
  )
  run sendHostPriority_run = init.then(witnessSendHostPriority).expect(preserved and not(neverSendHostPriority))

  action witnessSendMethodPriority: bool = any {
    takeSend(ordinary(1, "present"), "POST", "/overview", 0, 2, 1), stutter,
  }
  val neverSendMethodPriority: bool = not(
    row.family == "send" and row.args.offset == 0 and readOnlyPost(row)
    and row.args.announced > 0 and stalePost(row) and replies(row, 405, "method_not_allowed")
  )
  run sendMethodPriority_run = init.then(witnessSendMethodPriority).expect(preserved and not(neverSendMethodPriority))

  action witnessSendSizePriority: bool = any {
    takeSend(ordinary(1, "empty"), "POST", "/api/v1/auth/status", 0, 2, 65537), stutter,
  }
  val neverSendSizePriority: bool = not(
    row.family == "send" and row.args.offset == 0 and not(readOnlyPost(row))
    and stalePost(row) and replies(row, 413, "body_too_large")
  )
  run sendSizePriority_run = init.then(witnessSendSizePriority).expect(preserved and not(neverSendSizePriority))

  action witnessSendCsrfPriority: bool = any {
    takeSend(ordinary(1, "empty"), "POST", "/api/v1/auth/status", 0, 2, 65536), stutter,
  }
  val neverSendCsrfPriority: bool = not(
    row.family == "send" and row.args.offset == 0 and row.args.path == "/api/v1/auth/status"
    and row.args.announced <= 65536 and stalePost(row) and replies(row, 403, "invalid_csrf")
  )
  run sendCsrfPriority_run = init.then(witnessSendCsrfPriority).expect(preserved and not(neverSendCsrfPriority))

  action witnessRootHostPriority: bool = any {
    takeSendRoot(root, "POST", "/", 1, 1, true, true), stutter,
  }
  val neverRootHostPriority: bool = not(
    row.family == "send_root" and row.args.offset == 1 and row.args.method == "POST"
    and row.args.announced == 1 and replies(row, 403, "invalid_host")
  )
  run rootHostPriority_run = init.then(witnessRootHostPriority).expect(preserved and not(neverRootHostPriority))

  action witnessRootMethodPriority: bool = any {
    takeSendRoot(root, "POST", "/", 0, 1, true, true), stutter,
  }
  val neverRootMethodPriority: bool = not(
    row.family == "send_root" and row.args.offset == 0 and row.args.method == "POST"
    and row.args.announced == 1 and replies(row, 405, "method_not_allowed")
  )
  run rootMethodPriority_run = init.then(witnessRootMethodPriority).expect(preserved and not(neverRootMethodPriority))

  action witnessRootSizePriority: bool = any {
    takeSendRoot(root, "GET", "/", 0, 1, true, true), stutter,
  }
  val neverRootSizePriority: bool = not(
    row.family == "send_root" and row.args.offset == 0 and row.args.method == "GET"
    and row.args.path == "/" and row.args.announced == 1 and row.args.mounted
    and row.args.navigation and replies(row, 413, "body_too_large")
  )
  run rootSizePriority_run = init.then(witnessRootSizePriority).expect(preserved and not(neverRootSizePriority))

  action witnessRootAccepted: bool = any {
    takeSendRoot(root, "GET", "/", 0, 0, true, true), stutter,
  }
  val neverRootAccepted: bool = not(
    row.family == "send_root" and replies(row, 200, "console_html")
  )
  run rootAccepted_run = init.then(witnessRootAccepted).expect(preserved and not(neverRootAccepted))

  action witnessStreamFit: bool = any {
    takeStream(lifecycle("published", 2, 2), "/api/v1/auth/status", 65535, 1), stutter,
  }
  val neverStreamFit: bool = not(
    row.family == "stream" and row.args.accumulated + row.args.incoming == 65536
    and replies(row, 0, "")
  )
  run streamFit_run = init.then(witnessStreamFit).expect(preserved and not(neverStreamFit))

  action witnessStreamRootExcess: bool = any {
    takeStreamRoot(lifecycle("published", 3, 3), 1), stutter,
  }
  val neverStreamRootExcess: bool = not(
    row.family == "stream_root" and replies(row, 413, "body_too_large")
  )
  run streamRootExcess_run = init.then(witnessStreamRootExcess).expect(preserved and not(neverStreamRootExcess))

  action witnessExpiryBoundary: bool = any {
    takeExpire(lifecycle("published", 98, 98), 15000), stutter,
  }
  val neverExpiryBoundary: bool = not(
    row.family == "expire" and row.args.elapsed == 15000 and replies(row, 408, "read_timeout")
  )
  run expiryBoundary_run = init.then(witnessExpiryBoundary).expect(preserved and not(neverExpiryBoundary))

  action witnessInventoryChange: bool = any {
    takeChange(lifecycle("stopping", 100, 99), "unreadable"), stutter,
  }
  val neverInventoryChange: bool = not(
    row.family == "change" and row.actual.s.inventory == "unreadable" and replies(row, 0, "")
  )
  run inventoryChange_run = init.then(witnessInventoryChange).expect(preserved and not(neverInventoryChange))

  action witnessProbeCollision: bool = any {
    takeProbe(lifecycle("stopped", 99, 99)), stutter,
  }
  val neverProbeCollision: bool = not(
    row.family == "probe" and row.before.s.phase == "stopped" and row.before.s.record == 99
    and row.before.s.generation == 99 and replies(row, 0, "refused")
  )
  run probeCollision_run = init.then(witnessProbeCollision).expect(preserved and not(neverProbeCollision))

  action witnessReplaceCollision: bool = any {
    takeReplace(lifecycle("published", 99, 99)), stutter,
  }
  val neverReplaceCollision: bool = not(
    row.family == "replace" and row.before.s.generation == 99
    and row.actual.s.phase == "replaced" and row.actual.s.record == 99
  )
  run replaceCollision_run = init.then(witnessReplaceCollision).expect(preserved and not(neverReplaceCollision))

  action witnessStopCollision: bool = any {
    takeStop(lifecycle("replaced", 99, 99)), stutter,
  }
  val neverStopCollision: bool = not(
    row.family == "stop" and row.before.s.phase == "replaced"
    and row.before.s.generation == 99 and row.actual.s.record == 0
  )
  run stopCollision_run = init.then(witnessStopCollision).expect(preserved and not(neverStopCollision))

  action witnessStopBeforeCollision: bool = any {
    takeStop(lifecycle("replaced", 98, 99)), stutter,
  }
  val neverStopBeforeCollision: bool = not(
    row.family == "stop" and row.before.s.phase == "replaced"
    and row.before.s.generation == 98 and row.actual.s.record == 99
  )
  run stopBeforeCollision_run = init.then(witnessStopBeforeCollision).expect(preserved and not(neverStopBeforeCollision))

  action witnessStopAfterCollision: bool = any {
    takeStop(lifecycle("replaced", 100, 99)), stutter,
  }
  val neverStopAfterCollision: bool = not(
    row.family == "stop" and row.before.s.phase == "replaced"
    and row.before.s.generation == 100 and row.actual.s.record == 99
  )
  run stopAfterCollision_run = init.then(witnessStopAfterCollision).expect(preserved and not(neverStopAfterCollision))

  action witnessStopGenerationOne: bool = any {
    takeStop(lifecycle("replaced", 1, 99)), stutter,
  }
  val neverStopGenerationOne: bool = not(
    row.family == "stop" and row.before.s.phase == "replaced"
    and row.before.s.generation == 1 and row.actual.s.record == 99
  )
  run stopGenerationOne_run = init.then(witnessStopGenerationOne).expect(preserved and not(neverStopGenerationOne))

  action witnessExitIntoCollision: bool = any {
    takeExitHost(lifecycle("stopping", 98, 99)), stutter,
  }
  val neverExitIntoCollision: bool = not(
    row.family == "exit_host" and row.before.s.generation == 98
    and row.actual.s.phase == "stopped" and row.actual.s.generation == 99 and row.actual.s.record == 99
  )
  run exitIntoCollision_run = init.then(witnessExitIntoCollision).expect(preserved and not(neverExitIntoCollision))

  action witnessExitAfterClear: bool = any {
    takeExitHost(lifecycle("stopping", 99, 0)), stutter,
  }
  val neverExitAfterClear: bool = not(
    row.family == "exit_host" and row.before.s.generation == 99
    and row.actual.s.generation == 100 and row.actual.s.record == 0
  )
  run exitAfterClear_run = init.then(witnessExitAfterClear).expect(preserved and not(neverExitAfterClear))

  action witnessExitAboveRepresentatives: bool = any {
    takeExitHost(lifecycle("stopping", 100, 99)), stutter,
  }
  val neverExitAboveRepresentatives: bool = not(
    row.family == "exit_host" and row.before.s.generation == 100
    and row.actual.s.generation == 101 and row.actual.s.record == 99
  )
  run exitAboveRepresentatives_run = init.then(witnessExitAboveRepresentatives).expect(preserved and not(neverExitAboveRepresentatives))

  run sentinel_run = init.expect(preserved and row.family == "init")
  run selectedRowStutters_run = init.then(witnessRootAccepted).then(step).then(step)
    .expect(preserved and not(neverRootAccepted))

  run bindAssigned_run = init.then(takeBind(lifecycle("stopped", 1, 0), 0, 4100, true))
    .expect(preserved and row.actual.s.port == 4100)
  run bindRequested_run = init.then(takeBind(lifecycle("stopped", 2, 0), 8787, 4100, true))
    .expect(preserved and row.actual.s.port == 8787)
  run publishWritesGeneration_run = init.then(takePublish(lifecycle("bound", 2, 99), true))
    .expect(preserved and row.actual.s.record == 2)
  run streamOverflow_run = init.then(takeStream(lifecycle("published", 2, 2), "/api/v1/auth/status", 65536, 1))
    .expect(preserved and replies(row, 413, "body_too_large"))
  run streamRootFit_run = init.then(takeStreamRoot(lifecycle("published", 2, 2), 0))
    .expect(preserved and replies(row, 0, ""))
  run beforeExpiry_run = init.then(takeExpire(lifecycle("published", 2, 2), 14999))
    .expect(preserved and replies(row, 0, ""))
  run probeWithoutState_run = init.then(takeProbe(lifecycle("bound", 99, 0)))
    .expect(preserved and replies(row, 0, "no_state"))
  run probePublished_run = init.then(takeProbe(lifecycle("published", 99, 99)))
    .expect(preserved and replies(row, 200, "health"))
  run probeReplacedCollision_run = init.then(takeProbe(lifecycle("replaced", 99, 99)))
    .expect(preserved and replies(row, 0, "refused"))
  run stopPublished_run = init.then(takeStop(lifecycle("published", 2, 2)))
    .expect(preserved and row.actual.s.record == 0)
  run ordinaryNextGeneration_run = init.then(takeExitHost(lifecycle("stopping", 2, 0)))
    .expect(preserved and row.actual.s.generation == 3)
  run successorPreservationExit_run = init.then(takeExitHost(lifecycle("stopping", 1, 99)))
    .expect(preserved and row.actual.s.generation == 2 and row.actual.s.record == 99)

  run overviewEmpty_run = init.then(takeSend(ordinary(3, "empty"), "GET", "/overview", 0, -1, 0))
    .expect(preserved and replies(row, 200, "empty"))
  run overviewPresent_run = init.then(takeSend(ordinary(3, "present"), "GET", "/overview", 0, -1, 0))
    .expect(preserved and replies(row, 503, "unavailable"))
  run overviewUnreadable_run = init.then(takeSend(ordinary(3, "unreadable"), "GET", "/overview", 0, -1, 0))
    .expect(preserved and replies(row, 503, "unavailable"))
  run absentToken_run = init.then(takeSend(ordinary(3, "empty"), "POST", "/api/v1/x", 0, -1, 2097152))
    .expect(preserved and replies(row, 404, "not_found"))
  run matchingToken_run = init.then(takeSend(ordinary(2, "empty"), "POST", "/api/v1/auth/status", 0, 2, 65536))
    .expect(preserved and replies(row, 503, "service_unavailable"))

  run rootHostBeforeSelection_run = init.then(takeSendRoot(root, "GET", "/", 1, 0, true, true))
    .expect(preserved and replies(row, 403, "invalid_host"))
  run rootNoMount_run = init.then(takeSendRoot(root, "GET", "/", 0, 0, false, true))
    .expect(preserved and replies(row, 404, "not_found"))
  run rootNoNavigation_run = init.then(takeSendRoot(root, "GET", "/", 0, 0, true, false))
    .expect(preserved and replies(row, 404, "not_found"))
  run rootHead_run = init.then(takeSendRoot(root, "HEAD", "/", 0, 0, true, true))
    .expect(preserved and replies(row, 404, "not_found"))
  run rootQuery_run = init.then(takeSendRoot(root, "GET", "/?x", 0, 0, true, true))
    .expect(preserved and replies(row, 404, "not_found"))
  run rootUnknown_run = init.then(takeSendRoot(root, "GET", "/nope", 0, 0, true, true))
    .expect(preserved and replies(row, 404, "not_found"))
}
