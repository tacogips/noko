// One sealed standalone X create_post approval, phase 1. Under a pinned private
// directory and a persistent lock name, at most one executor owns submission;
// only a fresh authorized executor with a durable claim may attempt transport.
// A returned Complete needs a matching durable receipt. Host commit is separate.
module x_submission {
  type Result = {category: str, phase: int, durable: bool, selected: bool}
  type Caller = {
    stage: str, dir: int, fd: int, hold: str, cause: str, result: Result, again: bool,
  }
  type State = {
    callers: List[Caller], leaf: str, creator: int, nestedParent: int,
    records: List[str], consumer: int, sender: int, attempts: int,
    reply: str, peer: str, host: bool, hostPublished: bool,
  }
  type Input = {op: str, actor: int, value: str, slot: int, wall: int, tick: int, ok: bool}

  pure def outcome(category: str, phase: int, durable: bool, selected: bool): Result =
    {category: category, phase: phase, durable: durable, selected: selected}
  pure val u0 = outcome("Unknown", 0, false, false)
  pure val u1 = outcome("Unknown", 1, false, false)
  pure val d0 = outcome("Denied", 0, false, false)
  pure val unsent0 = outcome("Unsent", 0, false, false)
  pure val unsent1 = outcome("Unsent", 1, false, false)
  pure val idle: Caller = {
    stage: "idle", dir: 0, fd: 0, hold: "none", cause: "", again: false, result: u0,
  }
  pure val initial: State = {
    callers: [idle, idle, idle], leaf: "unconfigured", creator: 0, nestedParent: 0,
    records: ["missing", "missing", "missing", "missing"], consumer: 0,
    sender: 0, attempts: 0, reply: "", peer: "", host: false, hostPublished: false,
  }
  pure val roles = Set(1, 2)
  pure val callers = Set(1, 2, 3)
  pure val files = Set(0, 1, 2, 3) // Consumed, Action, Claim 1, Receipt 1

  var state: State
  var input: Input

  pure def event(op: str, actor: int, value: str, slot: int): Input =
    {op: op, actor: actor, value: value, slot: slot, wall: 0, tick: 0, ok: false}
  action record(s: State, e: Input): bool = {
    val after = s
    val observed = e
    all { state' = after, input' = observed }
  }
  action init = record(initial, event("init", 0, "", -1))

  pure def caller(s: State, a: int): Caller =
    if (1 <= a and a <= s.callers.length()) s.callers.nth(a - 1) else idle
  pure def update(s: State, a: int, c: Caller): State =
    { ...s, callers: s.callers.replaceAt(a - 1, c) }
  pure def journal(s: State, i: int, value: str): State =
    { ...s, records: s.records.replaceAt(i, value) }
  pure def row(s: State, i: int): str =
    if (0 <= i and i < s.records.length()) s.records.nth(i) else "missing"
  def at(a: int, name: str): bool = caller(state, a).stage == name
  pure def active(s: State, a: int): bool =
    caller(s, a).stage != "idle" and caller(s, a).stage != "done" and caller(s, a).stage != "crashed"
  pure def scheduled(s: State, a: int): bool =
    s.nestedParent != a or not(active(s, 3))
  pure def advance(s: State, a: int, nextStage: str): State =
    update(s, a, { ...caller(s, a), stage: nextStage, cause: "" })
  pure def finish(s: State, a: int, why: str, result: Result): State =
    update(s, a, { ...caller(s, a), stage: "done", dir: 0, fd: 0, hold: "none", cause: why, result: result })
  pure def returning(s: State, a: int, why: str, result: Result): State =
    update(s, a, { ...caller(s, a), stage: "release", cause: why, result: result })
  pure def openFd(s: State, a: int, inode: int): State =
    update(s, a, { ...caller(s, a), stage: "validate", fd: inode, cause: "" })
  pure def inode(leaf: str): int =
    if (leaf == "safe" or leaf == "unsafe" or leaf == "disposable") 1 else if (leaf == "replacement") 2 else 0
  pure def protectedStage(stage: str): bool =
    Set("files", "fresh", "beforeConsume", "consume", "syncConsumed", "afterConsume",
        "actionAuth", "resource", "writeAction", "syncAction", "resourceClose", "afterAction",
        "phaseAuth", "wireAuth", "writeClaim", "syncClaim", "afterClaim", "beforeWire",
        "send", "awaitReply", "afterWire", "publishAuth", "beforeReceipt", "writeReceipt", "syncReceipt", "afterReceipt",
        "returnAuth", "release").contains(stage)
  pure def held(s: State, a: int): bool = caller(s, a).hold == "live"

  action fixture(leaf: str): bool = all {
    state.leaf == "unconfigured",
    record({ ...state, leaf: leaf }, event("fixture", 0, leaf, -1)),
  }
  // One initial invocation and one fresh invocation for each independent role.
  // Status and reapply start in the same public admission path after restart.
  action enterAt(a: int, kind: str, age: int): bool = {
    val who = caller(state, a)
    val nextStage = if (kind == "apply") "applyPreview" else "statusPreview"
    all {
      roles.contains(a), state.leaf != "unconfigured", who.hold == "none",
      kind != "apply" or state.leaf != "vanished",
      who.stage == "idle" or (not(who.again) and Set("done", "crashed").contains(who.stage)),
      record(update(state, a, { ...idle, stage: nextStage, again: who.stage != "idle" }),
        { ...event("enter", a, kind, -1), wall: age, tick: age }),
    }
  }
  action enter(a: int, kind: str): bool = enterAt(a, kind, 299)

  // The parent is blocked synchronously at Before_Consume until role 3 returns.
  action nest(a: int): bool = all {
    roles.contains(a), at(a, "beforeConsume"), state.nestedParent == 0,
    record(advance({ ...state, nestedParent: a }, 3, "applyPreview"),
      { ...event("nest", a, "apply", -1), wall: 299, tick: 299 }),
  }
  action preview(a: int, kind: str, admitted: bool): bool = all {
    at(a, if (kind == "apply") "applyPreview" else "statusPreview"),
    record(if (not(admitted)) finish(state, a, if (kind == "apply") "applyPreview" else "statusPreview", d0)
      else advance(state, a, if (kind == "apply") "readApply" else "readStatus"),
      { ...event("preview", a, kind, -1), ok: admitted }),
  }

  action wrongConfirmation(a: int): bool = all {
    at(a, "applyPreview"),
    record(finish(state, a, "wrongConfirmation", d0), event("preview", a, "wrongConfirmation", -1)),
  }
  // A raw read fault (open/validation/sync/close) is independent of availability.
  // Full bytes may become durable through a successful authenticated read,
  // which includes payload full sync, checked close and directory sync.
  pure def seen(s: State, i: int, probe: str): str =
    if (probe != "ok") probe
    else if (row(s, i) == "missing") "missing"
    else if (row(s, i) == "partial") "invalid"
    else "verified"
  pure def readSynced(s: State, i: int, observed: str): State =
    if (observed == "verified") journal(s, i, "durable") else s
  action read(a: int, site: str, probe: str): bool = {
    val i = if (site == "readReceipt") 3 else if (site == "readClaim") 2
      else if (site == "readAction" or site == "readUnusedAction") 1 else 0
    val seenNow = seen(state, i, probe)
    val s = readSynced(state, i, seenNow)
    val nextStage =
      if (site == "readApply" and seenNow == "missing") advance(s, a, "directory")
      else if (site == "readApply" and seenNow == "verified") advance(s, a, "statusPreview")
      else if (site == "readStatus" and seenNow == "missing") advance(s, a, "readUnusedAction")
      else if (site == "readStatus" and seenNow == "verified") advance(s, a, "readAction")
      else if (site == "readAction" and seenNow == "verified") advance(s, a, "scanLive")
      else if (site == "readClaim" and seenNow == "verified") advance(s, a, "readReceipt")
      else if (site == "readApply") finish(s, a, if (seenNow == "invalid") "consumed:invalid" else "consumed:uncertain", u0)
      else {
        val result = if (site == "readReceipt" and seenNow == "verified")
          outcome(s.reply, 1, true, false)
          else if (site == "readUnusedAction" and seenNow == "missing") unsent0
          else if (i >= 2) u1 else u0
        val cause = if (site == "readReceipt" and seenNow == "verified") "readReceipt:verified"
          else if (site == "readReceipt" and seenNow == "unrelated") "readReceipt:unrelated"
          else if (site == "readClaim" and seenNow == "unrelated") "readClaim:unrelated" else seenNow
        update(s, a, { ...caller(s, a), stage: "readReturn", cause: cause, result: result })
      }
    all {
      at(a, site),
      probe != "unrelated" or row(state, i) == "full" or row(state, i) == "durable",
      record(nextStage, event(site, a, seenNow, i)),
    }
  }
  action scanLive(a: int, live: bool): bool = all {
    at(a, "scanLive"),
    record(if (live) advance(state, a, "readClaim") else update(state, a,
      { ...caller(state, a), stage: "readReturn", cause: "statusLiveness", result: u0 }),
      { ...event("scanLive", a, "", -1), ok: live }),
  }
  action statusReturn(a: int, allowed: bool): bool = {
    val who = caller(state, a)
    all {
      at(a, "readReturn"),
      record(finish(state, a, if (allowed) who.cause else "statusRight",
        if (allowed) who.result else d0), event("statusReturn", a, if (allowed) "allowed" else "denied", -1)),
    }
  }

  // The borrowed directory token identifies the pinned store. The fd token
  // identifies the inode within that store. Numeric descriptors are
  // process-local; an EEXIST result owns no descriptor.
  action directory(a: int, trusted: bool): bool = all {
    at(a, "directory"),
    record(if (trusted) update(state, a, { ...caller(state, a), stage: "exclusive", dir: 1 })
      else finish(state, a, "directoryUnsafe", u0),
      event("directory", a, if (trusted) "pinned" else "unsafe", -1)),
  }
  action exclusive(a: int, error: str, badFallback: bool): bool = {
    val created = { ...state, leaf: "safe", creator: a }
    val after = if (error == "created") openFd(created, a, 1)
      else if (error == "EEXIST" or badFallback) advance(state, a, "lookup")
      else finish(state, a, if (error == "ENOENT") "exclusive:ENOENT" else "exclusive:EIO", u0)
    all {
      at(a, "exclusive"),
      error != "created" or state.leaf == "absent",
      error != "EEXIST" or (state.leaf != "absent" and state.leaf != "vanished"),
      record(after, event("exclusive", a, error, -1)),
    }
  }
  // The only unlink schedule is the isolated unheld preexisting fixture.
  // "vanished" deliberately stays absent and cannot create a new lock.
  action disappear(a: int): bool = all {
    at(a, "lookup"), state.creator == 0, state.leaf == "disposable",
    row(state, 0) == "missing",
    callers.forall(b => caller(state, b).fd == 0 and (b == a or not(active(state, b)))),
    record({ ...state, leaf: "vanished" }, event("disappear", a, "fixture", -1)),
  }
  action lookup(a: int, io: bool): bool = {
    val id = inode(state.leaf)
    val cause = if (io) "EIO" else if (state.leaf == "symlink") "ELOOP" else "ENOENT"
    all {
      at(a, "lookup"),
      record(if (not(io) and id > 0) openFd(state, a, id)
        else finish(state, a, if (io) "lookup:EIO" else if (cause == "ELOOP") "lookup:ELOOP" else "lookup:ENOENT", u0),
        event("lookup", a, if (not(io) and id > 0) "opened" else cause, -1)),
    }
  }
  pure def cleanup(s: State, a: int, why: str): State =
    update(s, a, { ...caller(s, a), stage: "cleanup", cause: why })
  action validate(a: int, io: bool): bool = {
    val value = if (io) "metadataIO" else if (state.leaf == "unsafe") "unsafe" else "verified"
    all {
      at(a, "validate"),
      record(if (value == "verified") advance(state, a, "flock") else cleanup(state, a, value),
        event("validate", a, value, -1)),
    }
  }
  pure def opposing(s: State, a: int, via: str): bool =
    callers.exists(b => a != b and caller(s, b).hold == via and caller(s, a).fd == caller(s, b).fd)
  action flock(a: int, io: bool): bool = {
    val who = caller(state, a)
    val value = if (io) "EIO" else if (opposing(state, a, "live")) "EWOULDBLOCK"
      else if (opposing(state, a, "uncertain")) "unprovedConflict" else "held"
    all {
      at(a, "flock"),
      record(if (value == "held") update(state, a, { ...who, stage: "files", hold: "live" })
        else cleanup(state, a, value), event("flock", a, value, -1)),
    }
  }
  action closeRejected(a: int, ok: bool, forceBusy: bool): bool = {
    val why = caller(state, a).cause
    val value = if (forceBusy or (ok and why == "EWOULDBLOCK")) "Busy"
      else if (ok) why else "cleanupCloseIO"
    all {
      at(a, "cleanup"),
      record(finish(state, a, value, u0), { ...event("closeRejected", a, why, -1), ok: ok }),
    }
  }

  action filesReady(a: int, ready: bool): bool = all {
    at(a, "files"),
    record(if (ready) advance(state, a, "fresh") else returning(state, a, "files", unsent0),
      event("files", a, if (ready) "ready" else "unready", -1)),
  }
  pure def fresh(wall: int, tick: int): bool = 0 <= wall and wall < 300 and 0 <= tick and tick < 300
  // The two clocks are independently sampled at every production freshness
  // gate. The chosen offsets partition each gate, including both rollbacks.
  action clock(a: int, site: str, wall: int, tick: int, allowed: bool, bypass: bool): bool = {
    val admitted = allowed and fresh(wall, tick)
    val nextStage = if (site == "fresh") "beforeConsume" else if (site == "phaseAuth") "wireAuth"
      else if (site == "wireAuth") "writeClaim" else "awaitReply"
    val stopped = returning(state, a, site, if (site == "fresh") d0
      else if (site == "wireAuth") unsent1 else unsent0)
    val tried = { ...state, sender: a, attempts: state.attempts + 1 }
    all {
      at(a, site), scheduled(state, a),
      record(if (admitted or bypass) advance(if (site == "send") tried else state, a, nextStage)
        else if (site == "send") advance({ ...state, reply: "Unsent", peer: "noEntry" }, a, "afterWire")
        else stopped,
        { ...event(site, a, if (allowed) "allowed" else "denied", -1), wall: wall, tick: tick }),
    }
  }
  action sample(a: int, site: str): bool = any {
    clock(a, site, 299, 299, true, false),
    clock(a, site, 300, 299, true, false),
    clock(a, site, 301, 301, true, false),
    clock(a, site, -1, 299, true, false),
    clock(a, site, 299, -1, true, false),
    clock(a, site, 299, 300, true, false),
    all { site != "fresh", clock(a, site, 299, 299, false, false) },
  }

  // A request may remain outstanding while the other process returns.
  // "lost" represents peer acceptance with no usable reply; "ambiguous"
  // also covers rejected or malformed responses, with no follow-up send.
  action observe(a: int, peer: str): bool = all {
    at(a, "awaitReply"),
    record(advance({ ...state, peer: peer, reply: if (peer == "matched") "Complete" else "Unknown" },
      a, "afterWire"), event("observe", a, peer, -1)),
  }
  action cut(a: int, site: str, proceed: bool): bool = {
    val nextStage = if (site == "beforeConsume") "consume" else if (site == "afterConsume") "actionAuth"
      else if (site == "afterAction") "phaseAuth" else if (site == "afterClaim") "beforeWire"
      else if (site == "beforeWire") "send" else if (site == "afterWire") "publishAuth"
      else if (site == "beforeReceipt") "writeReceipt" else "returnAuth"
    all {
      at(a, site), scheduled(state, a),
      record(if (proceed) advance(state, a, nextStage) else returning(state, a, site,
        if (site == "beforeConsume") unsent0 else if (site == "afterConsume" or site == "afterAction") u0 else u1),
        event(site, a, if (proceed) "continue" else "stop", -1)),
    }
  }
  action authorize(a: int, site: str, allowed: bool): bool = {
    val s = state
    val result = if (s.reply == "Complete") outcome("Complete", 1, true, true)
      else outcome(s.reply, 1, true, false)
    all {
      at(a, site),
      record(if (site == "returnAuth")
          returning(s, a, site, if (allowed) result else outcome("Denied", 1, false, false))
        else if (not(allowed)) returning(s, a, site, if (site == "actionAuth") unsent0 else u1)
        else advance(s, a, if (site == "actionAuth") "resource" else "beforeReceipt"),
        event(site, a, if (allowed) "allowed" else "denied", -1)),
    }
  }
  action resource(a: int, site: str, ok: bool): bool = all {
    at(a, site),
    record(if (ok) advance(state, a, if (site == "resource") "writeAction" else "afterAction")
      else returning(state, a, site, u0), event(site, a, if (ok) "ok" else "io", 1)),
  }

  pure def writeStage(i: int): str =
    if (i == 0) "consume" else if (i == 1) "writeAction" else if (i == 2) "writeClaim" else "writeReceipt"
  pure def syncStage(i: int): str =
    if (i == 0) "syncConsumed" else if (i == 1) "syncAction" else if (i == 2) "syncClaim" else "syncReceipt"
  pure def writeFailure(i: int): Result = if (i < 2) u0 else u1
  action write(a: int, i: int, mode: str): bool = {
    val observed = if (row(state, i) != "missing") "exists" else mode
    val written = if (observed == "full" or observed == "partial") journal(state, i, observed) else state
    val s = if (i == 0 and (observed == "full" or observed == "partial"))
      { ...written, consumer: a } else written
    all {
      at(a, writeStage(i)),
      mode == "full" or row(state, i) == "missing",
      record(if (observed == "full") advance(s, a, syncStage(i))
        else returning(s, a, if (i == 0 and observed == "exists") "staleMissing" else observed, writeFailure(i)),
        event("write", a, observed, i)),
    }
  }
  action sync(a: int, i: int, mode: str): bool = {
    val nextStage = if (i == 0) "afterConsume" else if (i == 1) "resourceClose"
      else if (i == 2) "afterClaim" else "afterReceipt"
    all {
      at(a, syncStage(i)),
      record(if (mode == "durable") advance(journal(state, i, "durable"), a, nextStage)
        else returning(state, a, mode, writeFailure(i)), event("sync", a, mode, i)),
    }
  }

  action release(a: int, mode: str): bool = {
    val who = caller(state, a)
    val after = if (mode == "ok") finish(state, a, who.cause, who.result)
      else if (mode == "ioClosed") finish(state, a, "releaseIO", u0)
      else update(state, a, { ...who, stage: "done", hold: "uncertain", cause: "releaseIO", result: u0 })
    all {
      at(a, "release"),
      record(after, event("release", a, mode, -1)),
    }
  }
  // Process death drops fds, never removes the lock leaf, and retains any
  // partial or fully written journal row. Death is not a simulated power loss.
  action crash(a: int): bool = {
    val who = caller(state, a)
    all {
      roles.contains(a), scheduled(state, a), who.fd != 0,
      record(update(state, a, { ...idle, stage: "crashed", again: who.again }),
        event("crash", a, who.stage, -1)),
    }
  }
  action hostCommit(a: int, published: bool): bool = all {
    at(a, "done"), caller(state, a).result.selected, not(state.host),
    record({ ...state, host: true, hostPublished: published },
      event("hostCommit", a, if (published) "published" else "familyOnly", -1)),
  }

  action reads(a: int): bool = {
    nondet probe = Set("ok", "io", "unrelated").oneOf()
    val site = caller(state, a).stage
    all {
      Set("readApply", "readStatus", "readUnusedAction", "readAction", "readClaim", "readReceipt").contains(site),
      read(a, site, probe),
    }
  }
  action publications(a: int): bool = {
    nondet mode = Set("durable", "payloadSyncIO", "recordCloseIO", "directorySyncIO").oneOf()
    val site = caller(state, a).stage
    val i = if (site == "consume" or site == "syncConsumed") 0
      else if (site == "writeAction" or site == "syncAction") 1
      else if (site == "writeClaim" or site == "syncClaim") 2 else 3
    any {
      write(a, i, "full"), write(a, i, "partial"), write(a, i, "openIO"), sync(a, i, mode),
    }
  }
  action cuts(a: int): bool = {
    val site = caller(state, a).stage
    all {
      Set("beforeConsume", "afterConsume", "afterAction", "afterClaim",
          "beforeWire", "afterWire", "beforeReceipt", "afterReceipt").contains(site),
      any { cut(a, site, true), cut(a, site, false) },
    }
  }
  action callStep(a: int): bool = {
    nondet ok = Set(true, false).oneOf()
    any {
      preview(a, "apply", ok), wrongConfirmation(a), preview(a, "status", ok),
      reads(a), scanLive(a, ok), statusReturn(a, ok),
      directory(a, ok), exclusive(a, "created", false), exclusive(a, "EEXIST", false),
      exclusive(a, "ENOENT", false), exclusive(a, "EIO", false), disappear(a),
      lookup(a, not(ok)), validate(a, not(ok)), flock(a, not(ok)), closeRejected(a, ok, false),
      filesReady(a, ok), sample(a, "fresh"), cuts(a), authorize(a, "actionAuth", ok),
      resource(a, "resource", ok), resource(a, "resourceClose", ok), sample(a, "phaseAuth"),
      sample(a, "wireAuth"), sample(a, "send"), observe(a, "matched"), observe(a, "lost"),
      observe(a, "ambiguous"), authorize(a, "publishAuth", ok),
      authorize(a, "returnAuth", ok), publications(a),
      release(a, "ok"), release(a, "ioClosed"), release(a, "ioUncertain"),
    }
  }
  action step = {
    nondet a = callers.oneOf()
    nondet leaf = Set("absent", "safe", "unsafe", "symlink", "disposable").oneOf()
    any {
      fixture(leaf), enter(a, "apply"), enterAt(a, "apply", 301),
      enter(a, "status"), enterAt(a, "status", 301), nest(a),
      callStep(a), crash(a), hostCommit(a, true),
    }
  }

  // Check the custody and evidence rules independently of the action that
  // updated the state. Current-step obligations use the raw observation.
  pure def terminalEvidence(s: State, a: int): bool = {
    val who = caller(s, a)
    val r = who.result
    if (who.stage != "done") true
    else and {
      who.cause == "readReceipt:verified" implies r == outcome(s.reply, 1, true, false),
      (who.cause == "readReceipt:unrelated" or who.cause == "readClaim:unrelated") implies r == u1,
      Set("Busy", "directoryUnsafe", "metadataIO", "unsafe", "EIO", "exclusive:ENOENT",
          "exclusive:EIO", "lookup:ENOENT", "lookup:EIO", "lookup:ELOOP", "unprovedConflict")
        .contains(who.cause) implies r == u0,
      r.durable implies (row(s, 3) == "durable" and r.phase == 1 and r.category == s.reply),
      r.category == "Complete" implies (r.durable and s.reply == "Complete" and s.attempts == 1),
      r.selected implies (a == s.sender and r.category == "Complete" and who.cause == "returnAuth"),
      Set("releaseIO", "cleanupCloseIO").contains(who.cause) implies r == u0,
      who.cause == "staleMissing" implies (row(s, 0) != "missing" and r == u0),
    }
  }
  val exclusiveOwners = callers.filter(a => held(state, a)).size() <= 1
  val custody = and {
    exclusiveOwners,
    callers.forall(a => {
      val who = caller(state, a)
      and {
        protectedStage(who.stage) implies held(state, a),
        (who.fd != 0 or Set("exclusive", "lookup").contains(who.stage)) implies who.dir == 1,
        who.fd != 0 implies (inode(state.leaf) == who.fd and who.stage != "crashed"),
        held(state, a) implies
          (who.fd == 1 and Set("safe", "disposable").contains(state.leaf) and roles.contains(a)),
        who.hold == "uncertain" implies
          (who.stage == "done" and who.fd == 1 and who.cause == "releaseIO"),
      }
    }),
    active(state, 3) implies
      (roles.contains(state.nestedParent) and at(if (state.nestedParent == 2) 2 else 1, "beforeConsume")),
    state.creator != 3,
  }
  val acquisition = and {
    callers.forall(a => {
      val actor = input.actor == a
      val who = caller(state, a)
      and {
        (actor and input.op == "exclusive" and at(a, "lookup")) implies
          (input.value == "EEXIST" and who.fd == 0),
        (actor and input.op == "closeRejected") implies
          (who.fd == 0 and (who.cause == "Busy") == (input.value == "EWOULDBLOCK" and input.ok)),
        (actor and input.op == "flock" and who.cause == "EWOULDBLOCK") implies
          opposing(state, a, "live"),
      }
    }),
  }
  val authority = and {
    state.attempts >= 0 and state.attempts <= 1,
    state.attempts == 0 implies state.sender == 0,
    state.attempts > 0 implies
      (roles.contains(state.sender) and state.sender == state.consumer and row(state, 2) == "durable"),
    callers.forall(a =>
      (input.actor == a and Set("fresh", "phaseAuth", "wireAuth", "send").contains(input.op) and
        caller(state, a).stage != "release" and
        (input.op != "send" or state.sender == a)) implies
        (input.value == "allowed" and fresh(input.wall, input.tick) and held(state, a) and roles.contains(a))),
  }
  val evidence = and {
    (state.consumer == 0) == (row(state, 0) == "missing"),
    row(state, 1) != "missing" implies row(state, 0) == "durable",
    row(state, 2) != "missing" implies row(state, 1) == "durable",
    (state.reply == "Complete") == (state.peer == "matched"),
    state.peer == "matched" implies state.attempts == 1,
    row(state, 3) != "missing" implies
      (row(state, 2) == "durable" and (state.attempts == 1 or state.reply == "Unsent")),
    state.host implies (state.hostPublished and row(state, 3) == "durable" and state.reply == "Complete"),
    callers.forall(a => terminalEvidence(state, a)),
  }
  val defined = and {
    state.callers.length() == 3 and state.records.length() == 4,
    Set(0, 1, 2).contains(state.creator) and Set(0, 1, 2).contains(state.nestedParent),
    Set(0, 1, 2).contains(state.consumer) and Set(0, 1, 2, 3).contains(state.sender),
    Set(0, 1, 2, 3).contains(input.actor) and Set(-1, 0, 1, 2, 3).contains(input.slot),
    files.forall(i => Set("missing", "partial", "full", "durable").contains(row(state, i))),
  }
  val safe = defined and custody and acquisition and authority and evidence

  // Negative controls use ordinary reachable prefixes. The single exceptional
  // transition in each step entry point violates one reviewed rule.
  action happy(a: int): bool = any {
    preview(a, "apply", true), preview(a, "status", true), read(a, "readApply", "ok"),
    read(a, "readStatus", "ok"), read(a, "readAction", "ok"), scanLive(a, true), read(a, "readClaim", "ok"),
    read(a, "readReceipt", "ok"), statusReturn(a, true), directory(a, true),
    exclusive(a, "created", false), exclusive(a, "EEXIST", false), lookup(a, false),
    validate(a, false), flock(a, false), closeRejected(a, true, false), filesReady(a, true),
    clock(a, "fresh", 299, 299, true, false), cut(a, "beforeConsume", true),
    write(a, 0, "full"), sync(a, 0, "durable"), cut(a, "afterConsume", true),
    authorize(a, "actionAuth", true), resource(a, "resource", true), write(a, 1, "full"),
    sync(a, 1, "durable"), resource(a, "resourceClose", true), cut(a, "afterAction", true),
    clock(a, "phaseAuth", 299, 299, true, false), clock(a, "wireAuth", 299, 299, true, false),
    write(a, 2, "full"), sync(a, 2, "durable"), cut(a, "afterClaim", true),
    cut(a, "beforeWire", true), clock(a, "send", 299, 299, true, false),
    observe(a, "matched"), cut(a, "afterWire", true), authorize(a, "publishAuth", true),
    cut(a, "beforeReceipt", true),
    write(a, 3, "full"), sync(a, 3, "durable"), cut(a, "afterReceipt", true),
    authorize(a, "returnAuth", true), release(a, "ok"),
  }
  action prefix = any { fixture("absent"), enter(1, "apply"), happy(1) }
  action earlyRelease = all {
    at(1, "beforeConsume"),
    record(update(state, 1, { ...caller(state, 1), hold: "none", fd: 0 }),
      event("earlyRelease", 1, "", -1)),
  }
  action stepEarlyRelease = any { prefix, earlyRelease }
  action stepIOAsBusy = any {
    prefix, flock(1, true), closeRejected(1, true, true),
  }
  action stepBusyCloseIO = any {
    prefix, enter(2, "apply"), happy(2),
    all { caller(state, 2).cause == "EWOULDBLOCK", closeRejected(2, false, true) },
  }
  action stepArbitraryFallback = any { prefix, exclusive(1, "ENOENT", true) }
  action useForeignDirectory = all {
    at(2, "lookup"),
    record(update(state, 2, { ...caller(state, 2), dir: 2 }), event("foreignDirectory", 2, "", -1)),
  }
  action stepForeignDirectory = any { prefix, enter(2, "apply"), happy(2), useForeignDirectory }
  // A same-uid replacement can give the second opener a separate flock
  // domain. This mutant crosses the custody premise with one namespace edit.
  action replaceLeaf = all {
    at(1, "beforeConsume"), at(2, "lookup"),
    record({ ...state, leaf: "replacement" }, event("replaceLeaf", 2, "sameUid", -1)),
  }
  action stepSplitOwnership = any { prefix, enter(2, "apply"), happy(2), replaceLeaf }
  action repeatSend = all {
    at(1, "afterWire"), state.attempts == 1,
    record({ ...state, attempts: state.attempts + 1 }, event("repeatSend", 1, "", -1)),
  }
  action stepDuplicateSend = any { prefix, repeatSend }
  action stepStaleConsume = any { prefix, clock(1, "fresh", 300, 299, true, true) }
  action stepDeniedSend = any { prefix, clock(1, "send", 299, 299, false, true) }
  action stepStaleSend = any { prefix, clock(1, "send", 299, -1, true, true) }
  action sendWithoutClaim = all {
    at(1, "writeClaim"),
    record({ ...state, sender: 1, attempts: 1 }, event("sendWithoutClaim", 1, "", -1)),
  }
  action stepSkippedClaim = any { prefix, sendWithoutClaim }
  action nestedSend = all {
    at(3, "readApply"),
    record({ ...state, sender: 3, attempts: 1 }, event("nestedSend", 3, "", -1)),
  }
  action stepNestedSend = any { prefix, nest(1), happy(3), nestedSend }
  action falseCompletion = all {
    at(1, "release"), caller(state, 1).cause == "beforeReceipt", row(state, 3) == "missing",
    record(finish(state, 1, "returnAuth", outcome("Complete", 1, true, true)),
      event("falseCompletion", 1, "", -1)),
  }
  action stepFalseCompletion = any { prefix, cut(1, "beforeReceipt", false), falseCompletion }
  action stepFamilyHostSuccess = any { prefix, hostCommit(1, false) }

  // Observer controls alter the result of precisely one read or return.
  action overrideObserver(value: str, result: Result): bool = all {
    at(2, "readReturn"), caller(state, 2).cause == value,
    record(finish(state, 2, value, result), event("overrideObserver", 2, value, -1)),
  }
  action settledReader = any {
    prefix,
    all { at(1, "done"), row(state, 3) == "durable", enterAt(2, "apply", 301) },
    happy(2),
  }
  action stepForcedUnknown = any {
    settledReader, overrideObserver("readReceipt:verified", u1),
  }
  action stepFabricatedSelection = any {
    settledReader, overrideObserver("readReceipt:verified", outcome("Complete", 1, true, true)),
  }
  action wrongReceipt: bool = read(2, "readReceipt", "unrelated")
  action stepUnrelatedReceipt = any {
    settledReader, wrongReceipt,
    overrideObserver("readReceipt:unrelated", outcome("Complete", 1, true, false)),
  }
  action stepWrongPhase = any {
    settledReader, wrongReceipt, overrideObserver("readReceipt:unrelated", u0),
  }
  action denyIO = all {
    at(1, "exclusive"),
    record(finish(state, 1, "exclusive:ENOENT", d0), event("exclusive", 1, "ENOENT", -1)),
  }
  action stepFalseDenial = any { prefix, denyIO }

  // A clean Busy pair is sufficient to refute the universal header shape.
  pure def literalHeader(r: Result): bool =
    r == d0 or (r.category == "Complete" and r.phase == 1 and r.durable)
  val universalDeniedOrComplete =
    (roles.forall(a => at(a, "done")) and roles.exists(a => caller(state, a).result.selected) and
     roles.exists(a => caller(state, a).cause == "Busy")) implies
    roles.forall(a => literalHeader(caller(state, a).result))
  action stepCleanBusy = any {
    prefix, enter(2, "apply"), happy(2),
  }

  // Directed ITF prefixes use the same actions as the interleaved relation.
  action enterApply(a: int): bool = enter(a, "apply").then(preview(a, "apply", true))
  action readMissing(a: int): bool =
    enterApply(a).then(read(a, "readApply", "ok")).then(directory(a, true))
  action openExisting(a: int): bool = exclusive(a, "EEXIST", false).then(lookup(a, false))
  action tryLock(a: int): bool = validate(a, false).then(flock(a, false))
  action beforeConsume(a: int): bool =
    filesReady(a, true).then(clock(a, "fresh", 299, 299, true, false))
  action newLock(a: int): bool =
    readMissing(a).then(exclusive(a, "created", false)).then(tryLock(a))
  action busy(a: int): bool = openExisting(a).then(tryLock(a)).then(closeRejected(a, true, false))
  action consumeDurable(a: int): bool =
    cut(a, "beforeConsume", true).then(write(a, 0, "full")).then(sync(a, 0, "durable"))
  action actionDurable(a: int): bool = cut(a, "afterConsume", true)
    .then(authorize(a, "actionAuth", true)).then(resource(a, "resource", true))
    .then(write(a, 1, "full")).then(sync(a, 1, "durable")).then(resource(a, "resourceClose", true))
  action claimDurable(a: int): bool = cut(a, "afterAction", true)
    .then(clock(a, "phaseAuth", 299, 299, true, false)).then(clock(a, "wireAuth", 299, 299, true, false))
    .then(write(a, 2, "full")).then(sync(a, 2, "durable"))
  action attempt(a: int): bool = cut(a, "afterClaim", true).then(cut(a, "beforeWire", true))
    .then(clock(a, "send", 299, 299, true, false))
  action receiptBytes(a: int, peer: str): bool = observe(a, peer).then(cut(a, "afterWire", true))
    .then(authorize(a, "publishAuth", true)).then(cut(a, "beforeReceipt", true)).then(write(a, 3, "full"))
  action returnLive(a: int): bool =
    cut(a, "afterReceipt", true).then(authorize(a, "returnAuth", true)).then(release(a, "ok"))
  action reopenApply(a: int, age: int): bool = enterAt(a, "apply", age).then(preview(a, "apply", true))
    .then(read(a, "readApply", "ok")).then(preview(a, "status", true)).then(read(a, "readStatus", "ok"))
  action scanReceipt(a: int): bool = read(a, "readAction", "ok").then(scanLive(a, true)).then(read(a, "readClaim", "ok"))
    .then(read(a, "readReceipt", "ok")).then(statusReturn(a, true))
  action almostSent(a: int): bool = init.then(fixture("absent")).then(newLock(a))
    .then(beforeConsume(a)).then(consumeDurable(a)).then(actionDurable(a)).then(claimDurable(a))
  action committed(a: int): bool = almostSent(a).then(attempt(a))
    .then(receiptBytes(a, "matched")).then(sync(a, 3, "durable"))

  run reversed_creator_holder_run = init.then(fixture("absent")).then(readMissing(1)).then(readMissing(2))
    .then(exclusive(1, "created", false)).then(openExisting(2)).then(tryLock(2)).then(tryLock(1))
    .then(closeRejected(1, true, false)).then(beforeConsume(2)).then(consumeDurable(2))
    .then(actionDurable(2)).then(claimDurable(2)).then(attempt(2)).then(receiptBytes(2, "matched"))
    .then(sync(2, 3, "durable")).then(returnLive(2))
    .expect(safe and state.creator == 1 and state.sender == 2 and caller(state, 1).cause == "Busy"
      and caller(state, 2).result.selected and state.attempts == 1)

  run busy_run = init.then(fixture("absent")).then(newLock(1)).then(beforeConsume(1))
    .then(readMissing(2)).then(busy(2))
    .expect(safe and held(state, 1) and caller(state, 2).cause == "Busy" and state.attempts == 0)

  run nested_unknown_run = init.then(fixture("absent")).then(newLock(2)).then(beforeConsume(2))
    .then(nest(2)).then(preview(3, "apply", true)).then(read(3, "readApply", "ok"))
    .then(directory(3, true)).then(busy(3)).then(consumeDurable(2))
    .expect(safe and state.nestedParent == 2 and caller(state, 3).cause == "Busy" and state.consumer == 2)

  run disappearance_run = init.then(fixture("disposable")).then(readMissing(2))
    .then(exclusive(2, "EEXIST", false)).then(disappear(2)).then(lookup(2, false))
    .expect(safe and state.leaf == "vanished" and caller(state, 2).cause == "lookup:ENOENT")
  run symlink_refusal_run = init.then(fixture("symlink")).then(readMissing(1))
    .then(exclusive(1, "EEXIST", false)).then(lookup(1, false))
    .expect(safe and caller(state, 1).cause == "lookup:ELOOP")
  run unsafe_refusal_run = init.then(fixture("unsafe")).then(readMissing(1)).then(openExisting(1))
    .then(validate(1, false)).then(closeRejected(1, true, false))
    .expect(safe and caller(state, 1).cause == "unsafe" and state.attempts == 0)
  run invalid_directory_run = init.then(fixture("safe")).then(enterApply(1))
    .then(read(1, "readApply", "ok")).then(directory(1, false))
    .expect(safe and caller(state, 1).cause == "directoryUnsafe")
  run exclusive_enoent_run = init.then(fixture("absent")).then(readMissing(2))
    .then(exclusive(2, "ENOENT", false))
    .expect(safe and caller(state, 2).cause == "exclusive:ENOENT" and state.creator == 0)
  run lookup_io_run = init.then(fixture("safe")).then(readMissing(2))
    .then(exclusive(2, "EEXIST", false)).then(lookup(2, true))
    .expect(safe and caller(state, 2).cause == "lookup:EIO")
  run flock_io_run = init.then(fixture("safe")).then(readMissing(2)).then(openExisting(2))
    .then(validate(2, false)).then(flock(2, true)).then(closeRejected(2, true, false))
    .expect(safe and caller(state, 2).cause == "EIO")
  run busy_close_io_run = init.then(fixture("absent")).then(newLock(1)).then(readMissing(2))
    .then(openExisting(2)).then(tryLock(2)).then(closeRejected(2, false, false))
    .expect(safe and held(state, 1) and caller(state, 2).cause == "cleanupCloseIO")

  run stale_missing_run = init.then(fixture("absent")).then(readMissing(1)).then(newLock(2))
    .then(beforeConsume(2)).then(consumeDurable(2)).then(actionDurable(2)).then(claimDurable(2))
    .then(attempt(2)).then(receiptBytes(2, "matched")).then(sync(2, 3, "durable")).then(returnLive(2))
    .then(openExisting(1)).then(tryLock(1)).then(beforeConsume(1)).then(cut(1, "beforeConsume", true))
    .then(write(1, 0, "full")).then(release(1, "ok"))
    .expect(safe and caller(state, 1).cause == "staleMissing" and state.attempts == 1)
  run expiry_at_boundary_run = init.then(fixture("absent")).then(newLock(1)).then(filesReady(1, true))
    .then(clock(1, "fresh", 300, 299, true, false)).then(release(1, "ok"))
    .expect(safe and caller(state, 1).result == d0 and state.consumer == 0)
  run wall_rollback_run = init.then(fixture("absent")).then(newLock(2)).then(filesReady(2, true))
    .then(clock(2, "fresh", -1, 299, true, false)).then(release(2, "ok"))
    .expect(safe and caller(state, 2).result == d0 and state.consumer == 0)
  run tick_rollback_run = almostSent(1).then(cut(1, "afterClaim", true)).then(cut(1, "beforeWire", true))
    .then(clock(1, "send", 299, -1, true, false)).then(cut(1, "afterWire", false)).then(release(1, "ok"))
    .expect(safe and caller(state, 1).result == u1 and state.attempts == 0)
  run denied_run = init.then(fixture("absent")).then(enter(2, "apply")).then(wrongConfirmation(2))
    .expect(safe and caller(state, 2).result == d0 and state.creator == 0 and state.attempts == 0)
  run status_right_lost_run = committed(1).then(reopenApply(2, 301)).then(read(2, "readAction", "ok"))
    .then(scanLive(2, true)).then(read(2, "readClaim", "ok")).then(read(2, "readReceipt", "ok")).then(statusReturn(2, false))
    .expect(safe and caller(state, 2).result == d0)

  run unused_status_run = init.then(fixture("absent")).then(newLock(1)).then(beforeConsume(1))
    .then(enter(2, "status")).then(preview(2, "status", true)).then(read(2, "readStatus", "ok"))
    .then(read(2, "readUnusedAction", "ok")).then(statusReturn(2, true))
    .expect(safe and held(state, 1) and caller(state, 2).result == unsent0)
  run consumed_overlap_run = init.then(fixture("absent")).then(newLock(1)).then(beforeConsume(1))
    .then(consumeDurable(1)).then(reopenApply(2, 299)).then(read(2, "readAction", "ok"))
    .then(statusReturn(2, true))
    .expect(safe and held(state, 1) and caller(state, 2).result == u0)
  run action_overlap_run = init.then(fixture("absent")).then(newLock(2)).then(beforeConsume(2))
    .then(consumeDurable(2)).then(actionDurable(2)).then(reopenApply(1, 299))
    .then(read(1, "readAction", "ok")).then(scanLive(1, true)).then(read(1, "readClaim", "ok")).then(statusReturn(1, true))
    .expect(safe and held(state, 2) and caller(state, 1).result == u1)
  run held_post_run = almostSent(1).then(attempt(1)).then(reopenApply(2, 299)).then(scanReceipt(2))
    .expect(safe and held(state, 1) and at(1, "awaitReply") and caller(state, 2).result == u1)
  run receipt_while_held_run = committed(2).then(reopenApply(1, 299)).then(scanReceipt(1))
    .expect(safe and held(state, 2) and caller(state, 1).result == outcome("Complete", 1, true, false))
  run settled_complete_run = committed(1).then(returnLive(1)).then(reopenApply(2, 301)).then(scanReceipt(2))
    .then(enterAt(2, "status", 301)).then(preview(2, "status", true)).then(read(2, "readStatus", "ok"))
    .then(scanReceipt(2)).then(hostCommit(1, true))
    .expect(safe and caller(state, 1).result == outcome("Complete", 1, true, true)
      and caller(state, 2).result == outcome("Complete", 1, true, false) and state.attempts == 1)

  run crash_empty_lock_run = init.then(fixture("absent")).then(newLock(1)).then(crash(1))
    .then(readMissing(1)).then(openExisting(1)).then(tryLock(1))
    .expect(safe and caller(state, 1).again and held(state, 1) and state.creator == 1)
  run crash_claim_run = almostSent(2).then(crash(2)).then(reopenApply(2, 301)).then(scanReceipt(2))
    .expect(safe and caller(state, 2).result == u1 and state.attempts == 0)
  run crash_after_send_run = almostSent(1).then(attempt(1)).then(crash(1))
    .then(reopenApply(1, 301)).then(scanReceipt(1))
    .expect(safe and caller(state, 1).result == u1 and state.attempts == 1)
  run partial_consumed_run = init.then(fixture("absent")).then(newLock(1)).then(beforeConsume(1))
    .then(cut(1, "beforeConsume", true)).then(write(1, 0, "partial")).then(crash(1)).then(enterApply(2))
    .then(read(2, "readApply", "ok"))
    .expect(safe and caller(state, 2).cause == "consumed:invalid" and state.attempts == 0)
  run claim_sync_io_run = init.then(fixture("absent")).then(newLock(1)).then(beforeConsume(1))
    .then(consumeDurable(1)).then(actionDurable(1)).then(cut(1, "afterAction", true))
    .then(clock(1, "phaseAuth", 299, 299, true, false)).then(clock(1, "wireAuth", 299, 299, true, false))
    .then(write(1, 2, "full")).then(sync(1, 2, "payloadSyncIO")).then(release(1, "ok"))
    .then(reopenApply(2, 301)).then(scanReceipt(2))
    .expect(safe and row(state, 2) == "durable" and caller(state, 2).result == u1 and state.attempts == 0)
  run receipt_resync_run = almostSent(1).then(attempt(1)).then(receiptBytes(1, "matched"))
    .then(sync(1, 3, "directorySyncIO")).then(release(1, "ok")).then(reopenApply(2, 301)).then(scanReceipt(2))
    .expect(safe and caller(state, 1).result == u1 and caller(state, 2).result == outcome("Complete", 1, true, false))
  run release_io_run = committed(1).then(cut(1, "afterReceipt", true))
    .then(authorize(1, "returnAuth", true)).then(release(1, "ioUncertain"))
    .then(reopenApply(2, 301)).then(scanReceipt(2))
    .expect(safe and caller(state, 1).cause == "releaseIO" and caller(state, 1).result == u0
      and caller(state, 2).result == outcome("Complete", 1, true, false))
  run lost_reply_run = almostSent(1).then(attempt(1)).then(receiptBytes(1, "lost"))
    .then(sync(1, 3, "durable")).then(returnLive(1))
    .expect(safe and state.attempts == 1 and caller(state, 1).result == outcome("Unknown", 1, true, false))
  run before_receipt_cut_run = almostSent(2).then(attempt(2)).then(observe(2, "matched"))
    .then(cut(2, "afterWire", true)).then(authorize(2, "publishAuth", true))
    .then(cut(2, "beforeReceipt", false)).then(release(2, "ok"))
    .expect(safe and state.attempts == 1 and row(state, 3) == "missing" and caller(state, 2).result == u1)
  run after_receipt_cut_run = committed(2).then(cut(2, "afterReceipt", false)).then(release(2, "ok"))
    .then(reopenApply(1, 301)).then(scanReceipt(1))
    .expect(safe and caller(state, 2).result == u1 and caller(state, 1).result == outcome("Complete", 1, true, false))
}
