// One GraphQL attempt of the local web host or of its probe. The expected state
// is stated here independently of production. tests/graphql_web_host/replay
// decodes `inp` and compares every field of `s`.
module graphql {
  type State = {
    phase: str,
    refusal: str,
    sent: bool,
    dispatched: bool,
    reads: int,
    success: bool,
  }

  type Input = {
    op: str,
    target: str,
    origin: str,
    bearer: str,
    announced: int,
    engine: int,
    bytes: int,
    complete: bool,
    live: bool,
    granted: bool,
    record: str,
    reply: str,
  }

  var s: State
  var inp: Input
  var cap: int
  var received: int

  // The route limit. The engine limit of a case may be smaller.
  pure val routeCap = 5242880
  pure val engineCap = 1048576

  pure val untouched: State = {
    phase: "start", refusal: "none", sent: false, dispatched: false, reads: 0, success: false,
  }
  pure val noInput: Input = {
    op: "init", target: "/graphql", origin: "none", bearer: "own", announced: 0, engine: engineCap,
    bytes: 0, complete: true, live: true, granted: true, record: "loopback", reply: "exact",
  }

  pure def capOf(engine: int): int = if (engine < routeCap) engine else routeCap

  pure def refused(state: State, why: str): State =
    state.with("phase", "refused").with("refusal", why)

  pure def headReason(input: Input): str =
    if (input.origin == "foreign") "invalid_origin"
    else if (input.target != "/graphql") "invalid_path"
    else if (input.bearer != "own") "invalid_bearer"
    else if (input.announced > capOf(input.engine)) "too_large"
    else "none"

  action init: bool = all {
    s' = untouched,
    inp' = noInput,
    cap' = 0,
    received' = 0,
  }

  action admitHead(target: str, origin: str, bearer: str, announced: int, engine: int): bool =
    val input = noInput.with("op", "head").with("target", target).with("origin", origin)
      .with("bearer", bearer).with("announced", announced).with("engine", engine)
    all {
      s.phase == "start",
      inp' = input,
      s' = if (headReason(input) == "none") s.with("phase", "receiving") else refused(s, headReason(input)),
      cap' = capOf(engine),
      received' = received,
    }

  action takeBody(bytes: int): bool = all {
    inp' = noInput.with("op", "body").with("bytes", bytes),
    s' = if (s.phase != "receiving") s
      else if (received + bytes > cap) refused(s, "too_large")
      else s,
    received' = if (s.phase == "receiving" and received + bytes <= cap) received + bytes else received,
    cap' = cap,
  }

  action enterEngine(complete: bool, live: bool): bool = all {
    inp' = noInput.with("op", "dispatch").with("complete", complete).with("live", live),
    s' = if (s.phase != "receiving") s
      else if (not(complete)) refused(s, "incomplete")
      else if (not(live)) refused(s, "stale")
      else s.with("phase", "dispatched").with("dispatched", true),
    received' = received,
    cap' = cap,
  }

  action storeRead(granted: bool): bool = all {
    inp' = noInput.with("op", "read").with("granted", granted),
    s' = if (s.phase == "dispatched" and granted and s.reads == 0) s.with("reads", 1) else s,
    received' = received,
    cap' = cap,
  }

  action probeSend(record: str): bool = all {
    s.phase == "start",
    inp' = noInput.with("op", "send").with("record", record),
    s' = if (record == "loopback") s.with("phase", "sending").with("sent", true)
      else refused(s, "unsafe_target"),
    received' = received,
    cap' = cap,
  }

  action probeReply(reply: str): bool = all {
    inp' = noInput.with("op", "reply").with("reply", reply),
    s' = if (s.phase != "sending") s
      else if (reply == "exact") s.with("phase", "succeeded").with("success", true)
      else refused(s, "bad_reply"),
    received' = received,
    cap' = cap,
  }

  action plainHead(announced: int): bool = admitHead("/graphql", "none", "own", announced, engineCap)

  action step: bool = any {
    nondet target = Set("/graphql", "/graphql?x=1", "/%67raphql").oneOf()
    nondet origin = Set("none", "own", "foreign").oneOf()
    nondet bearer = Set("own", "wrong", "stale", "none").oneOf()
    nondet announced = Set(0, 80, engineCap, engineCap + 1).oneOf()
    admitHead(target, origin, bearer, announced, engineCap),
    nondet bytes = Set(0, 1, 80, engineCap).oneOf()
    takeBody(bytes),
    nondet complete = Set(true, false).oneOf()
    nondet live = Set(true, false).oneOf()
    enterEngine(complete, live),
    nondet granted = Set(true, false).oneOf()
    storeRead(granted),
    nondet record = Set("loopback", "remote").oneOf()
    probeSend(record),
    nondet reply = Set("exact", "wrongPort", "errors", "surplus").oneOf()
    probeReply(reply),
  }

  val safe: bool = all {
    s.reads <= 1,
    s.reads == 0 or (s.dispatched and s.phase == "dispatched"),
    s.phase != "dispatched" or s.dispatched,
    s.phase != "succeeded" or (s.sent and s.success),
    s.success == (s.phase == "succeeded"),
    received <= capOf(engineCap),
    s.phase == "refused" or s.refusal == "none",
  }

  run granted_run = init.then(plainHead(80)).then(takeBody(80)).then(enterEngine(true, true))
    .then(storeRead(true)).then(storeRead(true)).then(enterEngine(true, true))
    .expect(s.reads == 1 and s.phase == "dispatched")

  run ungranted_run = init.then(plainHead(80)).then(takeBody(80)).then(enterEngine(true, true))
    .then(storeRead(false))
    .expect(s.reads == 0)

  run capEqual_run = init.then(plainHead(engineCap)).then(takeBody(engineCap)).then(enterEngine(true, true))
    .expect(s.phase == "dispatched")

  run capOver_run = init.then(plainHead(engineCap + 1)).then(takeBody(1)).then(enterEngine(true, true))
    .expect(s.refusal == "too_large" and not(s.dispatched))

  run fragmentOver_run = init.then(plainHead(0)).then(takeBody(engineCap)).then(takeBody(1))
    .then(enterEngine(true, true))
    .expect(s.refusal == "too_large")

  run badOrigin_run = init.then(admitHead("/graphql", "foreign", "own", 80, engineCap))
    .then(enterEngine(true, true))
    .expect(s.refusal == "invalid_origin")

  run escapedTarget_run = init.then(admitHead("/%67raphql", "none", "own", 80, engineCap))
    .expect(s.refusal == "invalid_path")

  run wrongBearer_run = init.then(admitHead("/graphql", "own", "wrong", 80, engineCap))
    .then(enterEngine(true, true)).then(storeRead(true))
    .expect(s.refusal == "invalid_bearer" and s.reads == 0)

  run staleToken_run = init.then(admitHead("/graphql", "none", "stale", 80, engineCap))
    .then(enterEngine(true, true))
    .expect(s.refusal == "invalid_bearer")

  run replaced_run = init.then(plainHead(80)).then(takeBody(80)).then(enterEngine(true, false))
    .then(enterEngine(true, true)).then(storeRead(true))
    .expect(s.refusal == "stale" and s.reads == 0)

  run incomplete_run = init.then(plainHead(80)).then(takeBody(1)).then(enterEngine(false, true))
    .expect(s.refusal == "incomplete")

  run probe_run = init.then(probeSend("loopback")).then(probeReply("exact"))
    .expect(s.success)

  run remoteRecord_run = init.then(probeSend("remote")).then(probeReply("exact"))
    .expect(s.refusal == "unsafe_target" and not(s.sent))

  run wrongReply_run = init.then(probeSend("loopback")).then(probeReply("wrongPort"))
    .then(probeReply("exact"))
    .expect(s.refusal == "bad_reply" and not(s.success))
}
