// Invariant: each connection accounts for every delivered byte as a completed
// line, pending bytes, or bytes discarded on stop. Emitted lines have one
// connection owner. Terminal cancellation blocks every later dial and emit.
// A durable saved start fences dispatch across interruption and resume.
module x_stream_frames {
  type Input = { op: str, fixture: str, chunk: List[int], events: int, duration: int }
  type Piece = { token: int, conn: int }
  type State = {
    route: str, mode: str, phase: str, reason: str, starts: int, dials: int,
    opened: bool, failures: int, delay: int, events: int, duration: int,
    count: int, frames: List[int], tail: List[Piece], received: int, lines: int,
    discarded: int, chunks: int, connectionBalanced: bool, oneConnection: bool, claimed: bool,
    sink: str, stoppedDials: int, stoppedCount: int
  }
  pure val emptyChunk: List[int] = List()
  pure val emptyTail: List[Piece] = List()
  pure val initialInput: Input = { op: "init", fixture: "", chunk: emptyChunk, events: 0, duration: 0 }
  pure val initial: State = {
    route: "", mode: "", phase: "idle", reason: "none", starts: 0, dials: 0,
    opened: false, failures: 0, delay: 0, events: 0, duration: 0,
    count: 0, frames: List(), tail: emptyTail, received: 0, lines: 0,
    discarded: 0, chunks: 0, connectionBalanced: true, oneConnection: true, claimed: false,
    sink: "", stoppedDials: 0, stoppedCount: 0
  }
  var input: Input
  var s: State

  action init = all { input' = initialInput, s' = initial }

  // Wire symbols: 1 = {"data":{"id":"42","text":"
  // 2/3 = the two UTF-8 bytes of é, 4 = "}}, 13/10 = CR/LF.
  // 5 is a complete compact event for ID 43. 6/7 are complete ID 44
  // events padded inside their text to exactly 1 MiB / 1 MiB + 1.
  // 8 is an invalid UTF-8 byte. 9 is complete UTF-8 with invalid JSON.
  pure val frameLimit = 1048576
  pure def width(token: int): int =
    if (token == 1) 27
    else if (token == 4) 3
    else if (token == 5) 20
    else if (token == 6) frameLimit
    else if (token == 7) frameLimit + 1
    else 1
  pure def widthOf(pieces: List[Piece]): int =
    pieces.foldl(0, (total, part) => total + width(part.token))
  pure def balanced(x: State): bool =
    x.received == x.lines + x.discarded + widthOf(x.tail)

  pure def stop(x: State, why: str): State =
    { ...x, phase: "done", reason: why, delay: 0, discarded: x.discarded + widthOf(x.tail),
      tail: emptyTail, stoppedDials: x.dials, stoppedCount: x.count }

  pure def idOf(bytes: List[int]): int =
    if (bytes == List(1, 2, 3, 4)) 42
    else if (bytes == List(5)) 43
    else if (bytes == List(6)) 44
    else 0

  pure def line(x: State): State = {
    val raw = x.tail.foldl(List(), (parts, part) => parts.append(part.token))
    val n = raw.length()
    val body = if (n > 0) {
      if (raw.nth(n - 1) == 13) raw.slice(0, n - 1) else raw
    } else raw
    val id = idOf(body)
    val accounted = { ...x, tail: emptyTail, lines: x.lines + widthOf(x.tail) + 1 }
    if (body.length() == 0) accounted
    else if (id == 0) stop(accounted, "invalid_frame")
    else if (x.sink == "closed") stop(accounted, "sink_failure")
    else {
      val emitted = { ...accounted, count: x.count + 1, frames: x.frames.append(id),
        oneConnection: x.oneConnection and x.tail.indices().forall(j => x.tail.nth(j).conn == x.dials) }
      if (emitted.count == x.events) stop(emitted, "event_limit") else emitted
    }
  }

  pure def byte(x: State, token: int): State =
    if (x.phase != "body")
      { ...x, received: x.received + width(token), discarded: x.discarded + width(token) }
    else {
      val received = { ...x, received: x.received + width(token) }
      if (token == 10) line(received)
      else {
        val total = widthOf(x.tail) + width(token)
        val allowed = total <= frameLimit or (total == frameLimit + 1 and token == 13)
        if (allowed) { ...received, tail: x.tail.append({ token: token, conn: x.dials }) }
        else stop({ ...received, discarded: x.discarded + width(token) }, "oversize")
      }
    }

  pure def backoff(n: int): int =
    if (n == 0) 1 else if (n == 1) 2 else if (n == 2) 4 else if (n == 3) 8 else if (n == 4) 16 else 30

  pure def disconnect(x: State, join: bool): State =
    if (join) { ...x, phase: "waiting", delay: backoff(0) }
    else {
      val cleared = { ...x, discarded: x.discarded + widthOf(x.tail), tail: emptyTail }
      { ...cleared, phase: "waiting", connectionBalanced: x.connectionBalanced and balanced(cleared),
        delay: backoff(0) }
    }

  pure def connectFailure(x: State, why: str): State =
    if (not(x.opened)) stop(x, why)
    else {
      val streak = { ...x, failures: x.failures + 1 }
      if (streak.failures == 5) stop(streak, "reconnect_failure_limit")
      else { ...streak, phase: "waiting", delay: backoff(streak.failures) }
    }

  pure def advance(x: State, i: Input, join: bool, restart: bool): State =
    if ((i.op == "sample" or i.op == "filtered") and x.phase == "idle") {
      if (i.events < 1 or i.events > 1000 or i.duration < 1 or i.duration > 86400
          or i.fixture == "saved_wrong_sink") stop(x, "invalid_request")
      else {
        val saved = i.fixture == "saved"
        { ...x, route: i.op, mode: i.fixture, phase: if (saved) "fenced" else "ready",
          claimed: saved, starts: if (saved) 0 else 1, events: i.events, duration: i.duration }
      }
    } else if (i.op == "launch" and x.phase == "fenced")
      { ...x, phase: "ready", starts: 1 }
    else if (i.op == "resume" and x.claimed and restart)
      { ...x, phase: "ready", starts: x.starts + 1 }
    else if (i.op == "resume" and x.claimed and x.phase == "done") x
    else if (i.op == "dial" and x.phase == "ready") {
      // The nondeterministic peer uses a finite policy with nine allowed dials.
      if (x.dials == 9) stop(x, "request_budget")
      else { ...x, phase: "headers", dials: x.dials + 1, delay: 0,
        received: 0, lines: 0, discarded: 0, chunks: 0 }
    } else if (i.op == "headers" and x.phase == "headers") {
      if (i.fixture == "ok") { ...x, phase: "body", opened: true, failures: 0 }
      else if (i.fixture == "bad_http") stop(x, "bad_http")
      else connectFailure(x, i.fixture)
    } else if (i.op == "bytes" and x.phase == "body")
      i.chunk.foldl({ ...x, chunks: x.chunks + 1 }, (state, token) => byte(state, token))
    else if (i.op == "disconnect" and x.phase == "body") disconnect(x, join)
    else if (i.op == "wait" and x.phase == "waiting")
      { ...x, phase: "ready" }
    else if (x.phase == "body" and i.op == "close_sink") { ...x, sink: "closed" }
    else if (x.phase != "idle" and x.phase != "done" and
      Set("cancel", "deadline", "byte_budget", "crash").contains(i.op)) stop(x, i.op)
    else x

  action apply(i: Input, join: bool, restart: bool): bool =
    all { input' = i, s' = advance(s, i, join, restart) }
  action start(route: str, mode: str, cap: int, seconds: int): bool =
    apply({ ...initialInput, op: route, fixture: mode, events: cap, duration: seconds }, false, false)
  action signal(kind: str): bool = apply({ ...initialInput, op: kind }, false, false)
  action headers(kind: str): bool =
    apply({ ...initialInput, op: "headers", fixture: kind }, false, false)
  action bytes(chunk: List[int]): bool =
    apply({ ...initialInput, op: "bytes", chunk: chunk }, false, false)

  action step = any {
    start("sample", "live", 1, 30), start("filtered", "live", 2, 30),
    start("filtered", "saved", 2, 30), start("sample", "saved_wrong_sink", 2, 30),
    signal("launch"), signal("dial"), signal("wait"), signal("disconnect"),
    signal("close_sink"), signal("cancel"), signal("deadline"),
    signal("byte_budget"), signal("crash"), signal("resume"),
    headers("ok"), headers("bad_http"), headers("connect_failure"), headers("header_timeout"),
    // Bound the fixture peer to three chunks per connection. Wire limits
    // remain at their actual values through the packed maximum-size tokens.
    all {
      s.phase == "body", s.chunks < 3,
      any {
        bytes(List(1, 2)), bytes(List(3, 4, 13)), bytes(List(10)), bytes(List(13, 10)),
        bytes(List(5, 10)), bytes(List(6, 13, 10)), bytes(List(7)), bytes(List(8, 10)), bytes(List(9, 10))
      }
    }
  }

  val safe = all {
    s.connectionBalanced, balanced(s), s.oneConnection,
    s.count == s.frames.length(), s.count <= s.events, s.dials <= 9,
    s.failures >= 0, s.failures <= 5, s.delay <= 30,
    s.phase == "body" implies (s.opened and s.failures == 0),
    s.phase == "waiting" implies (s.opened and s.delay == backoff(s.failures)),
    s.phase == "done" implies (s.dials == s.stoppedDials and s.count == s.stoppedCount),
    s.starts <= 1, s.dials > 0 implies s.starts == 1,
    s.mode == "saved" implies s.claimed
  }

  action joinStep = any {
    start("sample", "live", 1, 30), signal("dial"), headers("ok"), signal("wait"),
    all { s.phase == "body", s.chunks == 0, bytes(List(1, 2)) },
    bytes(List(3, 4, 13, 10)),
    apply({ ...initialInput, op: "disconnect" }, true, false)
  }
  action restartStep = any {
    start("filtered", "saved", 2, 30), signal("launch"), signal("dial"), signal("crash"),
    all { s.phase == "done", apply({ ...initialInput, op: "resume" }, false, true) }
  }
  val no_fragment_join = s.oneConnection
  val no_saved_restart = s.starts <= 1

  run sample_utf8_crlf_run = init.then(start("sample", "live", 1, 30))
    .then(signal("dial")).then(headers("ok")).then(bytes(List(13, 10, 10, 1, 2)))
    .expect(safe and s.count == 0).then(bytes(List(3, 4, 13)))
    .expect(safe and s.count == 0).then(bytes(List(10)))
    .expect(safe and s.frames == List(42) and s.reason == "event_limit")
  run disconnect_tail_run = init.then(start("filtered", "live", 1, 30))
    .then(signal("dial")).then(headers("ok")).then(bytes(List(1, 2))).then(signal("disconnect"))
    .expect(safe and s.count == 0 and s.discarded == 28)
    .then(signal("wait")).then(signal("dial")).then(headers("ok")).then(bytes(List(5, 10)))
    .expect(safe and s.frames == List(43))
  run cross_connection_suffix_run = init.then(start("filtered", "live", 1, 30))
    .then(signal("dial")).then(headers("ok")).then(bytes(List(1, 2))).then(signal("disconnect"))
    .then(signal("wait")).then(signal("dial")).then(headers("ok")).then(bytes(List(3, 4, 13, 10)))
    .expect(safe and s.frames == List() and s.reason == "invalid_frame")
  run maximum_frame_run = init.then(start("filtered", "live", 1, 30))
    .then(signal("dial")).then(headers("ok")).then(bytes(List(6, 13, 10)))
    .expect(safe and s.count == 1 and s.lines == 1048578)
  run oversized_frame_run = init.then(start("sample", "live", 1, 30))
    .then(signal("dial")).then(headers("ok")).then(bytes(List(7, 10)))
    .expect(safe and s.count == 0 and s.reason == "oversize")
  run invalid_utf8_run = init.then(start("sample", "live", 1, 30))
    .then(signal("dial")).then(headers("ok")).then(bytes(List(8, 10)))
    .expect(safe and s.count == 0 and s.reason == "invalid_frame")
  run invalid_json_run = init.then(start("sample", "live", 1, 30))
    .then(signal("dial")).then(headers("ok")).then(bytes(List(9, 10)))
    .expect(safe and s.count == 0 and s.reason == "invalid_frame")
  run initial_timeout_run = init.then(start("sample", "live", 2, 60))
    .then(signal("dial")).then(headers("header_timeout")).then(signal("dial"))
    .expect(safe and s.dials == 1 and s.reason == "header_timeout")
  run initial_transport_run = init.then(start("sample", "live", 2, 60))
    .then(signal("dial")).then(headers("connect_failure")).then(signal("dial"))
    .expect(safe and s.dials == 1 and s.reason == "connect_failure")
  run bad_http_after_success_run = init.then(start("filtered", "live", 2, 60))
    .then(signal("dial")).then(headers("ok")).then(signal("disconnect"))
    .then(signal("wait")).then(signal("dial")).then(headers("bad_http")).then(signal("dial"))
    .expect(safe and s.dials == 2 and s.reason == "bad_http")
  run five_failures_run = init.then(start("filtered", "live", 2, 120))
    .then(signal("dial")).then(headers("ok")).then(signal("disconnect"))
    .expect(safe and s.delay == 1).then(signal("wait")).then(signal("dial")).then(headers("connect_failure"))
    .expect(safe and s.delay == 2).then(signal("wait")).then(signal("dial")).then(headers("header_timeout"))
    .expect(safe and s.delay == 4).then(signal("wait")).then(signal("dial")).then(headers("connect_failure"))
    .expect(safe and s.delay == 8).then(signal("wait")).then(signal("dial")).then(headers("connect_failure"))
    .expect(safe and s.delay == 16).then(signal("wait")).then(signal("dial")).then(headers("connect_failure"))
    .expect(safe and s.failures == 5 and s.dials == 6 and s.reason == "reconnect_failure_limit" and backoff(5) == 30)
  run empty_response_resets_run = init.then(start("filtered", "live", 2, 120))
    .then(signal("dial")).then(headers("ok")).then(signal("disconnect"))
    .then(signal("wait")).then(signal("dial")).then(headers("connect_failure"))
    .then(signal("wait")).then(signal("dial")).then(headers("header_timeout"))
    .then(signal("wait")).then(signal("dial")).then(headers("ok")).then(bytes(List(13, 10)))
    .then(signal("disconnect")).expect(safe and s.count == 0 and s.failures == 0 and s.delay == 1)
    .then(signal("wait")).then(signal("dial")).then(headers("connect_failure"))
    .expect(safe and s.failures == 1 and s.delay == 2)
  action emptyConnection = signal("dial").then(headers("ok")).then(signal("disconnect")).then(signal("wait"))
  run request_budget_run = init.then(start("sample", "live", 2, 120))
    .then(emptyConnection).then(emptyConnection).then(emptyConnection)
    .then(emptyConnection).then(emptyConnection).then(emptyConnection)
    .then(emptyConnection).then(emptyConnection).then(emptyConnection).then(signal("dial"))
    .expect(safe and s.dials == 9 and s.reason == "request_budget")
  run invalid_limits_run = init.then(start("sample", "live", 1001, 30)).then(signal("dial"))
    .expect(safe and s.dials == 0 and s.reason == "invalid_request")
  run invalid_duration_run = init.then(start("filtered", "live", 1, 0)).then(signal("dial"))
    .expect(safe and s.dials == 0 and s.reason == "invalid_request")
  run deadline_run = init.then(start("sample", "live", 1000, 86400))
    .then(signal("dial")).then(headers("ok")).then(signal("disconnect")).then(signal("deadline"))
    .then(signal("wait")).then(signal("dial")).expect(safe and s.dials == 1 and s.reason == "deadline")
  run byte_budget_run = init.then(start("sample", "live", 2, 30))
    .then(signal("dial")).then(headers("ok")).then(bytes(List(1, 2))).then(signal("byte_budget"))
    .then(bytes(List(3, 4, 10))).expect(safe and s.count == 0 and s.reason == "byte_budget")
  run cancellation_run = init.then(start("sample", "live", 2, 30))
    .then(signal("dial")).then(headers("ok")).then(bytes(List(1, 2))).then(signal("cancel"))
    .then(bytes(List(3, 4, 10))).then(signal("dial"))
    .expect(safe and s.dials == 1 and s.count == 0 and s.reason == "cancel")
  run sink_failure_run = init.then(start("filtered", "live", 2, 30))
    .then(signal("dial")).then(headers("ok")).then(signal("close_sink")).then(bytes(List(5, 10, 5, 10)))
    .then(signal("dial")).expect(safe and s.dials == 1 and s.count == 0 and s.reason == "sink_failure")
  run denied_sink_run = init.then(start("filtered", "saved_wrong_sink", 2, 30))
    .then(signal("launch")).then(signal("dial")).expect(safe and s.dials == 0 and not(s.claimed))
  run saved_claim_cut_run = init.then(start("filtered", "saved", 2, 30))
    .then(signal("crash")).then(signal("resume")).then(signal("launch")).then(signal("dial"))
    .expect(safe and s.claimed and s.starts == 0 and s.dials == 0)
  run saved_started_cut_run = init.then(start("filtered", "saved", 2, 30))
    .then(signal("launch")).then(signal("dial")).then(headers("ok")).then(bytes(List(5, 10)))
    .then(signal("crash")).then(signal("resume")).then(signal("launch")).then(signal("dial"))
    .expect(safe and s.starts == 1 and s.dials == 1 and s.frames == List(43) and s.reason == "crash")
}
