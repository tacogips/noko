// Lifecycle and observable responses of the loopback web host.
// The expected status and code here are stated independently of production.
// odin/localweb/replay decodes `inp` and compares every field of `s`.
module web {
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

  var s: State
  var inp: Input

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

  action init: bool = all {
    s' = {
      phase: "stopped", requested: 0, port: 0, generation: 1, record: 0,
      inventory: "empty", profile: "default", status: 0, code: "",
    },
    inp' = noInput,
  }

  action bind(wanted: int, assigned: int, ok: bool): bool = all {
    s.phase == "stopped",
    inp' = noInput.with("op", "bind").with("requested", wanted).with("assigned", assigned).with("ok", ok),
    s' = s.with("phase", if (ok) "bound" else "stopped")
      .with("requested", wanted)
      .with("port", if (not(ok)) 0 else if (wanted == 0) assigned else wanted)
      .with("status", 0)
      .with("code", if (ok) "" else "bind_failed"),
  }

  action publish(ok: bool): bool = all {
    s.phase == "bound",
    inp' = noInput.with("op", "publish").with("ok", ok),
    s' = s.with("phase", if (ok) "published" else "stopped")
      .with("port", if (ok) s.port else 0)
      .with("record", if (ok) s.generation else s.record)
      .with("status", 0)
      .with("code", if (ok) "" else "publish_failed"),
  }

  action send(method: str, path: str, hostPort: int, token: int, announced: int): bool = all {
    s.phase == "published" or s.phase == "replaced",
    val input = noInput.with("op", "request").with("method", method).with("path", path)
      .with("hostPort", hostPort).with("token", token).with("announced", announced)
    val reply = expected(s, input)
    all {
      inp' = input,
      s' = s.with("status", reply.status).with("code", reply.code),
    },
  }

  // Navigation stands for the canonical three Fetch Metadata headers and absent Origin.
  action send_root(method: str, path: str, hostPort: int, announced: int, mounted: bool, navigation: bool): bool = all {
    s.phase == "published" or s.phase == "replaced",
    val input = noInput.with("op", "request").with("method", method).with("path", path)
      .with("hostPort", hostPort).with("announced", announced)
      .with("mounted", mounted).with("navigation", navigation)
    val reply = expected(s, input)
    all {
      inp' = input,
      s' = s.with("status", reply.status).with("code", reply.code),
    },
  }

  action stream(path: str, accumulated: int, incoming: int): bool = all {
    s.phase == "published",
    inp' = noInput.with("op", "stream").with("path", path).with("accumulated", accumulated).with("announced", incoming),
    s' = s.with("status", if (accumulated + incoming <= capOf(path)) 0 else 413)
      .with("code", if (accumulated + incoming <= capOf(path)) "" else "body_too_large"),
  }

  action stream_root(incoming: int): bool = all {
    s.phase == "published",
    val fits = incoming <= capOf("/")
    all {
      inp' = noInput.with("op", "stream").with("method", "GET").with("path", "/")
        .with("hostPort", s.port).with("announced", incoming),
      s' = s.with("status", if (fits) 0 else 413)
        .with("code", if (fits) "" else "body_too_large"),
    },
  }

  action expire(elapsed: int): bool = all {
    s.phase == "published",
    inp' = noInput.with("op", "expire").with("elapsed", elapsed),
    s' = s.with("status", if (elapsed >= 15000) 408 else 0)
      .with("code", if (elapsed >= 15000) "read_timeout" else ""),
  }

  action change(found: str): bool = all {
    inp' = noInput.with("op", "inventory").with("inventory", found),
    s' = s.with("inventory", found).with("status", 0).with("code", ""),
  }

  action probe: bool = all {
    inp' = noInput.with("op", "probe"),
    s' = if (s.record == 0) s.with("status", 0).with("code", "no_state")
      else if (s.phase == "published" and s.record == s.generation) s.with("status", 200).with("code", "health")
      else s.with("status", 0).with("code", "refused"),
  }

  action replace: bool = all {
    s.phase == "published",
    inp' = noInput.with("op", "replace"),
    s' = s.with("phase", "replaced").with("record", successor).with("status", 0).with("code", ""),
  }

  action stop: bool = all {
    s.phase == "published" or s.phase == "replaced",
    inp' = noInput.with("op", "stop"),
    s' = s.with("phase", "stopping")
      .with("record", if (s.record == s.generation) 0 else s.record)
      .with("status", 0).with("code", ""),
  }

  action exit_host: bool = all {
    s.phase == "stopping",
    inp' = noInput.with("op", "exit"),
    s' = s.with("phase", "stopped").with("port", 0).with("generation", s.generation + 1)
      .with("status", 0).with("code", ""),
  }

  action step: bool = any {
    nondet wanted = Set(0, 8787).oneOf()
    nondet ok = Set(true, false).oneOf()
    bind(wanted, 4100, ok),
    nondet ok = Set(true, false).oneOf()
    publish(ok),
    nondet method = Set("GET", "POST").oneOf()
    nondet path = Set("/healthz", "/overview", "/api/v1/bootstrap", "/api/v1/auth/status", "/api/v1/x").oneOf()
    nondet offset = Set(0, 1).oneOf()
    nondet token = Set(-1, 1, 2).oneOf()
    nondet announced = Set(0, 1, 65536, 65537, 2097152, 2097153).oneOf()
    send(method, path, s.port + offset, token, announced),
    nondet accumulated = Set(0, 65535, 65536).oneOf()
    nondet incoming = Set(0, 1, 2).oneOf()
    stream("/api/v1/auth/status", accumulated, incoming),
    nondet method = Set("GET", "HEAD", "POST").oneOf()
    nondet path = Set("/", "/?x", "/nope").oneOf()
    nondet offset = Set(0, 1).oneOf()
    nondet announced = Set(0, 1).oneOf()
    nondet mounted = Set(false, true).oneOf()
    nondet navigation = Set(false, true).oneOf()
    send_root(method, path, s.port + offset, announced, mounted, navigation),
    nondet incoming = Set(0, 1).oneOf()
    stream_root(incoming),
    nondet elapsed = Set(0, 14999, 15000).oneOf()
    expire(elapsed),
    nondet found = Set("empty", "present", "unreadable").oneOf()
    change(found),
    probe,
    replace,
    stop,
    exit_host,
  }

  val safe: bool = all {
    s.phase == "stopped" or s.port > 0,
    s.status != 200 or s.code != "empty" or s.inventory == "empty",
    s.phase != "published" or s.record == s.generation,
    ((s.phase == "published" or s.phase == "replaced") and inp.op == "request" and rootRequestPath(inp.path))
      implies ((s.status == 200 and s.code == "console_html") ==
        (inp.path == "/" and inp.method == "GET" and inp.hostPort == s.port and inp.announced == 0
          and inp.mounted and inp.navigation)),
  }

  action up: bool = bind(0, 4100, true).then(publish(true))

  run bindFailure_run = init.then(bind(8787, 0, false)).then(probe)
    .expect(s.phase == "stopped" and s.code == "no_state")

  run publicationRollback_run = init.then(bind(0, 4100, true)).then(publish(false)).then(probe)
    .expect(s.record == 0 and s.phase == "stopped")

  run repeatedReads_run = init.then(bind(8787, 0, true)).then(publish(true))
    .then(send("GET", "/healthz", 8787, -1, 0))
    .then(send("GET", "/healthz", 8787, -1, 0))
    .then(send("GET", "/api/v1/bootstrap", 8787, -1, 0))
    .then(send("POST", "/api/v1/bootstrap", 8787, -1, 0))
    .then(send("GET", "/api/v1/auth/status", 8787, -1, 65536))
    .then(send("POST", "/healthz", 8787, -1, 0))
    .then(probe)
    .expect(s.code == "health")

  run inventoryChange_run = init.then(bind(0, 4100, true)).then(publish(true))
    .then(send("GET", "/overview", 4100, -1, 0))
    .then(change("present"))
    .then(send("GET", "/overview", 4100, -1, 0))
    .then(change("unreadable"))
    .then(send("GET", "/overview", 4100, -1, 0))
    .then(change("empty"))
    .then(send("GET", "/overview", 4100, -1, 0))
    .expect(s.status == 200)

  run badAuthority_run = init.then(bind(0, 4100, true)).then(publish(true))
    .then(send("GET", "/healthz", 4101, -1, 0))
    .expect(s.status == 403)

  run oversizedInput_run = init.then(bind(0, 4100, true)).then(publish(true))
    .then(send("POST", "/api/v1/x", 4100, -1, 2097152))
    .then(send("POST", "/api/v1/x", 4100, -1, 2097153))
    .then(send("GET", "/healthz", 4100, -1, 1))
    .then(stream("/api/v1/auth/status", 65535, 1))
    .then(stream("/api/v1/auth/status", 65536, 1))
    .expect(s.status == 413)

  run expiry_run = init.then(bind(0, 4100, true)).then(publish(true))
    .then(expire(14999)).then(expire(15000))
    .expect(s.status == 408)

  run staleCsrf_run = init.then(bind(0, 4100, true)).then(publish(true))
    .then(send("POST", "/api/v1/x", 4100, 1, 0))
    .then(stop).then(exit_host).then(up)
    .then(send("POST", "/api/v1/x", 4100, 1, 0))
    .expect(s.code == "invalid_csrf")

  run refusedProbe_run = init.then(bind(0, 4100, true)).then(publish(true))
    .then(replace).then(probe)
    .expect(s.code == "refused")

  run successorPreservation_run = init.then(bind(0, 4100, true)).then(publish(true))
    .then(replace).then(stop).then(exit_host).then(probe)
    .expect(s.record == successor)

  run consoleEntry_run = init.then(up)
    .then(send_root("GET", "/", 4100, 0, true, false))
    .expect(s.status == 404 and s.code == "not_found")
    .then(send_root("GET", "/", 4100, 0, true, true))
    .expect(s.status == 200 and s.code == "console_html")
    .then(send_root("GET", "/?x", 4100, 0, true, true))
    .expect(s.status == 404 and s.code == "not_found")
    .then(send_root("GET", "/nope", 4100, 0, true, true))
    .expect(s.status == 404 and s.code == "not_found")

  run consoleRefusal_run = init.then(up)
    .then(send_root("GET", "/", 4100, 0, false, true))
    .expect(s.status == 404 and s.code == "not_found")
    .then(send_root("GET", "/", 4101, 0, true, true))
    .expect(s.status == 403 and s.code == "invalid_host")
    .then(send_root("HEAD", "/", 4100, 0, true, true))
    .expect(s.status == 404 and s.code == "not_found")
    .then(send_root("POST", "/", 4100, 0, true, true))
    .expect(s.status == 405 and s.code == "method_not_allowed")
    .then(send_root("GET", "/", 4100, 1, true, true))
    .expect(s.status == 413 and s.code == "body_too_large")
    .then(stream_root(1))
    .expect(s.status == 413 and s.code == "body_too_large")

  run consoleRestart_run = init.then(up)
    .then(stop).then(exit_host)
    .then(bind(0, 4101, true)).then(publish(true))
    .then(send_root("GET", "/", 4100, 0, true, true))
    .expect(s.status == 403 and s.code == "invalid_host")
    .then(send_root("GET", "/", 4101, 0, true, true))
    .expect(s.status == 200 and s.code == "console_html")
}
