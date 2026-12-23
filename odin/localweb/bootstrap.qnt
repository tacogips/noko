// Live console bootstrap across configuration changes and relaunches.
// The expected document here is stated independently of production.
// tests/local_web/bootstrap_replay decodes `inp` and compares every field of `s`.
module bootstrap {
  type Mounts = {
    writes: bool,
    editor: bool,
    editorWrite: bool,
    workers: bool,
    workersWrite: bool,
  }

  type Shown = {
    status: int,
    configuredPort: int,
    boundPort: int,
    isEnabled: bool,
    restartRequired: bool,
    revision: int,
    serverRevision: int,
    capabilities: List[str],
  }

  type State = {
    running: bool,
    granted: bool,
    requested: int,
    bound: int,
    mounts: Mounts,
    storedPort: int,
    storedEnabled: bool,
    revision: int,
    broken: bool,
    ownerReads: int,
    refused: str,
    shown: Shown,
  }

  type Input = {
    op: str,
    requested: int,
    assigned: int,
    granted: bool,
    mounts: Mounts,
    port: int,
    enabled: bool,
    expected: int,
    hostOffset: int,
  }

  var s: State
  var inp: Input

  pure val defaultPort = 8080
  pure val noMounts: Mounts = {
    writes: false, editor: false, editorWrite: false, workers: false, workersWrite: false,
  }
  pure val allMounts: Mounts = {
    writes: true, editor: true, editorWrite: true, workers: true, workersWrite: true,
  }
  pure val readOnlyMounts: Mounts = {
    writes: false, editor: true, editorWrite: false, workers: true, workersWrite: false,
  }
  pure val idle: Shown = {
    status: 0, configuredPort: 0, boundPort: 0, isEnabled: false, restartRequired: false,
    revision: 0, serverRevision: 0, capabilities: [],
  }
  pure val noInput: Input = {
    op: "init", requested: 0, assigned: 0, granted: false, mounts: noMounts,
    port: 0, enabled: false, expected: 0, hostOffset: 0,
  }

  pure def only(present: bool, label: str): List[str] = if (present) [label] else []

  pure def labels(m: Mounts): List[str] =
    ["workflows"]
      .concat(only(m.writes, "instance-actions"))
      .concat(only(m.editor, "workflow-editor"))
      .concat(only(m.editorWrite, "workflow-editor-write"))
      .concat(only(m.workers, "workers"))
      .concat(only(m.workersWrite, "workers-write"))

  pure def document(state: State): Shown = {
    val configured =
      if (not(state.granted)) state.bound
      else if (state.storedPort == 0) defaultPort
      else state.storedPort
    val effectiveEnabled = if (state.granted) state.storedEnabled else true
    val number = if (state.granted) state.revision else 0
    {
      status: 200, configuredPort: configured, boundPort: state.bound, isEnabled: effectiveEnabled,
      restartRequired: not(effectiveEnabled) or configured != state.bound,
      revision: number, serverRevision: number, capabilities: labels(state.mounts),
    }
  }

  action init: bool = all {
    s' = {
      running: false, granted: false, requested: 0, bound: 0, mounts: noMounts,
      storedPort: 0, storedEnabled: false, revision: 2, broken: false,
      ownerReads: 0, refused: "", shown: idle,
    },
    inp' = noInput,
  }

  action launchHost(wanted: int, assigned: int, granted: bool, mounts: Mounts): bool = all {
    not(s.running),
    not(granted and s.broken),
    inp' = noInput.with("op", "launch").with("requested", wanted).with("assigned", assigned)
      .with("granted", granted).with("mounts", mounts),
    s' = s.with("running", true).with("requested", wanted)
      .with("bound", if (wanted == 0) assigned else wanted)
      .with("granted", granted).with("mounts", mounts)
      .with("refused", "").with("shown", idle),
  }

  // The owner outlives each listener. A stale fence changes nothing.
  action commitHttp(expected: int, port: int, requestedEnabled: bool): bool = all {
    not(s.broken),
    inp' = noInput.with("op", "commit").with("expected", expected).with("port", port).with("enabled", requestedEnabled),
    s' = if (expected == s.revision)
        s.with("storedPort", port).with("storedEnabled", requestedEnabled).with("revision", s.revision + 1)
          .with("refused", "").with("shown", idle)
      else s.with("refused", "stale").with("shown", idle),
  }

  action setBroken(broken: bool): bool = all {
    inp' = noInput.with("op", if (broken) "damage" else "repair"),
    s' = s.with("broken", broken).with("refused", "").with("shown", idle),
  }

  action readBootstrap(hostOffset: int): bool = all {
    inp' = noInput.with("op", "read").with("hostOffset", hostOffset),
    s' =
      if (not(s.running)) s.with("refused", "no_listener").with("shown", idle)
      else if (hostOffset != 0) s.with("refused", "denied").with("shown", idle.with("status", 403))
      else if (s.granted and s.broken)
        s.with("refused", "unavailable").with("shown", idle.with("status", 503))
          .with("ownerReads", s.ownerReads + 1)
      else s.with("refused", "").with("shown", document(s))
        .with("ownerReads", if (s.granted) s.ownerReads + 1 else s.ownerReads),
  }

  action stopHost: bool = all {
    s.running,
    inp' = noInput.with("op", "stop"),
    s' = s.with("running", false).with("bound", 0).with("requested", 0)
      .with("granted", false).with("mounts", noMounts).with("refused", "").with("shown", idle),
  }

  action step: bool = any {
    nondet wanted = Set(0, 4100, 8787).oneOf()
    nondet granted = Set(true, false).oneOf()
    nondet mounts = Set(noMounts, readOnlyMounts, allMounts).oneOf()
    launchHost(wanted, 4100, granted, mounts),
    nondet expected = Set(s.revision, s.revision - 1).oneOf()
    nondet port = Set(0, 4100, 4200).oneOf()
    nondet requestedEnabled = Set(true, false).oneOf()
    commitHttp(expected, port, requestedEnabled),
    nondet broken = Set(true, false).oneOf()
    setBroken(broken),
    nondet hostOffset = Set(0, 1).oneOf()
    readBootstrap(hostOffset),
    stopHost,
  }

  // Independent of `document`. Stated from the wire facts alone.
  val safe: bool = all {
    s.shown.status != 200 or s.shown.boundPort == s.bound,
    s.shown.status != 200 or s.shown.revision == s.shown.serverRevision,
    s.shown.status != 200 or
      (s.shown.restartRequired ==
        (not(s.shown.isEnabled) or s.shown.configuredPort != s.shown.boundPort)),
    s.shown.status != 200 or s.granted or s.shown.revision == 0,
    s.shown.status != 200 or not(s.granted) or s.shown.revision == s.revision,
    s.shown.status == 200 or s.shown.capabilities == [],
    s.shown.status == 200 or s.shown.revision == 0,
  }

  run launchRead_run = init.then(launchHost(0, 4100, false, noMounts))
    .then(readBootstrap(0))
    .then(readBootstrap(0))
    .then(stopHost)
    .then(launchHost(8787, 0, false, allMounts))
    .then(readBootstrap(0))
    .expect(s.shown.configuredPort == 8787 and s.ownerReads == 0)

  run changeRead_run = init.then(launchHost(4100, 0, true, noMounts))
    .then(commitHttp(2, 4100, true))
    .then(readBootstrap(0))
    .then(commitHttp(3, 4200, true))
    .then(readBootstrap(0))
    .then(commitHttp(2, 4300, true))
    .then(readBootstrap(0))
    .expect(s.shown.configuredPort == 4200 and s.shown.revision == 4)

  run disableRestore_run = init.then(launchHost(4100, 0, true, noMounts))
    .then(commitHttp(2, 4100, true))
    .then(readBootstrap(0))
    .then(commitHttp(3, 4200, true))
    .then(readBootstrap(0))
    .then(commitHttp(4, 4100, false))
    .then(readBootstrap(0))
    .then(commitHttp(5, 4100, true))
    .then(readBootstrap(0))
    .expect(not(s.shown.restartRequired) and s.shown.revision == 6)

  run refusal_run = init.then(launchHost(0, 4100, true, noMounts))
    .then(readBootstrap(0))
    .then(readBootstrap(1))
    .then(setBroken(true))
    .then(readBootstrap(0))
    .then(setBroken(false))
    .then(readBootstrap(0))
    .then(stopHost)
    .then(readBootstrap(0))
    .expect(s.refused == "no_listener" and s.ownerReads == 3)

  run rebind_run = init.then(launchHost(0, 4100, true, noMounts))
    .then(commitHttp(2, 4200, true))
    .then(readBootstrap(0))
    .then(stopHost)
    .then(launchHost(4200, 0, true, noMounts))
    .then(readBootstrap(0))
    .expect(not(s.shown.restartRequired) and s.shown.boundPort == 4200)

  run mounts_run = init.then(launchHost(0, 4100, false, readOnlyMounts))
    .then(readBootstrap(0))
    .then(stopHost)
    .then(launchHost(0, 4100, false, allMounts))
    .then(readBootstrap(0))
    .expect(s.shown.capabilities.length() == 6)
}
