// Slice A of docs/migration/browser-account-session.md.
// Invariant: readiness belongs to one elected IPv4 loopback listener at the
// exact canonical localhost origin. Neither launch nor service mounts or
// dispatches protected work. Observed authority loss is permanent for this
// incarnation, including queued public output. Cleanup preserves competitors.
module account {
  type Launch = {
    phase: str,
    origin: str,
    mixed: bool,
    listener: str,
    control: bool,
    record: str,
    pins: str,
    lost: bool,
    failed: bool,
    slot: str,
  }
  type Input = { op: str, arg: str, host: str }

  var s: Launch
  var inp: Input
  var result: str
  var effect: str
  var wasLost: bool
  var priorRecord: str

  pure val cold: Launch = {
    phase: "cli", origin: "none", mixed: false, listener: "none", control: false,
    record: "absent", pins: "match", lost: false, failed: false, slot: "empty",
  }

  pure val parseErrors = Set(
    "before_snapshot", "client_mix", "quota_mix", "duplicate", "attached",
    "unknown", "partial", "alias", "wildcard", "help_mix", "future_bracket",
    "old_mount_flag", "implicit_environment", "port_zero", "port_eighty",
    "port_leading_zero", "port_nondigit", "port_out_of_range",
    "numeric_origin", "origin_case", "origin_scheme", "origin_missing_port",
    "origin_wrong_port", "origin_extra",
  )
  pure val mountConflicts = Set(
    "store", "grant", "writer", "workers", "settings", "configuration",
    "editor", "ordinary_console", "ordinary_auth", "device", "graphql", "process_read",
  )
  pure val preflightErrors = Set(
    "relative_root", "missing_root", "linked_path", "wrong_owner", "directory_mode",
    "file_type", "file_mode", "file_links", "acl_present", "acl_error",
    "equal_home", "inside_home", "contains_home", "intended_home_overlap",
    "bad_credentials", "incompatible_store", "root_pin_before", "root_pin_after",
    "origin_round_trip",
  )
  pure val pinInputs = Set(
    "match", "control_directory", "control_lock", "control_socket",
    "control_authority", "state_directory", "publication_lock", "published_file",
    "publication_live",
  )
  pure val publicHosts = Set("numeric", "localhost")
  pure val deniedRoutes = Set(
    "overview", "bootstrap", "anonymous_reads", "writes", "graphql",
    "auth_lifecycle", "device", "account_instances", "account_environment",
    "account_other", "settings", "workers", "editor", "unknown", "reserved",
  )
  pure val headErrors = Set(
    "invalid_head", "too_many_headers", "invalid_host", "invalid_path",
    "invalid_origin", "invalid_csrf", "invalid_profile", "invalid_bearer",
    "media_type", "body_too_large", "method_not_allowed",
  )
  pure val navigationRefusals = Set(
    "root_wrong_origin", "root_query", "root_alias", "root_wrong_method",
    "root_missing_fetch", "root_duplicate_fetch", "root_wrong_mode",
    "root_wrong_destination", "root_cross_site", "root_unmounted",
  )

  action init = all {
    s' = cold,
    inp' = { op: "init", arg: "none", host: "none" },
    result' = "initialized",
    effect' = "none",
    wasLost' = false,
    priorRecord' = "absent",
  }

  action record(afterLaunch: Launch, op: str, arg: str, host: str, outcome: str, emitted: str): bool = all {
    s' = afterLaunch,
    inp' = { op: op, arg: arg, host: host },
    result' = outcome,
    effect' = emitted,
    wasLost' = s.lost,
    priorRecord' = if (op == "publish" or op == "unpublish") s.record else "absent",
  }

  // Inputs are classifications of the full tail after applying entry
  // precedence. The outside modes hand off without entering the A launch.
  action parseWithAlias(arg: str, acceptNumeric: bool): bool = all {
    s.phase == "cli",
    if (arg == "valid" or (acceptNumeric and arg == "numeric_origin"))
      record(s.with("phase", "mount").with("origin", arg), "parse", arg, "none", "parsed", "none")
    else if (Set("ordinary", "client", "quota", "nonleading").contains(arg))
      record(s.with("phase", "outside"), "parse", arg, "none", "handoff", "none")
    else
      record(s.with("phase", "done"), "parse", arg, "none",
        if (arg == "help") "help" else "exit_2", "none"),
  }

  action parse(arg: str): bool = parseWithAlias(arg, false)

  action mountWithConflict(arg: str, allowMixed: bool): bool = all {
    s.phase == "mount",
    if (arg == "isolated" or allowMixed)
      record(s.with("phase", "preflight").with("mixed", arg != "isolated"),
        "mount", arg, "none", if (arg == "isolated") "mounted_public_only" else "mounted_mixed", "none")
    else
      record(s.with("phase", "done"), "mount", arg, "none", "exit_2", "none"),
  }

  action mount(arg: str): bool = mountWithConflict(arg, false)

  // "absent" means an existing root with no credentials image. It does not
  // mean a missing root. Home setup still has a post-creation check at elect.
  action preflight(arg: str): bool = all {
    s.phase == "preflight",
    if (Set("existing", "absent", "home_initially_absent").contains(arg))
      record(s.with("phase", "bind"), "preflight", arg, "none", "checked", "read_only_preflight")
    else
      record(s.with("phase", "done"), "preflight", arg, "none", "exit_1", "none"),
  }

  pure def draining(launch: Launch): Launch =
    launch.with("phase", "drain").with("slot", "empty")

  pure def startupFailure(launch: Launch): Launch = draining(launch).with("failed", true)

  action bindWithMismatch(arg: str, acceptMismatch: bool): bool = all {
    s.phase == "bind",
    if (arg == "exact" or (acceptMismatch and arg == "wrong_port"))
      record(s.with("phase", "elect").with("listener", arg), "bind", arg, "none", "bound", "none")
    else if (arg == "conflict" or arg == "listen_error")
      record(s.with("phase", "done"), "bind", arg, "none", "exit_1", "none")
    else
      record(startupFailure(s.with("listener", arg)), "bind", arg, "none", "exit_1", "none"),
  }

  action bind(arg: str): bool = bindWithMismatch(arg, false)

  action elect(arg: str): bool = all {
    s.phase == "elect",
    // A root or scope check can fail even after a successful bind. For a
    // partial control acquisition, "control_error" includes its local unwind.
    if (arg == "acquired")
      record(s.with("phase", "publish").with("control", true), "elect", arg, "none", "elected", "none")
    else
      record(startupFailure(s), "elect", arg, "none", "exit_1", "none"),
  }

  // Separate current record equality from the path checks needed to safely
  // remove it. A failed observation and a busy try-lock are distinct.
  pure def pinClass(arg: str): str =
    if (Set("state_directory", "publication_lock", "published_file").contains(arg)) "cleanup_pin"
    else if (arg == "match") "match"
    else "authority"

  pure def lostAuthority(launch: Launch): Launch =
    draining(launch).with("lost", true).with("failed", launch.failed or launch.phase != "live")

  action publishWithOverwrite(arg: str, allowOverwrite: bool): bool = all {
    s.phase == "publish",
    if (s.pins != "match")
      record(lostAuthority(s), "publish", arg, "none", "exit_1", "none")
    else if (arg == "commit" and (s.record == "absent" or allowOverwrite))
      record(s.with("phase", "announce").with("record", "ours"),
        "publish", arg, "none", "published", "none")
    else
      record(startupFailure(s), "publish", arg, "none", "exit_1", "none"),
  }

  action publish(arg: str): bool = publishWithOverwrite(arg, false)

  pure def livePublication(launch: Launch): bool =
    launch.record == "ours" and launch.pins == "match"

  action announceWithChecks(arg: str, early: bool, ignoreStale: bool): bool = all {
    s.phase == "announce" or (early and s.phase == "publish"),
    if (not(livePublication(s)) and not(early or ignoreStale))
      record(lostAuthority(s), "announce", arg, "none", "exit_1", "none")
    else if (arg == "sent")
      record(s.with("phase", "live"), "announce", arg, "none", "ready_numeric", "none")
    else
      record(startupFailure(s), "announce", arg, "none", "exit_1", "none"),
  }

  action announce(arg: str): bool = announceWithChecks(arg, false, false)

  // External replacement and restoration do not themselves observe loss.
  // Only a successful local publication creates a record eligible to restore.
  // While elected and before publish, "compete" is a stale or competing file.
  action compete: bool = all {
    s.phase == "publish" or s.phase == "drain" or s.phase == "unpublish",
    s.record == "absent",
    record(s.with("record", "foreign"), "compete", "file", "none", "changed", "none"),
  }

  action withdraw: bool = all {
    Set("publish", "drain", "close", "unpublish").contains(s.phase),
    s.record == "foreign",
    record(s.with("record", "absent"), "withdraw", "file", "none", "changed", "none"),
  }

  action replace(arg: str): bool = all {
    Set("announce", "live", "drain", "close", "unpublish").contains(s.phase),
    Set("ours", "replaced", "removed").contains(s.record),
    record(s.with("record", arg), "replace", arg, "none", "changed", "none"),
  }

  action restoreWithRecovery(recoverLost: bool): bool = all {
    Set("announce", "live", "drain", "close", "unpublish").contains(s.phase),
    Set("replaced", "removed").contains(s.record),
    val restored = s.with("record", "ours")
    record(if (recoverLost and s.lost) restored.with("phase", "live") else restored,
      "restore", "record", "none", "restored", "none"),
  }

  action restore: bool = restoreWithRecovery(false)

  action pins(arg: str): bool = all {
    Set("publish", "announce", "live", "drain", "close", "unpublish").contains(s.phase),
    record(s.with("pins", pinClass(arg)), "pins", arg, "none", "changed", "none"),
  }

  pure val frameSlots = Set("frame_health", "frame_document")
  pure val sendSlots = Set("send_health", "send_document", "continue_health", "continue_document")

  // One slot stands for any admitted public connection. An observation of
  // loss clears it even when detected on another path, such as private control.
  action observe(op: str, lock: str): bool = all {
    s.phase == "live",
    if (op == "route_lock") s.slot == "empty"
    else if (op == "frame_lock") frameSlots.contains(s.slot)
    else if (op == "send_lock") sendSlots.contains(s.slot)
    else Set("poll", "control").contains(op),
    if (s.pins != "match")
      record(lostAuthority(s), op, lock, "none", "authority_lost", "none")
    else if (lock == "busy")
      record(if (op == "frame_lock" or op == "send_lock") s.with("slot", "empty") else s,
        op, lock, "none", "busy", "none")
    else if (s.record != "ours")
      record(lostAuthority(s), op, lock, "none", "authority_lost", "none")
    else
      record(s, op, lock, "none", "current", "none"),
  }

  pure val documentHeads = Set("root_absent_origin", "root_matching_origin")

  action routeWithFallback(arg: str, host: str, allowLocalhost: bool, allowProtected: bool): bool = all {
    s.phase == "live" and s.slot == "empty",
    if (not(livePublication(s)))
      record(lostAuthority(s), "route", arg, host, "authority_lost", "none")
    else if (headErrors.contains(arg))
      record(s, "route", arg, host, arg, "none")
    else if (arg == "health")
      record(s.with("slot", "frame_health"), "route", arg, host, "selected_health", "none")
    else if (documentHeads.contains(arg) and (host == "numeric" or allowLocalhost))
      record(s.with("slot", "frame_document"), "route", arg, host,
        if (host == "localhost") "selected_localhost_document" else "selected_numeric_document", "none")
    else if (allowProtected and deniedRoutes.contains(arg))
      record(s, "route", arg, host, "dispatched", "protected_dispatch")
    else
      record(s, "route", arg, host, "route_refused", "none"),
  }

  action route(arg: str, host: str): bool = routeWithFallback(arg, host, false, false)

  action frame(arg: str): bool = all {
    s.phase == "live",
    frameSlots.contains(s.slot),
    if (not(livePublication(s)))
      record(lostAuthority(s), "frame", arg, "none", "authority_lost", "none")
    else if (Set("complete_zero", "complete_empty_chunked").contains(arg))
      record(s.with("slot", if (s.slot == "frame_health") "send_health" else "send_document"),
        "frame", arg, "none", "queued", "none")
    else
      record(s.with("slot", "empty"), "frame", arg, "none", arg, "none"),
  }

  action sendWithStale(arg: str, ignoreStale: bool): bool = all {
    s.phase == "live",
    sendSlots.contains(s.slot),
    if (not(livePublication(s)) and not(ignoreStale))
      record(lostAuthority(s), "send", arg, "none", "authority_lost", "none")
    else if (arg == "timeout" or arg == "send_error")
      record(s.with("slot", "empty"), "send", arg, "none", arg, "none")
    else {
      val health = Set("send_health", "continue_health").contains(s.slot)
      val afterSend = if (arg == "partial") (if (health) "continue_health" else "continue_document") else "empty"
      record(s.with("slot", afterSend), "send", arg, "none", arg,
        if (health) "health_bytes" else "numeric_document_bytes")
    },
  }

  action send(arg: str): bool = sendWithStale(arg, false)

  action stop: bool = all {
    Set("announce", "live").contains(s.phase),
    record(draining(s), "stop", "requested", "none", "stopping", "none"),
  }

  action drain: bool = all {
    s.phase == "drain",
    record(s.with("phase", "close"), "drain", "all", "none", "drained", "none"),
  }

  action closeControl: bool = all {
    s.phase == "close",
    record(s.with("phase", "unpublish").with("control", false),
      "close_control", "owned_only", "none", "control_closed", "none"),
  }

  action unpublish(arg: str): bool = all {
    s.phase == "unpublish",
    val ownsRecord = s.record == "ours" and s.pins != "cleanup_pin"
    val publishedHere = Set("ours", "replaced", "removed").contains(s.record)
    val failed = publishedHere and (arg == "lock_error" or (ownsRecord and arg == "unlink_error"))
    val remove = ownsRecord and not(failed)
    record(s.with("phase", "release").with("failed", s.failed or failed)
      .with("record", if (remove) "absent" else s.record),
      "unpublish", arg, "none",
      if (remove) "removed_ours" else if (failed) "cleanup_error" else "left_intact", "none"),
  }

  action release: bool = all {
    s.phase == "release",
    record(s.with("phase", "done").with("listener", "none"),
      "release", "listener", "none", if (s.failed) "exit_1" else "exit_0", "none"),
  }

  action step = any {
    nondet arg = parseErrors.union(Set("valid", "help", "ordinary", "client", "quota", "nonleading")).oneOf()
    parse(arg),
    nondet arg = mountConflicts.union(Set("isolated")).oneOf()
    mount(arg),
    nondet arg = preflightErrors.union(Set("existing", "absent", "home_initially_absent")).oneOf()
    preflight(arg),
    nondet arg = Set("exact", "wrong_port", "wrong_address", "wrong_family", "endpoint_error",
      "nonblocking_error", "conflict", "listen_error").oneOf()
    bind(arg),
    nondet arg = Set("acquired", "scope_error", "home_recheck", "control_busy",
      "stale_socket", "control_error", "incarnation_error").oneOf()
    elect(arg),
    nondet arg = Set("commit", "lock_error", "write_error").oneOf()
    publish(arg),
    nondet arg = Set("sent", "write_error").oneOf()
    announce(arg),
    compete,
    withdraw,
    nondet arg = Set("replaced", "removed").oneOf()
    replace(arg),
    restore,
    nondet arg = pinInputs.oneOf()
    pins(arg),
    nondet op = Set("poll", "control").oneOf()
    nondet arg = Set("checked", "busy").oneOf()
    observe(op, arg),
    nondet op = Set("route_lock", "frame_lock", "send_lock").oneOf()
    observe(op, "busy"),
    nondet arg = deniedRoutes.union(headErrors).union(navigationRefusals)
      .union(documentHeads).union(Set("health")).oneOf()
    nondet host = publicHosts.oneOf()
    route(arg, host),
    nondet arg = Set("complete_zero", "complete_empty_chunked", "invalid_frame", "body_too_large",
      "surplus", "timeout", "interrupted").oneOf()
    frame(arg),
    nondet arg = Set("complete", "partial", "timeout", "send_error").oneOf()
    send(arg),
    stop,
    drain,
    closeControl,
    nondet arg = Set("checked", "lock_error", "unlink_error").oneOf()
    unpublish(arg),
    release,
    all {
      Set("outside", "done").contains(s.phase),
      record(s, "terminal", "none", "none", result, "none"),
    },
  }

  // Independently assert the externally visible cuts. In particular, an
  // unobserved replacement can coexist with phase live, but never with a
  // readiness announcement or a new send from this incarnation.
  val canonicalOrigin = result == "ready_numeric" implies s.origin == "valid"
  val exactBind = result == "ready_numeric" implies s.listener == "exact"
  val isolatedMount = result == "ready_numeric" implies not(s.mixed)
  val publishedBeforeReady = result == "ready_numeric" implies
    (s.phase == "live" and s.control and s.record != "absent")
  val currentAtReadiness = result == "ready_numeric" implies
    (s.record == "ours" and s.pins == "match")
  val noOverwrite = (inp.op == "publish" and priorRecord != "absent") implies
    (s.record == priorRecord and result != "published")
  val numericDocumentOnly = (inp.op == "route" and inp.host == "localhost") implies
    (result != "selected_numeric_document" and result != "selected_localhost_document" and
     s.slot != "frame_document")
  val publicOnly = all {
    Set("none", "read_only_preflight", "health_bytes", "numeric_document_bytes").contains(effect),
    (inp.op == "route" and deniedRoutes.contains(inp.arg)) implies
      (s.slot == "empty" and effect == "none" and Set("route_refused", "authority_lost").contains(result)),
  }
  val lossAbsorbing = all {
    wasLost implies s.lost,
    s.lost implies (Set("drain", "close", "unpublish", "release", "done").contains(s.phase) and
      s.slot == "empty" and result != "ready_numeric" and effect == "none"),
  }
  val currentAtSend = Set("health_bytes", "numeric_document_bytes").contains(effect) implies
    (inp.op == "send" and s.phase == "live" and s.control and
     s.record == "ours" and s.pins == "match" and not(s.lost))
  val cleanupSafe = all {
    (inp.op == "unpublish" and priorRecord != "ours") implies
      (s.record == priorRecord and result != "removed_ours"),
    (inp.op == "unpublish" and s.pins == "cleanup_pin") implies s.record == priorRecord,
    Set("publish", "announce", "live").contains(s.phase) implies (s.control and s.listener != "none"),
    s.phase != "live" implies s.slot == "empty",
    Set("unpublish", "release", "done").contains(s.phase) implies not(s.control),
    (inp.op == "unpublish" or s.phase == "release") implies s.listener != "none",
    s.phase == "done" implies s.listener == "none",
  }

  val safe = canonicalOrigin and exactBind and isolatedMount and publishedBeforeReady and
    currentAtReadiness and noOverwrite and numericDocumentOnly and publicOnly and
    lossAbsorbing and currentAtSend and cleanupSafe

  action admitted = init.then(parse("valid")).then(mount("isolated")).then(preflight("existing"))
  action bound = admitted.then(bind("exact"))
  action elected = bound.then(elect("acquired"))
  action published = elected.then(publish("commit"))
  action serving = published.then(announce("sent"))
  action shutdown = drain.then(closeControl).then(unpublish("checked")).then(release)
  action refusedRoute(arg: str, host: str): bool =
    route(arg, host).expect(result == "route_refused" and s.slot == "empty" and effect == "none")

  // Keep nominal witness names alphanumeric before _run for ITF replay.
  run publicLaunch_run = init
    .expect(s == cold and inp.op == "init" and result == "initialized" and safe)
    .then(parse("valid")).expect(result == "parsed" and safe)
    .then(mount("isolated")).expect(result == "mounted_public_only")
    .then(preflight("absent")).expect(effect == "read_only_preflight")
    .then(bind("exact")).expect(s.listener == "exact" and result == "bound")
    .then(elect("acquired")).expect(s.control and s.record == "absent")
    .then(publish("commit")).expect(s.record == "ours" and result == "published")
    .then(announce("sent")).expect(result == "ready_numeric" and safe)
    .then(route("health", "numeric")).then(frame("complete_zero")).then(send("complete"))
    .expect(effect == "health_bytes" and safe)
    .then(route("health", "localhost")).then(frame("complete_zero")).then(send("complete"))
    .expect(effect == "health_bytes" and safe)
    .then(route("root_absent_origin", "numeric")).expect(result == "selected_numeric_document")
    .then(frame("complete_empty_chunked")).then(send("partial"))
    .expect(effect == "numeric_document_bytes" and s.slot == "continue_document" and safe)
    .then(send("complete")).expect(effect == "numeric_document_bytes" and s.slot == "empty" and safe)
    .then(route("root_matching_origin", "numeric")).then(frame("complete_zero")).then(send("complete"))
    .expect(effect == "numeric_document_bytes" and safe)
    .then(stop).expect(s.phase == "drain" and s.control and s.listener == "exact")
    .then(drain).then(closeControl).expect(not(s.control) and s.listener == "exact" and s.record == "ours")
    .then(unpublish("checked")).expect(result == "removed_ours" and s.listener == "exact")
    .then(release).expect(result == "exit_0" and s.listener == "none" and safe)

  run ordinaryHandoff_run = init.then(parse("ordinary"))
    .expect(s.phase == "outside" and result == "handoff" and effect == "none" and safe)
  run clientHandoff_run = init.then(parse("client")).expect(s.phase == "outside" and safe)
  run quotaHandoff_run = init.then(parse("quota")).expect(s.phase == "outside" and safe)
  run nonleadingHandoff_run = init.then(parse("nonleading")).expect(s.phase == "outside" and safe)
  run help_run = init.then(parse("help")).expect(s.phase == "done" and result == "help" and effect == "none")
  run bracketRefused_run = init.then(parse("future_bracket")).expect(result == "exit_2" and safe)
  run mixedModesRefused_run = init.then(parse("quota_mix")).expect(result == "exit_2" and safe)
  run beforeSnapshotRefused_run = init.then(parse("before_snapshot")).expect(result == "exit_2" and safe)
  run environmentRefused_run = init.then(parse("implicit_environment")).expect(result == "exit_2" and safe)
  run numericOriginRefused_run = init.then(parse("numeric_origin")).expect(result == "exit_2" and safe)
  run mixedMountRefused_run = init.then(parse("valid")).then(mount("process_read"))
    .expect(result == "exit_2" and s.phase == "done" and effect == "none" and safe)

  action mounted = init.then(parse("valid")).then(mount("isolated"))
  run absentRootRefused_run = mounted.then(preflight("missing_root")).expect(result == "exit_1" and safe)
  run aclRefused_run = mounted.then(preflight("acl_error")).expect(result == "exit_1" and safe)
  run containmentRefused_run = mounted.then(preflight("inside_home")).expect(result == "exit_1" and safe)
  run pinRefused_run = mounted.then(preflight("root_pin_after")).expect(result == "exit_1" and safe)
  run homeRecheckRefused_run = mounted.then(preflight("home_initially_absent")).then(bind("exact"))
    .then(elect("home_recheck")).expect(result == "exit_1" and not(s.control) and safe)
    .then(shutdown).expect(result == "exit_1" and safe)
  run bindConflict_run = admitted.then(bind("conflict"))
    .expect(result == "exit_1" and s.listener == "none" and s.record == "absent" and safe)
  run wrongPort_run = admitted.then(bind("wrong_port"))
    .expect(result == "exit_1" and s.phase == "drain" and safe)
    .then(shutdown).expect(result == "exit_1" and safe)
  run controlConflict_run = bound.then(elect("control_busy"))
    .expect(result == "exit_1" and not(s.control) and safe)
    .then(shutdown).expect(result == "exit_1" and safe)
  run staleSocket_run = bound.then(elect("stale_socket"))
    .expect(result == "exit_1" and not(s.control) and safe)
    .then(shutdown).expect(result == "exit_1" and safe)
  run staleRecord_run = elected.then(compete).then(publish("commit"))
    .expect(result == "exit_1" and s.record == "foreign" and safe)
    .then(shutdown).expect(result == "exit_1" and s.record == "foreign" and safe)
  run beforeReadinessReplacement_run = published.then(replace("replaced")).then(announce("sent"))
    .expect(result == "exit_1" and s.lost and s.record == "replaced" and safe)
    .then(shutdown).expect(result == "exit_1" and s.record == "replaced" and safe)

  run framingRefused_run = serving
    .then(route("invalid_head", "numeric")).expect(result == "invalid_head" and s.slot == "empty")
    .then(route("body_too_large", "numeric")).expect(result == "body_too_large" and s.slot == "empty")
    .then(refusedRoute("root_query", "numeric")).then(refusedRoute("root_cross_site", "numeric"))
    .then(refusedRoute("root_wrong_origin", "numeric"))
    .then(route("root_absent_origin", "numeric")).then(frame("invalid_frame"))
    .expect(result == "invalid_frame" and s.slot == "empty" and effect == "none")
    .then(route("root_absent_origin", "numeric")).then(frame("surplus"))
    .expect(result == "surplus" and s.slot == "empty" and effect == "none" and safe)

  run localhostRefused_run = serving
    .then(refusedRoute("root_absent_origin", "localhost"))
    .then(refusedRoute("root_matching_origin", "localhost"))
    .expect(safe)

  run protectedNumericRefused_run = serving
    .then(refusedRoute("overview", "numeric")).then(refusedRoute("bootstrap", "numeric"))
    .then(refusedRoute("anonymous_reads", "numeric")).then(refusedRoute("writes", "numeric"))
    .then(refusedRoute("graphql", "numeric")).then(refusedRoute("auth_lifecycle", "numeric"))
    .then(refusedRoute("device", "numeric")).then(refusedRoute("account_instances", "numeric"))
    .then(refusedRoute("account_environment", "numeric")).then(refusedRoute("account_other", "numeric"))
    .then(refusedRoute("settings", "numeric")).then(refusedRoute("workers", "numeric"))
    .then(refusedRoute("editor", "numeric")).then(refusedRoute("reserved", "numeric"))
    .expect(safe)

  run protectedLocalhostRefused_run = serving
    .then(refusedRoute("overview", "localhost")).then(refusedRoute("bootstrap", "localhost"))
    .then(refusedRoute("anonymous_reads", "localhost")).then(refusedRoute("writes", "localhost"))
    .then(refusedRoute("graphql", "localhost")).then(refusedRoute("auth_lifecycle", "localhost"))
    .then(refusedRoute("device", "localhost")).then(refusedRoute("account_instances", "localhost"))
    .then(refusedRoute("account_environment", "localhost")).then(refusedRoute("account_other", "localhost"))
    .then(refusedRoute("settings", "localhost")).then(refusedRoute("workers", "localhost"))
    .then(refusedRoute("editor", "localhost")).then(refusedRoute("reserved", "localhost"))
    .expect(safe)

  run busyAttempt_run = serving.then(replace("removed")).then(observe("control", "busy"))
    .expect(result == "busy" and s.phase == "live" and not(s.lost) and safe)
    .then(restore).then(observe("control", "checked"))
    .expect(result == "current" and not(s.lost) and safe)

  run unobservedRestore_run = serving.then(replace("replaced")).then(restore)
    .then(route("health", "numeric")).then(frame("complete_zero")).then(send("complete"))
    .expect(effect == "health_bytes" and not(s.lost) and safe)

  action queued = serving.then(route("root_absent_origin", "numeric")).then(frame("complete_zero"))
  run routeLockBusy_run = serving.then(replace("removed")).then(observe("route_lock", "busy"))
    .expect(result == "busy" and s.slot == "empty" and s.record == "removed" and
      s.phase == "live" and not(s.lost) and effect == "none" and safe)
    .then(restore).then(route("health", "localhost")).then(frame("complete_zero")).then(send("complete"))
    .expect(effect == "health_bytes" and safe)

  run frameLockBusy_run = serving.then(route("health", "localhost"))
    .then(observe("frame_lock", "busy"))
    .expect(result == "busy" and s.slot == "empty" and not(s.lost) and effect == "none" and safe)
    .then(route("root_absent_origin", "numeric")).then(observe("frame_lock", "busy"))
    .expect(result == "busy" and s.slot == "empty" and not(s.lost) and effect == "none" and safe)

  run sendLockBusy_run = queued.then(observe("send_lock", "busy"))
    .expect(result == "busy" and s.slot == "empty" and not(s.lost) and effect == "none" and safe)
    .then(route("health", "numeric")).then(frame("complete_zero")).then(send("partial"))
    .expect(s.slot == "continue_health" and effect == "health_bytes" and safe)
    .then(observe("send_lock", "busy"))
    .expect(result == "busy" and s.slot == "empty" and not(s.lost) and effect == "none" and safe)

  // These checks attempt disabled actions. They do not supply replay events.
  run routeLockWhileQueued_disabled = queued.then(observe("route_lock", "busy").fail())
  run frameLockWhileIdle_disabled = serving.then(observe("frame_lock", "busy").fail())
  run frameLockWhileQueued_disabled = queued.then(observe("frame_lock", "busy").fail())
  run sendLockWhileIdle_disabled = serving.then(observe("send_lock", "busy").fail())
  run sendLockWhileFraming_disabled = serving.then(route("health", "numeric"))
    .then(observe("send_lock", "busy").fail())

  run observedRestore_run = queued.then(replace("replaced")).then(observe("control", "checked"))
    .expect(result == "authority_lost" and s.lost and s.slot == "empty" and safe)
    .then(restore).expect(s.record == "ours" and s.phase == "drain" and s.lost and safe)
    .then(shutdown).expect(s.phase == "done" and s.lost and s.record == "absent" and safe)

  run lossBeforeFirstSend_run = queued.then(pins("publication_live")).then(send("complete"))
    .expect(result == "authority_lost" and s.slot == "empty" and effect == "none" and safe)
    .then(pins("match")).expect(s.lost and s.phase == "drain" and safe)
    .then(shutdown).expect(s.phase == "done" and safe)

  run lossBeforeContinuation_run = queued.then(send("partial")).then(pins("control_socket"))
    .then(send("complete")).expect(s.lost and effect == "none" and safe)
    .then(pins("match")).then(shutdown).expect(s.phase == "done" and safe)

  run cleanupPinRefused_run = serving.then(stop).then(drain).then(closeControl)
    .then(pins("published_file")).then(unpublish("checked"))
    .expect(result == "left_intact" and s.record == "ours" and safe)
    .then(release).expect(s.phase == "done" and safe)

  run exactCleanupLeavesReplacement_run = serving.then(stop).then(drain).then(closeControl)
    .then(replace("replaced")).then(unpublish("checked"))
    .expect(result == "left_intact" and s.record == "replaced" and safe)
    .then(release).expect(s.phase == "done" and safe)

  // Guided Rust refutations begin at the ordinary init and follow the same
  // production actions, changing one check in each driver. The positive step
  // never selects these drivers. Each invariant is evaluated after every cut.
  action launchPrefix(originInput: str, mountInput: str, bindInput: str): bool =
    if (s.phase == "cli") parseWithAlias(originInput, originInput == "numeric_origin")
    else if (s.phase == "mount") mountWithConflict(mountInput, mountInput != "isolated")
    else if (s.phase == "preflight") preflight("existing")
    else if (s.phase == "bind") bindWithMismatch(bindInput, bindInput == "wrong_port")
    else elect("acquired")

  action normalPrefix: bool = launchPrefix("valid", "isolated", "exact")
  action finishLaunch: bool = if (s.phase == "publish") publish("commit") else announce("sent")

  action numericOriginStep: bool =
    if (Set("publish", "announce").contains(s.phase)) finishLaunch
    else launchPrefix("numeric_origin", "isolated", "exact")

  action wrongPortStep: bool =
    if (Set("publish", "announce").contains(s.phase)) finishLaunch
    else launchPrefix("valid", "isolated", "wrong_port")

  action mixedGrantStep: bool =
    if (Set("publish", "announce").contains(s.phase)) finishLaunch
    else launchPrefix("valid", "grant", "exact")

  action prematureReadyStep: bool =
    if (s.phase == "publish") announceWithChecks("sent", true, false)
    else normalPrefix

  action overwriteRecordStep: bool =
    if (s.phase != "publish") normalPrefix
    else if (s.record == "absent") compete
    else publishWithOverwrite("commit", true)

  action stalePublicationStep: bool =
    if (s.phase == "announce") {
      if (s.record == "ours") replace("replaced") else announceWithChecks("sent", false, true)
    } else if (s.phase == "publish") publish("commit")
    else normalPrefix

  action localhostDocumentStep: bool =
    if (s.phase == "live") routeWithFallback("root_absent_origin", "localhost", true, false)
    else if (Set("publish", "announce").contains(s.phase)) finishLaunch
    else normalPrefix

  action protectedFallbackStep: bool =
    if (s.phase == "live") {
      nondet arg = deniedRoutes.oneOf()
      nondet host = publicHosts.oneOf()
      routeWithFallback(arg, host, false, true)
    } else if (Set("publish", "announce").contains(s.phase)) finishLaunch
    else normalPrefix

  action restoreLostStep: bool =
    if (s.phase == "drain") restoreWithRecovery(true)
    else if (s.phase == "live") {
      if (s.record == "ours") replace("replaced") else observe("control", "checked")
    } else if (Set("publish", "announce").contains(s.phase)) finishLaunch
    else normalPrefix

  action staleSendStep: bool =
    if (s.phase == "live") {
      if (s.slot == "empty") route("root_absent_origin", "numeric")
      else if (s.slot == "frame_document") frame("complete_zero")
      else if (s.slot == "send_document") send("partial")
      else if (s.record == "ours") replace("replaced")
      else sendWithStale("complete", true)
    } else if (Set("publish", "announce").contains(s.phase)) finishLaunch
    else normalPrefix

  run numericOrigin_counterexample_run = init.then(parseWithAlias("numeric_origin", true))
    .then(mount("isolated")).then(preflight("existing")).then(bind("exact"))
    .then(elect("acquired")).then(publish("commit")).expect(safe)
    .then(announce("sent")).expect(result == "ready_numeric" and not(canonicalOrigin))

  run wrongPort_counterexample_run = admitted.then(bindWithMismatch("wrong_port", true))
    .then(elect("acquired")).then(publish("commit")).expect(safe)
    .then(announce("sent")).expect(result == "ready_numeric" and not(exactBind))

  run mixedGrant_counterexample_run = init.then(parse("valid")).then(mountWithConflict("grant", true))
    .then(preflight("existing")).then(bind("exact")).then(elect("acquired")).then(publish("commit"))
    .expect(safe).then(announce("sent")).expect(result == "ready_numeric" and not(isolatedMount))

  run prematureReady_counterexample_run = elected.expect(safe)
    .then(announceWithChecks("sent", true, false))
    .expect(result == "ready_numeric" and not(publishedBeforeReady))

  run overwriteRecord_counterexample_run = elected.then(compete).expect(safe)
    .then(publishWithOverwrite("commit", true)).expect(result == "published" and not(noOverwrite))

  run stalePublication_counterexample_run = published.then(replace("replaced")).expect(safe)
    .then(announceWithChecks("sent", false, true))
    .expect(result == "ready_numeric" and not(currentAtReadiness))

  run localhostDocument_counterexample_run = serving.expect(safe)
    .then(routeWithFallback("root_absent_origin", "localhost", true, false))
    .expect(result == "selected_localhost_document" and not(numericDocumentOnly))

  run protectedFallback_counterexample_run = serving.expect(safe)
    .then(routeWithFallback("account_environment", "localhost", false, true))
    .expect(effect == "protected_dispatch" and not(publicOnly))

  run restoreLost_counterexample_run = serving.then(replace("replaced")).then(observe("control", "checked"))
    .expect(s.lost and safe).then(restoreWithRecovery(true))
    .expect(s.phase == "live" and not(lossAbsorbing))

  run staleSend_counterexample_run = queued.then(send("partial")).then(replace("replaced")).expect(safe)
    .then(sendWithStale("complete", true)).expect(effect == "numeric_document_bytes" and not(currentAtSend))
}
