// Local mesh administration. Durable state is the configuration, per
// environment peer, address, binding, policy, cache and queue rows, plus a
// synthetic clock. Every transition records its inputs and reply.
// One sub task with a fixed id stands for the tables of meshserve: a reset
// moves them to history, and is refused while the task is neither pending nor
// terminal. The status of an inserted task travels in `tags`.
module meshlocal {
  type Cfg = { present: bool, env: str, role: str }
  type Node = {
    peer: bool, id: str, role: str, addr: bool, binding: str, policy: str,
    cache: bool, dead: int, outbox: int
  }
  type Work = { task: str, history: int }
  type Inp = {
    op: str, env: str, id: str, role: str, addr: bool, reset: bool,
    tags: str, point: int, at: int
  }

  pure val ENVS = Set("a", "b")
  pure val RECEIVED = 1000
  pure val NO_WORK: Work = { task: "none", history: 0 }
  pure val NO_CFG: Cfg = { present: false, env: "", role: "" }
  pure val EMPTY: Node = {
    peer: false, id: "", role: "", addr: false, binding: "", policy: "",
    cache: false, dead: 0, outbox: 0
  }
  pure val BLANK: Inp = {
    op: "start", env: "", id: "", role: "", addr: false, reset: false,
    tags: "", point: 0, at: 0
  }

  var cfg: Cfg
  var envs: str -> Node
  var now: int
  var rep: str
  var health: str -> str
  var work: Work
  var inp: Inp

  pure def ageOf(at: int): int = if (at > RECEIVED) at - RECEIVED else 0

  pure def healthOfAge(age: int): str =
    if (age < 25000) "online" else if (age < 35000) "suspected" else "offline"

  pure def healthOf(node: Node, at: int): str =
    if (node.peer and node.cache) healthOfAge(ageOf(at)) else "unknown"

  pure def initReply(current: Cfg, tasks: Work, env: str, role: str, reset: bool): str =
    if (reset and tasks.task == "running") "Active_Work"
    else if (current.present and not(reset) and current.role != role) "Role_Change"
    else if (current.present and not(reset) and current.env != env) "Env_Change"
    else "None"

  pure def addReply(current: Cfg, nodes: str -> Node, env: str, id: str, role: str, addr: bool): str =
    if (not(current.present)) "Not_Initialized"
    else if (env == current.env) "Same_Env"
    else if (role == current.role) "Same_Role"
    else if (current.role == "main" and not(addr)) "Addr_Required"
    else if (nodes.get(env).peer and (nodes.get(env).id != id or nodes.get(env).role != role)) "Env_Conflict"
    else if (ENVS.exists(e => e != env and nodes.get(e).peer and nodes.get(e).id == id)) "Peer_Id_Conflict"
    else if (ENVS.exists(e => or {
      e == env and nodes.get(e).binding != "" and nodes.get(e).binding != id,
      e != env and nodes.get(e).binding == id,
    })) "Binding_Conflict"
    else "None"

  pure def added(nodes: str -> Node, env: str, id: str, role: str, addr: bool): str -> Node =
    nodes.setBy(env, node => { ...node, peer: true, id: id, role: role, addr: addr })

  // Removal keeps both queues.
  pure def removed(nodes: str -> Node, env: str): str -> Node =
    nodes.setBy(env, node => { ...EMPTY, dead: node.dead, outbox: node.outbox })

  action recordWork(newCfg: Cfg, newEnvs: str -> Node, newWork: Work, clock: int, reply: str, input: Inp): bool = all {
    cfg' = newCfg,
    envs' = newEnvs,
    now' = clock,
    rep' = reply,
    health' = ENVS.mapBy(e => healthOf(newEnvs.get(e), clock)),
    work' = newWork,
    inp' = input,
  }

  action recordStep(newCfg: Cfg, newEnvs: str -> Node, clock: int, reply: str, input: Inp): bool =
    recordWork(newCfg, newEnvs, work, clock, reply, input)

  action init = recordWork(NO_CFG, ENVS.mapBy(e => EMPTY), NO_WORK, 1000, "None", BLANK)

  action doInit(env: str, role: str, reset: bool): bool =
    val reply = initReply(cfg, work, env, role, reset)
    val newCfg = if (reply == "None") { present: true, env: env, role: role } else cfg
    val newEnvs = if (reply == "None" and reset) ENVS.mapBy(e => EMPTY) else envs
    val newWork =
      if (reply == "None" and reset and work.task != "none") { task: "none", history: work.history + 1 }
      else work
    recordWork(newCfg, newEnvs, newWork, now, reply, { ...BLANK, op: "init", env: env, role: role, reset: reset })

  // The same id every time: it is free again only when a reset retired it.
  action seedTask(status: str): bool = all {
    cfg.present,
    recordWork(cfg, envs, { ...work, task: status }, now, "None", { ...BLANK, op: "task", tags: status }),
  }

  action doAdd(env: str, id: str, role: str, addr: bool): bool =
    val reply = addReply(cfg, envs, env, id, role, addr)
    val newEnvs = if (reply == "None") added(envs, env, id, role, addr) else envs
    recordStep(cfg, newEnvs, now, reply, { ...BLANK, op: "add", env: env, id: id, role: role, addr: addr })

  action doRemove(env: str): bool =
    val newEnvs = if (cfg.present) removed(envs, env) else envs
    recordStep(cfg, newEnvs, now, "None", { ...BLANK, op: "remove", env: env })

  action doPolicy(env: str, tags: str): bool =
    val reply = if (envs.get(env).peer) "None" else "Not_Enrolled"
    val newEnvs = if (reply == "None") envs.setBy(env, node => { ...node, policy: tags }) else envs
    recordStep(cfg, newEnvs, now, reply, { ...BLANK, op: "policy", env: env, tags: tags })

  action seedCache(env: str): bool = all {
    envs.get(env).peer,
    not(envs.get(env).cache),
    recordStep(cfg, envs.setBy(env, node => { ...node, cache: true }), now, "None",
      { ...BLANK, op: "cache", env: env, role: envs.get(env).role }),
  }

  action seedBinding(env: str, id: str): bool = all {
    envs.get(env).peer,
    envs.get(env).binding == "",
    recordStep(cfg, envs.setBy(env, node => { ...node, binding: id }), now, "None",
      { ...BLANK, op: "binding", env: env, id: id }),
  }

  action seedQueues(env: str): bool = all {
    cfg.present,
    envs.get(env).dead < 2,
    recordStep(cfg, envs.setBy(env, node => { ...node, dead: node.dead + 1, outbox: node.outbox + 1 }), now, "None",
      { ...BLANK, op: "queues", env: env }),
  }

  action tick(clock: int): bool =
    recordStep(cfg, envs, clock, "None", { ...BLANK, op: "tick", at: clock })

  // An interrupted write leaves every durable row as it was.
  action faultAdd(env: str, id: str, role: str, addr: bool, point: int): bool = all {
    addReply(cfg, envs, env, id, role, addr) == "None",
    point <= (if (envs.get(env).peer) 1 else 2),
    recordStep(cfg, envs, now, "IO",
      { ...BLANK, op: "faultAdd", env: env, id: id, role: role, addr: addr, point: point }),
  }

  action faultRemove(env: str, point: int): bool = all {
    cfg.present,
    point <= 5,
    recordStep(cfg, envs, now, "IO", { ...BLANK, op: "faultRemove", env: env, point: point }),
  }

  // Seven deletes and the configuration, and two renames when tasks exist.
  action faultReset(env: str, role: str, point: int): bool = all {
    cfg.present,
    work.task != "running",
    point <= (if (work.task == "none") 8 else 10),
    recordStep(cfg, envs, now, "IO", { ...BLANK, op: "faultReset", env: env, role: role, point: point }),
  }

  action step = {
    nondet env = oneOf(ENVS)
    nondet localName = oneOf(Set("local", "a"))
    nondet role = oneOf(Set("main", "sub"))
    nondet id = oneOf(Set("id:1", "id:2"))
    nondet flag = oneOf(Set(true, false))
    nondet tags = oneOf(Set("rust", "rust,auth:cursor"))
    nondet clock = oneOf(Set(1000, 25999, 26000, 35999, 36000, 46001))
    nondet point = oneOf(1.to(10))
    nondet status = oneOf(Set("pending", "running", "terminal"))
    any {
      doInit(localName, role, flag),
      doAdd(env, id, role, flag),
      doRemove(env),
      doPolicy(env, tags),
      seedCache(env),
      seedBinding(env, id),
      seedQueues(env),
      seedTask(status),
      tick(clock),
      faultAdd(env, id, role, flag, point),
      faultRemove(env, point),
      faultReset(localName, role, point),
    }
  }

  val safe = and {
    ENVS.forall(e => envs.get(e).peer implies and {
      cfg.present, envs.get(e).role != cfg.role, e != cfg.env,
    }),
    ENVS.forall(e => envs.get(e).binding != "" implies envs.get(e).peer),
    ENVS.forall(e => ENVS.forall(f =>
      (e != f and envs.get(e).peer and envs.get(f).peer) implies envs.get(e).id != envs.get(f).id)),
  }

  run initRefusalTest =
    init
      .then(doInit("local", "main", false))
      .then(doInit("local", "main", false))
      .then(doInit("local", "sub", false))
      .then(doInit("a", "main", false))
      .then(doInit("local", "sub", true))

  run missingStoreTest =
    init
      .then(doAdd("a", "id:1", "sub", true))
      .then(doPolicy("a", "rust"))
      .then(doRemove("a"))

  run conflictTest =
    init
      .then(doInit("local", "main", false))
      .then(doAdd("a", "id:1", "sub", true))
      .then(doAdd("b", "id:1", "sub", true))
      .then(doAdd("a", "id:2", "sub", true))
      .then(doAdd("a", "id:1", "main", true))
      .then(doAdd("b", "id:2", "sub", false))
      .then(seedBinding("a", "id:2"))
      .then(doAdd("b", "id:2", "sub", true))
      .then(doAdd("a", "id:1", "sub", true))

  run sameEnvTest =
    init
      .then(doInit("a", "main", false))
      .then(doAdd("a", "id:1", "sub", true))

  run scopedRemoveTest =
    init
      .then(doInit("local", "main", false))
      .then(doAdd("a", "id:1", "sub", true))
      .then(doAdd("b", "id:2", "sub", true))
      .then(seedCache("a"))
      .then(seedCache("b"))
      .then(doPolicy("a", "rust"))
      .then(doPolicy("b", "rust,auth:cursor"))
      .then(seedQueues("a"))
      .then(doRemove("a"))
      .then(doRemove("a"))

  run thresholdTest =
    init
      .then(doInit("local", "main", false))
      .then(doAdd("a", "id:1", "sub", true))
      .then(seedCache("a"))
      .then(tick(25999))
      .then(tick(26000))
      .then(tick(35999))
      .then(tick(36000))
      .then(tick(46001))

  run faultTest =
    init
      .then(doInit("local", "main", false))
      .then(faultAdd("a", "id:1", "sub", true, 2))
      .then(doAdd("a", "id:1", "sub", true))
      .then(faultAdd("a", "id:1", "sub", true, 1))
      .then(seedQueues("a"))
      .then(faultRemove("a", 5))
      .then(faultReset("local", "main", 8))

  run resetTest =
    init
      .then(doInit("local", "main", false))
      .then(doAdd("a", "id:1", "sub", true))
      .then(seedCache("a"))
      .then(doPolicy("a", "rust"))
      .then(seedQueues("a"))
      .then(seedQueues("b"))
      .then(doInit("local", "main", true))
      .then(doInit("local", "main", true))

  run isolationTest =
    init
      .then(doInit("local", "sub", false))
      .then(seedTask("running"))
      .then(doInit("a", "sub", true))
      .then(seedTask("pending"))
      .then(faultReset("a", "sub", 10))
      .then(doInit("a", "sub", true))
      .then(seedTask("terminal"))
      .then(doInit("a", "sub", true))
      .then(seedTask("pending"))
}
