// Slice B, model S. Every selected route and admitted frame belongs to an
// elected current owner. Every positive write repeats the owner and lease
// fence. A latched loss survives restoration, and no route dispatches C.
module account_selector {
  import account_predicates as Pred from "./account_predicates"

  // Each head fixture denotes these raw classifications (exact values are
  // synthetic). A missing or repeated header is distinct from a wrong value.
  type Head = {
    parseStatus: str, loopback: bool, host: str, origin: str, routeName: str,
    target: str, verb: str, site: str, mode: str, dest: str, extra: str,
    media: str, announced: str, cookie: str
  }
  type Lease = { incarnation: str, generation: int, ticket: int, routeName: str }
  type Slot = { stage: str, fixture: str, bodyKind: str, progress: str, lease: Lease }
  type World = {
    phase: str, mountKind: str, worker: str, listener: str, controlHeld: bool,
    incarnation: str, publication: str, pinState: str, lost: bool, failed: bool,
    issued: int, slot: Slot
  }
  type Input = {
    op: str, arg: str, fixture: str, lockState: str, age: str,
    released: str, leaseClass: str, offered: Lease
  }
  type Output = {
    result: str, effect: str, progress: str, handoff: Lease,
    priorLost: bool, priorPublication: str, priorSlot: Slot
  }

  pure val noLease: Lease = { incarnation: "na", generation: 0, ticket: 0, routeName: "na" }
  pure val noSlot: Slot = { stage: "idle", fixture: "na", bodyKind: "na", progress: "zero", lease: noLease }
  pure val cold: World = {
    phase: "cli", mountKind: "na", worker: "off", listener: "none", controlHeld: false,
    incarnation: "na", publication: "absent", pinState: "match", lost: false, failed: false,
    issued: 0, slot: noSlot
  }

  var s: World
  var inp: Input
  var out: Output

  pure def inputFor(op: str, arg: str): Input = {
    op: op, arg: arg, fixture: "na", lockState: "na", age: "na",
    released: "na", leaseClass: "na", offered: noLease
  }

  pure def outputFor(result: str, effect: str): Output = {
    result: result, effect: effect, progress: "zero", handoff: noLease,
    priorLost: false, priorPublication: "na", priorSlot: noSlot
  }

  action init = all {
    s' = cold,
    inp' = inputFor("init", "na"),
    out' = outputFor("initialized", "none")
  }

  action record(nextWorld: World, operands: Input, observed: Output): bool = {
    val afterWorld = nextWorld
    val afterInput = operands
    val wasLost = s.lost
    val afterOutput = observed.with("priorLost", wasLost)
    all {
      s' = afterWorld,
      inp' = afterInput,
      out' = afterOutput
    }
  }

  pure def current(w: World): bool =
    Pred::currentOwner(w.controlHeld, w.publication, w.pinState, w.lost)

  pure def draining(w: World, failed: bool): World =
    w.with("phase", "join").with("failed", w.failed or failed).with("slot", noSlot)

  pure def lose(w: World): World = draining(w, w.phase != "live").with("lost", true)

  // S starts with a fresh candidate. A's complete CLI failure grammar and
  // error inventory remain in account.qnt. These actions project its
  // successful prefix and representative startup/withdrawal failures.
  action launch(op: str, arg: str): bool = {
    val old = s
    val request = inputFor(op, arg)
    if (op == "parse") all {
      old.phase == "cli",
      record(old.with("phase", "mount"), request, outputFor("parsed", "none"))
    } else if (op == "mount") all {
      old.phase == "mount",
      if (arg == "incomplete")
        record(old.with("phase", "done").with("failed", true), request, outputFor("exit_2", "none"))
      else
        record(old.with("phase", "preflight").with("mountKind", arg), request, outputFor("mounted", "none"))
    } else if (op == "preflight") all {
      old.phase == "preflight",
      record(old.with("phase", "bind"), request, outputFor("checked", "read_only_preflight"))
    } else if (op == "bind") all {
      old.phase == "bind",
      if (arg == "exact")
        record(old.with("phase", "elect").with("listener", "exact"), request, outputFor("bound", "none"))
      else
        record(old.with("phase", "done").with("failed", true), request, outputFor("exit_1", "none"))
    } else if (op == "elect") all {
      old.phase == "elect",
      if (arg == "control_busy")
        record(draining(old, true), request, outputFor("exit_1", "none"))
      else
        record(old.with("phase", "publish").with("controlHeld", true).with("incarnation", arg),
          request, outputFor("elected", "none"))
    } else if (op == "publish") all {
      old.phase == "publish",
      val nextWorld = if (old.pinState != "match") lose(old)
        else if (arg == "commit" and old.publication == "absent")
          old.with("phase", "announce").with("publication", "ours")
        else draining(old, true)
      val result = if (nextWorld.phase == "announce") "published" else "exit_1"
      record(nextWorld, request, outputFor(result, "none").with("priorPublication", old.publication))
    } else if (op == "worker") all {
      old.phase == "announce" and old.mountKind == "ceremony" and old.worker == "off",
      if (arg == "started")
        record(old.with("worker", "running"), request, outputFor("worker_started", "none"))
      else
        record(draining(old, true), request, outputFor("exit_1", "none"))
    } else all {
      op == "announce" and old.phase == "announce",
      old.mountKind == "public_only" or old.worker == "running",
      if (not(current(old))) record(lose(old), request, outputFor("exit_1", "none"))
      else if (arg == "sent")
        record(old.with("phase", "live"), request, outputFor("ready_numeric", "none"))
      else record(draining(old, true), request, outputFor("exit_1", "none"))
    }
  }

  pure val ownerPhases = Set("publish", "announce", "live", "join", "drain", "close", "withdraw")
  pure val pinFaults = Set("match", "control_directory", "control_lock", "control_socket",
    "control_authority", "state_directory", "publication_lock", "published_file",
    "publication_live", "cleanup_and_authority")

  action ownerChange(op: str, arg: str): bool = {
    val old = s
    val request = inputFor(op, arg)
    all {
      ownerPhases.contains(old.phase),
      if (op == "pins")
        record(old.with("pinState", Pred::pinClass(arg)), request, outputFor("changed", "none"))
      else if (op == "compete") all {
        Set("publish", "join", "drain", "withdraw").contains(old.phase) and old.publication == "absent",
        record(old.with("publication", "foreign"), request, outputFor("changed", "none"))
      } else if (op == "competitor_gone") all {
        Set("publish", "join", "drain", "close", "withdraw").contains(old.phase) and old.publication == "foreign",
        record(old.with("publication", "absent"), request, outputFor("changed", "none"))
      } else if (op == "restore") all {
        Set("replaced", "removed").contains(old.publication),
        record(old.with("publication", "ours"), request,
          outputFor("restored", "none"))
      } else all {
        op == "replace",
        Set("ours", "replaced", "removed").contains(old.publication),
        record(old.with("publication", arg), request, outputFor("changed", "none"))
      }
    }
  }

  action observe(observer: str, lockState: str): bool = {
    val old = s
    val request = inputFor("observe", observer).with("lockState", lockState)
    val lossVisible = old.pinState != "match" or (lockState == "checked" and not(current(old)))
    all {
      old.phase == "live",
      if (observer == "route_lock") old.slot.stage == "idle"
      else if (observer == "frame_lock") old.slot.stage == "framing"
      else if (observer == "send_lock") old.slot.stage == "sending"
      else Set("poll", "control").contains(observer),
      if (lossVisible) record(lose(old), request, outputFor("authority_lost", "none"))
      else if (lockState == "busy") {
        val drop = Set("frame_lock", "send_lock").contains(observer)
        record(if (drop) old.with("slot", noSlot) else old, request, outputFor("busy", "none"))
      } else record(old, request, outputFor("current", "none"))
    }
  }

  action shutdown(op: str, arg: str): bool = {
    val old = s
    val request = inputFor(op, arg)
    if (op == "stop") all {
      Set("announce", "live").contains(old.phase),
      record(draining(old, false), request, outputFor("stopping", "none"))
    } else if (op == "join") all {
      old.phase == "join",
      val didJoin = old.worker == "running"
      val nextWorker = if (didJoin) "joined" else old.worker
      record(old.with("phase", "drain").with("worker", nextWorker), request,
        outputFor(if (didJoin) "worker_joined" else "no_worker", "none"))
    } else if (op == "drain") all {
      old.phase == "drain",
      record(old.with("phase", "close"), request, outputFor("drained", "none"))
    } else if (op == "close_control") all {
      old.phase == "close",
      record(old.with("phase", "withdraw").with("controlHeld", false), request, outputFor("control_closed", "none"))
    } else if (op == "withdraw") all {
      old.phase == "withdraw",
      val ours = old.publication == "ours" and old.pinState != "cleanup_pin"
      val publishedHere = Set("ours", "replaced", "removed").contains(old.publication)
      val failed = publishedHere and (arg == "lock_error" or (ours and arg == "unlink_error"))
      val remove = ours and not(failed)
      val publication = if (remove) "absent" else old.publication
      val result = if (remove) "removed_ours" else if (failed) "cleanup_error" else "left_intact"
      record(old.with("phase", "release").with("publication", publication).with("failed", old.failed or failed),
        request, outputFor(result, "none").with("priorPublication", old.publication))
    } else all {
      op == "release" and old.phase == "release",
      record(old.with("phase", "done").with("listener", "none"), request,
        outputFor(if (old.failed) "exit_1" else "exit_0", "none"))
    }
  }

  pure val navigationHead: Head = {
    parseStatus: "parsed", loopback: true, host: "localhost", origin: "absent", routeName: "root",
    target: "literal", verb: "GET", site: "none", mode: "navigate", dest: "document",
    extra: "absent", media: "na", announced: "zero", cookie: "absent"
  }
  pure val statusHead: Head = navigationHead.with("routeName", "status")
    .with("site", "same_origin").with("mode", "same_origin").with("dest", "empty")
  pure val postHead: Head = statusHead.with("verb", "POST").with("origin", "localhost")
    .with("media", "json").with("announced", "room")

  pure val postRoutes = Set("register_options", "login_options", "register_finish", "login_finish", "logout")
  pure val deniedRoutes = Set("account_instances", "account_environment", "account_other", "overview",
    "bootstrap", "anonymous_reads", "writes", "graphql", "settings", "workers", "editor", "reserved", "unknown")

  pure val headFixtures = postRoutes.union(deniedRoutes).union(Set(
    "numeric_paste", "numeric_reload", "health_numeric", "health_local", "health_method", "health_announced",
    "local_paste", "local_reload",
    "root_cross_site", "root_wrong_origin", "root_duplicate_origin", "root_query", "root_alias",
    "root_method", "root_missing_site", "root_duplicate_mode", "root_wrong_dest", "root_announced",
    "invalid_head", "too_many_headers", "host_alias", "host_absent", "host_duplicate", "foreign_peer",
    "status", "status_cookie", "status_origin", "status_numeric", "status_wrong_origin", "status_body",
    "status_chunked", "status_surplus", "status_method", "status_query", "status_escape",
    "status_missing_site", "status_duplicate_site", "status_wrong_site", "status_missing_mode",
    "status_duplicate_mode", "status_wrong_mode", "status_missing_dest", "status_duplicate_dest",
    "status_wrong_dest", "status_auth", "status_riela", "cookie_duplicate_fields", "cookie_duplicate_name",
    "cookie_malformed", "cookie_quoted", "cookie_spare_bits", "cookie_absent_other_pairs",
    "device_route", "post_missing_origin", "post_duplicate_origin", "post_wrong_origin", "post_media",
    "post_chunked", "post_exact_cap", "post_over_cap", "post_method"
  ))

  pure def headOf(fixture: str): Head =
    if (postRoutes.contains(fixture)) postHead.with("routeName", fixture)
    else if (deniedRoutes.contains(fixture)) postHead.with("routeName", fixture).with("cookie", "valid")
    else if (fixture == "numeric_paste") navigationHead.with("host", "numeric")
    else if (fixture == "numeric_reload") navigationHead.with("host", "numeric").with("origin", "numeric").with("site", "same_origin")
    else if (fixture == "health_numeric") navigationHead.with("host", "numeric").with("routeName", "health")
    else if (fixture == "health_local") navigationHead.with("routeName", "health")
    else if (fixture == "health_method") navigationHead.with("routeName", "health").with("verb", "HEAD")
    else if (fixture == "health_announced") navigationHead.with("routeName", "health").with("announced", "room")
    else if (fixture == "local_reload") navigationHead.with("origin", "localhost").with("site", "same_origin")
    else if (fixture == "root_cross_site") navigationHead.with("site", "cross_site")
    else if (fixture == "root_wrong_origin") navigationHead.with("origin", "foreign")
    else if (fixture == "root_duplicate_origin") navigationHead.with("origin", "duplicate")
    else if (fixture == "root_query") navigationHead.with("target", "query")
    else if (fixture == "root_alias") navigationHead.with("target", "escaped")
    else if (fixture == "root_method") navigationHead.with("verb", "POST")
    else if (fixture == "root_missing_site") navigationHead.with("site", "absent")
    else if (fixture == "root_duplicate_mode") navigationHead.with("mode", "duplicate")
    else if (fixture == "root_wrong_dest") navigationHead.with("dest", "empty")
    else if (fixture == "root_announced") navigationHead.with("announced", "room")
    else if (Set("invalid_head", "too_many_headers").contains(fixture)) navigationHead.with("parseStatus", fixture)
    else if (fixture == "host_alias") navigationHead.with("host", "alias")
    else if (fixture == "host_absent") navigationHead.with("host", "absent")
    else if (fixture == "host_duplicate") navigationHead.with("host", "duplicate")
    else if (fixture == "foreign_peer") navigationHead.with("loopback", false)
    else if (fixture == "status_cookie") statusHead.with("cookie", "valid")
    else if (fixture == "status_origin") statusHead.with("origin", "localhost")
    else if (fixture == "status_numeric") statusHead.with("host", "numeric")
    else if (fixture == "status_wrong_origin") statusHead.with("origin", "foreign")
    else if (fixture == "status_body") statusHead.with("announced", "room")
    else if (fixture == "status_chunked") statusHead.with("announced", "chunked")
    else if (fixture == "status_surplus") statusHead.with("announced", "surplus")
    else if (fixture == "status_method") statusHead.with("verb", "POST")
    else if (fixture == "status_query") statusHead.with("target", "query")
    else if (fixture == "status_escape") statusHead.with("target", "escaped")
    else if (fixture == "status_missing_site") statusHead.with("site", "absent")
    else if (fixture == "status_duplicate_site") statusHead.with("site", "duplicate")
    else if (fixture == "status_wrong_site") statusHead.with("site", "cross_site")
    else if (fixture == "status_missing_mode") statusHead.with("mode", "absent")
    else if (fixture == "status_duplicate_mode") statusHead.with("mode", "duplicate")
    else if (fixture == "status_wrong_mode") statusHead.with("mode", "navigate")
    else if (fixture == "status_missing_dest") statusHead.with("dest", "absent")
    else if (fixture == "status_duplicate_dest") statusHead.with("dest", "duplicate")
    else if (fixture == "status_wrong_dest") statusHead.with("dest", "document")
    else if (fixture == "status_auth") statusHead.with("extra", "authorization")
    else if (fixture == "status_riela") statusHead.with("extra", "riela_header")
    else if (Set("cookie_duplicate_fields", "cookie_duplicate_name", "cookie_malformed",
      "cookie_quoted", "cookie_spare_bits", "cookie_absent_other_pairs").contains(fixture))
      statusHead.with("cookie", fixture)
    else if (fixture == "device_route") postHead.with("routeName", "device")
    else if (fixture == "post_missing_origin") postHead.with("routeName", "login_options").with("origin", "absent")
    else if (fixture == "post_duplicate_origin") postHead.with("routeName", "login_options").with("origin", "duplicate")
    else if (fixture == "post_wrong_origin") postHead.with("routeName", "login_options").with("origin", "foreign")
    else if (fixture == "post_media") postHead.with("routeName", "login_options").with("media", "wrong")
    else if (fixture == "post_chunked") postHead.with("routeName", "logout").with("announced", "chunked")
    else if (fixture == "post_exact_cap") postHead.with("routeName", "register_finish").with("announced", "exact_cap")
    else if (fixture == "post_over_cap") postHead.with("routeName", "register_finish").with("announced", "over_cap")
    else if (fixture == "post_method") postHead.with("routeName", "login_options").with("verb", "GET")
    else if (fixture == "status") statusHead
    else navigationHead

  pure def headDecision(w: World, h: Head, defect: str): str =
    if (h.parseStatus != "parsed") h.parseStatus
    else if (not(h.loopback) or not(Set("numeric", "localhost").contains(h.host))) "invalid_host"
    else if (Set("root", "health").contains(h.routeName) and h.verb != "GET" and h.verb != "HEAD")
      "method_not_allowed"
    else if (h.routeName == "health" and h.verb != "GET") "method_not_allowed"
    else if (Set("root", "health").contains(h.routeName) and h.announced != "zero") "body_too_large"
    else if (Set("root", "health").contains(h.routeName) and h.origin == "duplicate") "invalid_origin"
    else if (h.routeName == "health") "selected_health"
    else if (h.routeName == "root" and h.verb == "GET" and h.target == "literal" and
        Pred::navigation(h.site, h.mode, h.dest)) {
      if (w.mountKind == "ceremony" and (h.host == "localhost" or defect == "numericAlias") and
          (Set("absent", "localhost").contains(h.origin) or defect == "foreignOrigin"))
        "selected_localhost_document"
      else if (h.host == "numeric" and Set("absent", "numeric").contains(h.origin))
        "selected_numeric_document"
      else "route_refused"
    } else if (w.mountKind == "ceremony" and h.host == "localhost" and
        Pred::lifecyclePath(h.routeName) and h.target == "literal" and h.extra == "absent" and
        (Pred::lifecycleFetch(h.site, h.mode, h.dest) or defect == "fetchBypass")) {
      val expectedVerb = if (h.routeName == "status") "GET" else "POST"
      val originOk = h.origin == "localhost" or (h.routeName == "status" and h.origin == "absent")
      if (h.verb != expectedVerb) "method_not_allowed"
      else if (not(originOk)) "invalid_origin"
      else if (h.routeName == "status" and h.announced != "zero") "status_body_refused"
      else if (h.announced == "over_cap") "body_too_large"
      else if (h.routeName != "status" and h.media != "json") "json_content_type_required"
      else if (not(Set("absent", "valid", "cookie_absent_other_pairs").contains(h.cookie)) and
          defect != "ambiguousCookie") "invalid_cookie"
      else "lifecycle_head"
    } else if (defect == "readFallback" and deniedRoutes.contains(h.routeName)) "read_dispatched"
    else "route_refused"

  pure val selectedResults = Set("selected_health", "selected_numeric_document",
    "selected_localhost_document", "lifecycle_head")

  pure def protectedRoute(routeName: str): bool =
    routeName != "health" and routeName != "numeric_document" and routeName != "na"

  action routeWith(fixture: str, defect: str): bool = {
    val old = s
    val request = inputFor("route", "na").with("fixture", fixture)
    val h = headOf(fixture)
    // Before live, a refusal probe can ask the selector without opening an
    // actual connection. In particular, no probe fabricates listener state.
    val running = old.phase == "live"
    val decision = if (not(running) and defect != "unelected") "not_ready"
      else if (running and not(current(old))) "authority_lost"
      else headDecision(old, h, defect)
    val name = if (decision == "selected_health") "health"
      else if (decision == "selected_numeric_document") "numeric_document"
      else if (decision == "selected_localhost_document") "localhost_document"
      else h.routeName
    val usesLease = protectedRoute(name)
    val serial = if (usesLease) old.issued + 1 else 0
    val lease = { incarnation: old.incarnation, generation: serial, ticket: serial, routeName: name }
    val nextSlot = noSlot.with("stage", "framing").with("fixture", fixture).with("lease", lease)
    all {
      old.slot.stage == "idle",
      Set("elect", "publish", "announce", "live").contains(old.phase),
      if (decision == "authority_lost")
        record(lose(old), request, outputFor(decision, "none"))
      else if (decision == "read_dispatched")
        record(old, request, outputFor(decision, "instance_dispatch"))
      else if (not(selectedResults.contains(decision)))
        record(old, request, outputFor(decision, "none"))
      else if (usesLease and old.issued == 2)
        record(old, request, outputFor("identity_exhausted", "none"))
      else
        record(old.with("issued", if (usesLease) serial else old.issued).with("slot", nextSlot),
          request, outputFor(decision, "none"))
    }
  }

  action route(fixture: str): bool = routeWith(fixture, "none")

  // Each successful JSON fixture is valid for the selected route. The
  // chunked fixture includes a checked terminator and stays under 64 KiB.
  pure val frameInputs = Set("complete_zero", "complete_empty_chunked", "json_complete", "json_chunked",
    "json_exact_cap", "device_null", "device_present", "invalid_json", "invalid_frame",
    "body_too_large", "surplus", "timeout", "interrupted")

  pure def frameDecision(h: Head, routeName: str, bodyKind: str, defect: str): str =
    if (Set("invalid_frame", "body_too_large", "surplus", "timeout", "interrupted").contains(bodyKind)) bodyKind
    else if (routeName == "status")
      (if (bodyKind == "complete_zero") "lifecycle_admitted" else "status_body_refused")
    else if (Pred::lifecyclePath(routeName)) {
      if (routeName == "login_options" and (bodyKind == "device_present" or
          (bodyKind == "device_null" and defect != "deviceNull"))) "invalid_body"
      else if (bodyKind == "json_complete" and h.announced == "room") "lifecycle_admitted"
      else if (bodyKind == "json_chunked" and h.announced == "chunked") "lifecycle_admitted"
      else if (bodyKind == "json_exact_cap" and h.announced == "exact_cap") "lifecycle_admitted"
      else if (routeName == "login_options" and bodyKind == "device_null" and h.announced == "room") "lifecycle_admitted"
      else "invalid_body"
    } else if (h.announced == "zero" and Set("complete_zero", "complete_empty_chunked").contains(bodyKind)) "queued"
    else if (h.announced != "zero") "body_too_large"
    else "invalid_frame"

  action frameWith(bodyKind: str, defect: str): bool = {
    val old = s
    val before = old.slot
    val name = before.lease.routeName
    val request = inputFor("frame", bodyKind).with("fixture", before.fixture)
    val decision = if (current(old)) frameDecision(headOf(before.fixture), name, bodyKind, defect)
      else "authority_lost"
    val passed = Set("queued", "lifecycle_admitted").contains(decision)
    val afterSlot = if (passed) before.with("stage", "sending").with("bodyKind", bodyKind) else noSlot
    val handoff = if (passed and protectedRoute(name)) before.lease else noLease
    val observed = outputFor(decision, "none").with("handoff", handoff)
    all {
      old.phase == "live" and before.stage == "framing",
      record(if (decision == "authority_lost") lose(old) else old.with("slot", afterSlot), request, observed)
    }
  }

  action frame(bodyKind: str): bool = frameWith(bodyKind, "none")

  pure val sendPublic = Set("complete", "partial", "timeout", "send_error")
  pure val sendProtected = Set("complete", "partial", "eintr", "eagain", "zero_write", "send_error")
  pure val leaseClasses = Set("exact", "missing", "uncertain", "wrong_incarnation",
    "wrong_generation", "wrong_ticket", "wrong_route")

  pure def otherSerial(serial: int): int = if (serial == 1) 2 else 1

  pure def offer(active: Lease, mismatch: str): Lease =
    if (mismatch == "exact") active
    else if (mismatch == "wrong_incarnation")
      active.with("incarnation", if (active.incarnation == "inc_a") "inc_b" else "inc_a")
    else if (mismatch == "wrong_generation") active.with("generation", otherSerial(active.generation))
    else if (mismatch == "wrong_ticket") active.with("ticket", otherSerial(active.ticket))
    else if (mismatch == "wrong_route")
      active.with("routeName", if (active.routeName == "status") "logout" else "status")
    else noLease

  pure def sendInput(syscall: str, lockState: str, age: str, released: str, leaseClass: str, offered: Lease): Input =
    inputFor("send", syscall).with("lockState", lockState).with("age", age)
      .with("released", released).with("leaseClass", leaseClass).with("offered", offered)

  pure def effectFor(routeName: str): str =
    if (routeName == "health") "health_bytes"
    else if (routeName == "numeric_document") "numeric_document_bytes"
    else if (routeName == "localhost_document") "localhost_document_bytes"
    else "lifecycle_bytes"

  action send(syscall: str, lockState: str, age: str, released: str, mismatch: str): bool = {
    val old = s
    val before = old.slot
    val name = before.lease.routeName
    val guarded = protectedRoute(name)
    val offered = if (guarded) offer(before.lease, mismatch) else noLease
    val request = sendInput(syscall, lockState, age, released, mismatch, offered).with("fixture", before.fixture)
    val foundLoss = old.pinState != "match" or (lockState == "checked" and not(current(old)))
    val decision = if (foundLoss) "authority_lost"
      else if (lockState == "busy") "busy"
      else if (guarded and (mismatch == "missing" or mismatch == "uncertain" or offered != before.lease)) "stale_lease"
      else if (guarded and age != "before") (if (age == "clock_failure") "clock_failure" else "timeout")
      else if (released == "failed") "release_failed"
      else syscall
    val attempted = decision == syscall or decision == "release_failed"
    val positive = attempted and Set("complete", "partial").contains(syscall)
    val pending = attempted and released != "failed" and Set("partial", "eintr", "eagain").contains(syscall)
    val progress = if (positive) (if (syscall == "complete") "full" else "prefix") else before.progress
    val observed = outputFor(decision, if (positive) effectFor(name) else "none")
      .with("progress", progress).with("priorSlot", before)
    val afterSlot = if (pending) before.with("progress", progress)
      else if (decision == "stale_lease") before else noSlot
    all {
      old.phase == "live" and before.stage == "sending",
      if (guarded) sendProtected.contains(syscall) and leaseClasses.contains(mismatch) and
        Set("before", "equal", "after", "clock_failure").contains(age) and Set("ok", "failed").contains(released)
      else sendPublic.contains(syscall) and age == "na" and released == "na" and mismatch == "na",
      record(if (foundLoss) lose(old) else old.with("slot", afterSlot), request, observed)
    }
  }

  action publicWrite(syscall: str): bool = send(syscall, "checked", "na", "na", "na")
  action checkedWrite(syscall: str): bool = send(syscall, "checked", "before", "ok", "exact")

  // A checked late attempt may arrive carrying a previously loaned identity
  // after the model has cleared the projected slot. A refusal leaves it
  // empty. The mutant ignores the permanent loss at this last cut only.
  pure def restoredAttempt(incarnation: str, serial: int): Lease =
    { incarnation: incarnation, generation: serial, ticket: serial, routeName: "localhost_document" }

  action lateWrite(offered: Lease, ignoreLoss: bool): bool = {
    val old = s
    val request = sendInput("complete", "checked", "before", "ok", "retired", offered)
    val accepts = Pred::currentOwner(old.controlHeld, old.publication, old.pinState, old.lost and not(ignoreLoss))
      and offered.incarnation == old.incarnation and offered.ticket == old.issued
    val observed = if (accepts)
      outputFor("complete", "localhost_document_bytes").with("progress", "full")
      else outputFor("authority_lost", "none")
    all {
      old.phase == "join" and old.slot.stage == "idle" and old.lost and old.publication == "ours" and old.issued > 0,
      record(old, request, observed)
    }
  }

  action terminal = {
    val old = s
    all {
      old.phase == "done",
      record(old, inputFor("terminal", "na"), outputFor("terminal", "none"))
    }
  }

  action step = any {
    launch("parse", "valid"),
    nondet arg = Set("public_only", "ceremony", "incomplete").oneOf()
    launch("mount", arg),
    nondet arg = Set("existing", "absent", "home_initially_absent").oneOf()
    launch("preflight", arg),
    nondet arg = Set("exact", "listen_error").oneOf()
    launch("bind", arg),
    nondet arg = Set("inc_a", "inc_b", "control_busy").oneOf()
    launch("elect", arg),
    nondet arg = Set("commit", "lock_error", "write_error").oneOf()
    launch("publish", arg),
    nondet arg = Set("started", "failed").oneOf()
    launch("worker", arg),
    nondet arg = Set("sent", "write_error").oneOf()
    launch("announce", arg),
    ownerChange("compete", "foreign"),
    ownerChange("competitor_gone", "absent"),
    nondet arg = Set("replaced", "removed").oneOf()
    ownerChange("replace", arg),
    ownerChange("restore", "exact"),
    nondet arg = pinFaults.oneOf()
    ownerChange("pins", arg),
    nondet observer = Set("poll", "control").oneOf()
    nondet lockState = Set("checked", "busy").oneOf()
    observe(observer, lockState),
    nondet observer = Set("route_lock", "frame_lock", "send_lock").oneOf()
    observe(observer, "busy"),
    nondet fixture = headFixtures.oneOf()
    route(fixture),
    nondet bodyKind = frameInputs.oneOf()
    frame(bodyKind),
    nondet syscall = sendPublic.oneOf()
    publicWrite(syscall),
    nondet syscall = sendProtected.oneOf()
    checkedWrite(syscall),
    nondet syscall = Set("complete", "partial", "eintr", "eagain").oneOf()
    send(syscall, "checked", "before", "failed", "exact"),
    nondet age = Set("equal", "after", "clock_failure").oneOf()
    send("complete", "checked", age, "ok", "exact"),
    nondet mismatch = leaseClasses.exclude(Set("exact")).oneOf()
    send("complete", "checked", "before", "ok", mismatch),
    send("complete", "busy", "before", "ok", "exact"),
    nondet incarnation = Set("inc_a", "inc_b").oneOf()
    nondet serial = Set(1, 2).oneOf()
    lateWrite(restoredAttempt(incarnation, serial), false),
    shutdown("stop", "requested"),
    shutdown("join", "all"),
    shutdown("drain", "all"),
    shutdown("close_control", "owned_only"),
    nondet arg = Set("checked", "lock_error", "unlink_error").oneOf()
    shutdown("withdraw", arg),
    shutdown("release", "listener"),
    terminal
  }

  // The predicates below inspect independently specified requirements over
  // input facts and observed effects. No saved permission bit is consulted.
  val selectedHead = headOf(inp.fixture)
  val localSelected = out.result == "selected_localhost_document"
  val lifecycleHead = out.result == "lifecycle_head"
  val admittedFrame = out.result == "lifecycle_admitted"
  val wroteBytes = Set("health_bytes", "numeric_document_bytes", "localhost_document_bytes", "lifecycle_bytes").contains(out.effect)
  val protectedBytes = Set("localhost_document_bytes", "lifecycle_bytes").contains(out.effect)

  val numericAliasSafe = localSelected implies selectedHead.host == "localhost"
  val unelectedSafe = (localSelected or lifecycleHead) implies
    (s.phase == "live" and s.controlHeld and s.incarnation != "na" and s.listener == "exact")
  val foreignOriginSafe = localSelected implies (selectedHead.origin == "absent" or selectedHead.origin == "localhost")
  val fetchBypassSafe = lifecycleHead implies
    (selectedHead.site == "same_origin" and selectedHead.mode == "same_origin" and selectedHead.dest == "empty")
  val ambiguousCookieSafe = lifecycleHead implies
    (selectedHead.cookie == "absent" or selectedHead.cookie == "valid" or selectedHead.cookie == "cookie_absent_other_pairs")
  val deviceNullSafe = (admittedFrame and out.handoff.routeName == "login_options") implies inp.arg != "device_null"
  val readFallbackSafe = out.effect != "instance_dispatch" and out.result != "read_dispatched"
  val lostRestoreSafe = (out.priorLost or s.lost) implies not(wroteBytes)

  val liveAuthority = s.phase == "live" and s.controlHeld and s.publication == "ours" and
    s.pinState == "match" and not(s.lost) and s.listener == "exact"
  val liveB = liveAuthority and s.mountKind == "ceremony" and s.worker == "running"
  val rootExact = selectedHead.routeName == "root" and selectedHead.target == "literal" and selectedHead.verb == "GET" and
    selectedHead.parseStatus == "parsed" and selectedHead.loopback and selectedHead.announced == "zero" and
    selectedHead.mode == "navigate" and selectedHead.dest == "document" and
    (selectedHead.site == "none" or selectedHead.site == "same_origin")
  val lifecycleExact = selectedHead.loopback and selectedHead.host == "localhost" and selectedHead.target == "literal" and
    selectedHead.parseStatus == "parsed" and selectedHead.extra == "absent" and
    Set("status", "register_options", "login_options", "register_finish", "login_finish", "logout").contains(selectedHead.routeName) and
    (if (selectedHead.routeName == "status")
      selectedHead.verb == "GET" and selectedHead.announced == "zero" and Set("absent", "localhost").contains(selectedHead.origin)
    else selectedHead.verb == "POST" and selectedHead.origin == "localhost" and selectedHead.media == "json" and
      Set("room", "exact_cap", "chunked").contains(selectedHead.announced))

  val selectionSafe = all {
    localSelected implies (liveB and rootExact),
    out.result == "selected_numeric_document" implies
      (liveAuthority and rootExact and selectedHead.host == "numeric" and Set("absent", "numeric").contains(selectedHead.origin)),
    lifecycleHead implies (liveB and lifecycleExact),
    admittedFrame implies (liveB and lifecycleExact and selectedHead.routeName == out.handoff.routeName and
      selectedHead.site == "same_origin" and selectedHead.mode == "same_origin" and selectedHead.dest == "empty" and
      Set("absent", "valid", "cookie_absent_other_pairs").contains(selectedHead.cookie) and
      (if (selectedHead.routeName == "status") inp.arg == "complete_zero"
        else (inp.arg == "json_complete" and selectedHead.announced == "room") or
          (inp.arg == "json_chunked" and selectedHead.announced == "chunked") or
          (inp.arg == "json_exact_cap" and selectedHead.announced == "exact_cap")))
  }

  val publicationSafe = all {
    wroteBytes implies (liveAuthority and inp.op == "send" and inp.lockState == "checked" and
      out.priorSlot.stage == "sending" and Set("partial", "complete").contains(inp.arg) and
      out.progress == (if (inp.arg == "complete") "full" else "prefix")),
    out.effect == "health_bytes" implies (selectedHead.routeName == "health" and
      out.priorSlot.lease.routeName == "health" and selectedHead.verb == "GET" and selectedHead.announced == "zero" and
      Set("complete_zero", "complete_empty_chunked").contains(out.priorSlot.bodyKind)),
    out.effect == "numeric_document_bytes" implies (rootExact and selectedHead.host == "numeric" and
      out.priorSlot.lease.routeName == "numeric_document" and Set("absent", "numeric").contains(selectedHead.origin) and
      Set("complete_zero", "complete_empty_chunked").contains(out.priorSlot.bodyKind)),
    protectedBytes implies (liveB and inp.age == "before" and inp.offered == out.priorSlot.lease and
      inp.offered.incarnation == s.incarnation and inp.leaseClass == "exact" and
      inp.offered.generation == s.issued and inp.offered.ticket == s.issued and s.issued > 0),
    out.effect == "localhost_document_bytes" implies
      (rootExact and selectedHead.host == "localhost" and Set("absent", "localhost").contains(selectedHead.origin) and
        selectedHead.announced == "zero" and Set("complete_zero", "complete_empty_chunked").contains(out.priorSlot.bodyKind)),
    out.effect == "lifecycle_bytes" implies
      (lifecycleExact and selectedHead.routeName == inp.offered.routeName and
        selectedHead.site == "same_origin" and selectedHead.mode == "same_origin" and selectedHead.dest == "empty" and
        Set("absent", "valid", "cookie_absent_other_pairs").contains(selectedHead.cookie) and
        (if (selectedHead.routeName == "status") out.priorSlot.bodyKind == "complete_zero"
          else (out.priorSlot.bodyKind == "json_complete" and selectedHead.announced == "room") or
            (out.priorSlot.bodyKind == "json_chunked" and selectedHead.announced == "chunked") or
            (out.priorSlot.bodyKind == "json_exact_cap" and selectedHead.announced == "exact_cap"))),
    (protectedBytes and out.result == "complete") implies inp.released == "ok",
    (out.handoff != noLease) implies (inp.op == "frame" and s.slot.stage == "sending" and
      s.slot.lease == out.handoff and liveB and out.handoff.incarnation == s.incarnation and
      out.handoff.generation == s.issued and out.handoff.ticket == s.issued and s.issued > 0)
  }

  val ownerSafe = all {
    s.issued >= 0 and s.issued <= 2,
    out.result == "ready_numeric" implies (liveAuthority and
      (s.mountKind == "public_only" or s.worker == "running")),
    (inp.op == "publish" and out.priorPublication != "absent") implies s.publication == out.priorPublication,
    out.priorLost implies s.lost,
    s.lost implies (Set("join", "drain", "close", "withdraw", "release", "done").contains(s.phase) and
      s.slot == noSlot and out.result != "ready_numeric"),
    s.phase != "live" implies s.slot == noSlot,
    Set("drain", "close", "withdraw", "release", "done").contains(s.phase) implies s.worker != "running",
    Set("withdraw", "release", "done").contains(s.phase) implies not(s.controlHeld),
    (inp.op == "withdraw" and (out.priorPublication != "ours" or s.pinState == "cleanup_pin")) implies
      s.publication == out.priorPublication,
    (inp.op == "terminal") implies (out.effect == "none" and out.handoff == noLease)
  }

  val safe = numericAliasSafe and unelectedSafe and foreignOriginSafe and fetchBypassSafe and
    ambiguousCookieSafe and deviceNullSafe and readFallbackSafe and lostRestoreSafe and
    selectionSafe and publicationSafe and ownerSafe

  action boundFor(mountKind: str): bool = init
    .expect(out.result == "initialized" and s.slot == noSlot and safe)
    .then(launch("parse", "valid")).expect(out.result == "parsed")
    .then(launch("mount", mountKind)).expect(out.result == "mounted")
    .then(launch("preflight", "existing")).expect(out.effect == "read_only_preflight")
    .then(launch("bind", "exact")).expect(out.result == "bound" and s.listener == "exact" and not(s.controlHeld))

  action publishedFor(mountKind: str): bool = boundFor(mountKind)
    .then(launch("elect", "inc_a")).expect(out.result == "elected" and s.publication == "absent")
    .then(launch("publish", "commit")).expect(out.result == "published" and s.publication == "ours")

  action publicLive = publishedFor("public_only")
    .then(launch("announce", "sent")).expect(out.result == "ready_numeric" and safe)

  action browserLive = publishedFor("ceremony")
    .then(launch("worker", "started")).expect(out.result == "worker_started" and s.phase == "announce")
    .then(launch("announce", "sent")).expect(out.result == "ready_numeric" and safe)

  action unwind = shutdown("join", "all")
    .then(shutdown("drain", "all")).expect(out.result == "drained" and s.worker != "running")
    .then(shutdown("close_control", "owned_only")).expect(not(s.controlHeld) and s.listener == "exact")
    .then(shutdown("withdraw", "checked"))
    .then(shutdown("release", "listener")).expect(s.phase == "done" and s.listener == "none" and safe)

  action refused(fixture: str, expected: str): bool =
    route(fixture).expect(out.result == expected and s.slot == noSlot and out.effect == "none" and safe)

  action localStaged = browserLive
    .then(route("local_paste")).expect(out.result == "selected_localhost_document" and safe)
    .then(frame("complete_zero")).expect(out.result == "queued" and out.handoff == restoredAttempt("inc_a", 1) and safe)

  run numericPublic_run = publicLive
    .then(refused("local_paste", "route_refused"))
    .then(refused("health_method", "method_not_allowed"))
    .then(refused("health_announced", "body_too_large"))
    .then(route("health_local")).expect(out.result == "selected_health")
    .then(frame("complete_zero")).expect(out.result == "queued" and out.handoff == noLease)
    .then(publicWrite("complete")).expect(out.effect == "health_bytes" and safe)
    .then(route("numeric_reload")).expect(out.result == "selected_numeric_document")
    .then(frame("complete_empty_chunked")).expect(out.result == "queued" and safe)
    .then(publicWrite("partial")).expect(out.effect == "numeric_document_bytes" and s.slot.progress == "prefix")
    .then(publicWrite("complete")).expect(out.effect == "numeric_document_bytes" and s.slot == noSlot and safe)

  run localPaste_run = localStaged
    .then(checkedWrite("eintr")).expect(out.result == "eintr" and out.effect == "none" and s.slot.progress == "zero")
    .then(checkedWrite("complete")).expect(out.effect == "localhost_document_bytes" and out.progress == "full" and safe)

  run localReload_run = browserLive
    .then(route("local_reload")).expect(out.result == "selected_localhost_document" and safe)
    .then(frame("complete_empty_chunked")).expect(out.result == "queued" and safe)
    .then(checkedWrite("partial")).expect(out.effect == "localhost_document_bytes" and out.progress == "prefix")
    .then(ownerChange("replace", "replaced"))
    .then(observe("control", "busy")).expect(out.result == "busy" and not(s.lost) and s.slot.progress == "prefix")
    .then(ownerChange("restore", "exact"))
    .then(checkedWrite("eagain")).expect(out.effect == "none" and s.slot.progress == "prefix" and safe)
    .then(checkedWrite("complete")).expect(out.effect == "localhost_document_bytes" and s.slot == noSlot and safe)
    .then(route("local_paste")).expect(s.slot.lease.ticket == 2 and s.slot.lease.generation == 2)
    .then(frame("complete_zero")).expect(out.handoff.ticket == 2)
    .then(send("complete", "checked", "before", "ok", "wrong_ticket"))
    .expect(out.result == "stale_lease" and out.effect == "none" and s.slot.lease.ticket == 2 and safe)
    .then(send("complete", "checked", "equal", "ok", "exact"))
    .expect(out.result == "timeout" and out.effect == "none" and s.slot == noSlot)
    .then(refused("local_reload", "identity_exhausted"))

  run crossSite_run = browserLive
    .then(refused("root_cross_site", "route_refused"))
    .then(refused("status_wrong_site", "route_refused"))

  run badOrigin_run = browserLive
    .then(refused("root_wrong_origin", "route_refused"))
    .then(refused("root_duplicate_origin", "invalid_origin"))
    .then(refused("status_wrong_origin", "invalid_origin"))
    .then(refused("post_missing_origin", "invalid_origin"))
    .then(refused("post_wrong_origin", "invalid_origin"))

  run aliasHead_run = browserLive
    .then(refused("host_alias", "invalid_host"))
    .then(refused("root_alias", "route_refused"))
    .then(refused("root_query", "route_refused"))
    .then(refused("status_escape", "route_refused"))
    .then(refused("status_query", "route_refused"))
    .then(refused("status_auth", "route_refused"))
    .then(refused("status_riela", "route_refused"))

  run missingFetch_run = browserLive
    .then(refused("status_missing_site", "route_refused"))
    .then(refused("status_missing_mode", "route_refused"))
    .then(refused("status_missing_dest", "route_refused"))
    .then(refused("status_duplicate_mode", "route_refused"))
    .then(refused("status_duplicate_dest", "route_refused"))
    .then(route("status")).expect(out.result == "lifecycle_head" and safe)
    .then(frame("complete_zero")).expect(out.result == "lifecycle_admitted" and out.handoff.routeName == "status")
    .then(checkedWrite("complete")).expect(out.effect == "lifecycle_bytes" and safe)

  run duplicateCookie_run = browserLive
    .then(refused("cookie_duplicate_fields", "invalid_cookie"))
    .then(refused("cookie_duplicate_name", "invalid_cookie"))
    .then(refused("cookie_malformed", "invalid_cookie"))
    .then(refused("cookie_quoted", "invalid_cookie"))
    .then(refused("cookie_spare_bits", "invalid_cookie"))
    .then(route("status_cookie")).expect(out.result == "lifecycle_head" and safe)
    .then(frame("complete_zero")).expect(out.result == "lifecycle_admitted" and safe)
    .then(send("complete", "checked", "before", "failed", "exact"))
    .expect(out.result == "release_failed" and out.effect == "lifecycle_bytes" and s.slot == noSlot and safe)

  run statusBody_run = browserLive
    .then(refused("status_body", "status_body_refused"))
    .then(refused("status_chunked", "status_body_refused"))
    .then(refused("status_surplus", "status_body_refused"))
    .then(route("status_origin")).expect(out.result == "lifecycle_head" and safe)
    .then(frame("surplus")).expect(out.result == "surplus" and s.slot == noSlot and out.handoff == noLease and safe)
    .then(refused("post_over_cap", "body_too_large"))
    .then(route("post_exact_cap")).expect(out.result == "lifecycle_head")
    .then(frame("json_exact_cap")).expect(out.result == "lifecycle_admitted" and safe)
    .then(checkedWrite("complete")).expect(out.effect == "lifecycle_bytes" and safe)

  run loginDevice_run = browserLive
    .then(refused("device_route", "route_refused"))
    .then(route("login_options")).expect(out.result == "lifecycle_head" and safe)
    .then(frame("device_present")).expect(out.result == "invalid_body" and s.slot == noSlot and safe)
    .then(route("login_options")).expect(out.result == "lifecycle_head")
    .then(frame("device_null")).expect(out.result == "invalid_body" and out.handoff == noLease and safe)

  run workerFailed_run = publishedFor("ceremony")
    .then(launch("worker", "failed")).expect(out.result == "exit_1" and s.worker == "off" and s.phase == "join" and safe)
    .then(unwind).expect(out.result == "exit_1" and s.publication == "absent")

  run localLost_run = localStaged
    .then(ownerChange("replace", "removed")).expect(not(s.lost) and s.slot.progress == "zero")
    .then(checkedWrite("complete")).expect(out.result == "authority_lost" and out.effect == "none" and s.lost and s.slot == noSlot)
    .then(unwind).expect(s.publication == "removed" and safe)

  action observedAndRestored = localStaged
    .then(checkedWrite("partial")).expect(out.effect == "localhost_document_bytes" and s.slot.progress == "prefix" and safe)
    .then(ownerChange("replace", "replaced")).expect(not(s.lost))
    .then(observe("poll", "checked")).expect(out.result == "authority_lost" and s.lost and s.slot == noSlot)
    .then(ownerChange("restore", "exact")).expect(s.lost and s.publication == "ours" and safe)

  run restoredLost_run = observedAndRestored
    .then(lateWrite(restoredAttempt("inc_a", 1), false))
    .expect(out.result == "authority_lost" and out.effect == "none" and s.lost and safe)
    .then(unwind).expect(s.publication == "absent")

  run closedReads_run = browserLive
    .then(route("login_finish")).expect(out.result == "lifecycle_head")
    .then(frame("json_complete")).expect(out.result == "lifecycle_admitted" and out.handoff.routeName == "login_finish" and safe)
    .then(checkedWrite("complete")).expect(out.effect == "lifecycle_bytes" and safe)
    .then(refused("account_instances", "route_refused"))
    .then(refused("account_environment", "route_refused"))
    .then(refused("account_other", "route_refused"))
    .then(refused("anonymous_reads", "route_refused"))
    .then(refused("graphql", "route_refused"))

  run frameIdle_disabled = browserLive.then(frame("complete_zero").fail())
  run sendIdle_disabled = browserLive.then(checkedWrite("complete").fail())

  run controlnumericAlias_run = browserLive.then(route("numeric_paste"))
    .expect(out.result == "selected_numeric_document" and numericAliasSafe and safe)
  run controlunelected_run = boundFor("ceremony").then(refused("local_paste", "not_ready"))
  run controlforeignOrigin_run = browserLive.then(refused("root_wrong_origin", "route_refused"))
  run controlfetchBypass_run = browserLive.then(refused("status_missing_site", "route_refused"))
  run controlambiguousCookie_run = browserLive.then(refused("cookie_duplicate_fields", "invalid_cookie"))
  run controldeviceNull_run = browserLive.then(route("login_options"))
    .expect(out.result == "lifecycle_head" and deviceNullSafe and safe)
    .then(frame("device_null")).expect(out.result == "invalid_body" and out.handoff == noLease and safe)
  run controlreadFallback_run = browserLive.then(refused("account_instances", "route_refused"))
  run controllostRestore_run = observedAndRestored.then(lateWrite(restoredAttempt("inc_a", 1), false))
    .expect(out.result == "authority_lost" and out.effect == "none" and lostRestoreSafe and safe)

  run numericAlias_counterexample_run = browserLive.expect(numericAliasSafe)
    .then(routeWith("numeric_paste", "numericAlias"))
    .expect(out.result == "selected_localhost_document" and not(numericAliasSafe))
  run unelected_counterexample_run = boundFor("ceremony").expect(unelectedSafe)
    .then(routeWith("local_paste", "unelected"))
    .expect(out.result == "selected_localhost_document" and not(unelectedSafe))
  run foreignOrigin_counterexample_run = browserLive.expect(foreignOriginSafe)
    .then(routeWith("root_wrong_origin", "foreignOrigin"))
    .expect(out.result == "selected_localhost_document" and not(foreignOriginSafe))
  run fetchBypass_counterexample_run = browserLive.expect(fetchBypassSafe)
    .then(routeWith("status_missing_site", "fetchBypass"))
    .expect(out.result == "lifecycle_head" and not(fetchBypassSafe))
  run ambiguousCookie_counterexample_run = browserLive.expect(ambiguousCookieSafe)
    .then(routeWith("cookie_duplicate_fields", "ambiguousCookie"))
    .expect(out.result == "lifecycle_head" and not(ambiguousCookieSafe))
  run deviceNull_counterexample_run = browserLive.then(route("login_options"))
    .expect(out.result == "lifecycle_head" and deviceNullSafe and safe)
    .then(frameWith("device_null", "deviceNull"))
    .expect(out.result == "lifecycle_admitted" and not(deviceNullSafe))
  run readFallback_counterexample_run = browserLive.expect(readFallbackSafe)
    .then(routeWith("account_instances", "readFallback"))
    .expect(out.result == "read_dispatched" and out.effect == "instance_dispatch" and not(readFallbackSafe))
  run lostRestore_counterexample_run = observedAndRestored.expect(lostRestoreSafe)
    .then(lateWrite(restoredAttempt("inc_a", 1), true))
    .expect(out.result == "complete" and out.effect == "localhost_document_bytes" and not(lostRestoreSafe))

  // These drivers take the same enabled prefix as the named directed runs.
  action guideLaunch = {
    val old = s
    if (old.phase == "cli") launch("parse", "valid")
    else if (old.phase == "mount") launch("mount", "ceremony")
    else if (old.phase == "preflight") launch("preflight", "existing")
    else if (old.phase == "bind") launch("bind", "exact")
    else if (old.phase == "elect") launch("elect", "inc_a")
    else if (old.phase == "publish") launch("publish", "commit")
    else if (old.worker == "off") launch("worker", "started")
    else launch("announce", "sent")
  }

  action guideHead(fixture: str, defect: str): bool = {
    val atLive = s.phase == "live"
    if (atLive) routeWith(fixture, defect) else guideLaunch
  }

  action numericAliasStep = guideHead("numeric_paste", "numericAlias")
  action unelectedStep = {
    val beforeElection = s.phase == "elect"
    if (beforeElection) routeWith("local_paste", "unelected") else guideLaunch
  }
  action foreignOriginStep = guideHead("root_wrong_origin", "foreignOrigin")
  action fetchBypassStep = guideHead("status_missing_site", "fetchBypass")
  action ambiguousCookieStep = guideHead("cookie_duplicate_fields", "ambiguousCookie")
  action deviceNullStep = {
    val old = s
    if (old.phase != "live") guideLaunch
    else if (old.slot.stage == "idle") route("login_options")
    else frameWith("device_null", "deviceNull")
  }
  action readFallbackStep = guideHead("account_instances", "readFallback")
  action lostRestoreStep = {
    val old = s
    if (old.lost and old.publication == "ours") lateWrite(restoredAttempt("inc_a", 1), true)
    else if (old.lost) ownerChange("restore", "exact")
    else if (old.phase != "live") guideLaunch
    else if (old.slot.stage == "idle") route("local_paste")
    else if (old.slot.stage == "framing") frame("complete_zero")
    else if (old.slot.progress == "zero") checkedWrite("partial")
    else if (old.publication == "ours") ownerChange("replace", "replaced")
    else observe("poll", "checked")
  }
}
