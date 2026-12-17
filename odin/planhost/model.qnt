// Bounded model of the single planhost admission decision
// (odin/planhost/design.md). Production operations modeled: open
// compiles once and admits once under a trusted profile; project then
// derives the checked numeric view from the admitted owner; run drives
// local.execute once through the run boundary (dispatch count and the
// projected prompt are observables, derived from the fixture, never
// assumed: the surface label is recorded and the effect count follows
// the admitted plan's agent steps); release drops the owner. Four
// surfaces (validate, inspect, serve, run) and two profiles (agent
// permission present or absent) observe the same decision for the same
// fixture bytes. A fifth fixture, revbranch, declares the otherwise
// (fallback) branch before the equality branch, pinning authored
// ordinal order in the projection. Replay consumes only the decoded
// inputs (op, surf, fix, prof), drives production ph.open/ph.project
// and local.execute, checks both revision and instance digests
// against independent SHA-256 framing, and compares every observable;
// expected fields never enter the state.
module model {
  var op: str
  var surf: str
  var fix: str
  var prof: str
  var plan: str
  var published: bool
  var diag: str
  var hasRelated: bool
  var entry: int
  var edges: str
  var stepNodes: str
  var nodeUses: str
  var maxIssues: int
  var revTag: str
  var dispatches: int
  var prompt: str

  action init = all {
    op' = "init", surf' = "", fix' = "", prof' = "", plan' = "",
    published' = false, diag' = "", hasRelated' = false, entry' = -1,
    edges' = "", stepNodes' = "", nodeUses' = "", maxIssues' = 0,
    revTag' = "", dispatches' = 0, prompt' = ""
  }

  // Fixtures: fanout admits under both profiles; agent admits only with
  // the agent profile; bad is the concurrency-3 schema fault; dup is a
  // duplicated top-level key whose diagnostic carries a related location.
  action open(s: str, f: str, p: str): bool = all {
    plan == "",
    op' = "open", surf' = s, fix' = f, prof' = p,
    plan' = if (f == "fanout" or f == "revbranch" or (f == "agent" and p == "check")) f else "",
    published' = (f == "fanout" or f == "revbranch" or (f == "agent" and p == "check")),
    diag' = if (f == "bad") "schemaInvalidValue"
      else if (f == "dup") "duplicateKey"
      else if (f == "agent" and p == "nocheck") "deniedAgent"
      else "",
    hasRelated' = (f == "dup"),
    entry' = if (f == "fanout" or f == "revbranch" or (f == "agent" and p == "check")) 0 else -1,
    edges' = if (f == "fanout") "0>1,1>2"
      else if (f == "revbranch") "0>2,0>1"
      else if (f == "agent" and p == "check") "0>1" else "",
    stepNodes' = if (f == "fanout") "0,1,1"
      else if (f == "revbranch") "0,1,1"
      else if (f == "agent" and p == "check") "0,1" else "",
    nodeUses' = if (f == "fanout") "1,2"
      else if (f == "revbranch") "1,2"
      else if (f == "agent" and p == "check") "1,1" else "",
    maxIssues' = if (f == "fanout" or f == "revbranch" or (f == "agent" and p == "check")) 256 else 0,
    revTag' = if (f == "fanout" or f == "revbranch" or (f == "agent" and p == "check")) f else "",
    dispatches' = 0, prompt' = ""
  }

  action project = all {
    plan != "",
    op' = "project", surf' = surf, fix' = fix, prof' = prof,
    plan' = plan, published' = published, diag' = diag,
    hasRelated' = hasRelated, entry' = entry, edges' = edges,
    stepNodes' = stepNodes, nodeUses' = nodeUses, maxIssues' = maxIssues,
    revTag' = revTag, dispatches' = dispatches, prompt' = prompt
  }

  action releasePlan = all {
    plan != "",
    op' = "release", surf' = "", fix' = "", prof' = "", plan' = "",
    published' = false, diag' = "", hasRelated' = false, entry' = -1,
    edges' = "", stepNodes' = "", nodeUses' = "", maxIssues' = 0,
    revTag' = "", dispatches' = 0, prompt' = ""
  }

  // The run boundary: local.execute over the admitted owner. A pure
  // (fanout/revbranch) plan dispatches zero agents with an empty
  // prompt; the admitted agent plan dispatches exactly once with the
  // projected prompt "hi" (the literal predecessor's text).
  action runStep(s: str): bool = all {
    plan != "",
    op' = "run", surf' = s, fix' = fix, prof' = prof,
    plan' = plan, published' = published, diag' = diag,
    hasRelated' = hasRelated, entry' = entry, edges' = edges,
    stepNodes' = stepNodes, nodeUses' = nodeUses, maxIssues' = maxIssues,
    revTag' = revTag,
    dispatches' = if (fix == "agent") 1 else 0,
    prompt' = if (fix == "agent") "hi" else ""
  }

  action stepOpen: bool = {
    nondet s = Set("validate", "inspect", "serve", "run").oneOf()
    nondet f = Set("fanout", "agent", "bad", "dup", "revbranch").oneOf()
    nondet p = Set("check", "nocheck").oneOf()
    open(s, f, p)
  }

  action stepRun: bool = {
    nondet s = Set("validate", "inspect", "serve", "run").oneOf()
    runStep(s)
  }

  action step = any { stepOpen, stepRun, project, releasePlan }

  val safe = and {
    (dispatches != 0) implies (fix == "agent" and dispatches == 1 and prompt == "hi"),
    Set("", "fanout", "agent", "revbranch").contains(plan),
    published == (plan != ""),
    (plan == "fanout") implies (entry == 0 and edges == "0>1,1>2"
      and stepNodes == "0,1,1" and nodeUses == "1,2" and maxIssues == 256
      and revTag == "fanout" and diag == "" and not(hasRelated)),
    (plan == "agent") implies (prof == "check" and entry == 0
      and edges == "0>1" and stepNodes == "0,1" and nodeUses == "1,1"
      and maxIssues == 256 and revTag == "agent" and diag == ""
      and not(hasRelated)),
    (op == "open" and fix == "bad") implies (plan == "" and not(published)
      and diag == "schemaInvalidValue" and not(hasRelated)),
    (op == "open" and fix == "dup") implies (plan == "" and not(published)
      and diag == "duplicateKey" and hasRelated),
    (op == "open" and fix == "agent" and prof == "nocheck") implies
      (plan == "" and not(published) and diag == "deniedAgent"),
    (op == "init" or op == "release") implies (plan == "" and surf == ""
      and fix == "" and prof == "" and diag == "" and not(hasRelated)
      and entry == -1 and edges == "" and stepNodes == "" and nodeUses == ""
      and maxIssues == 0 and revTag == "" and prompt == "" and dispatches == 0),
    (plan == "revbranch") implies (entry == 0 and edges == "0>2,0>1"
      and stepNodes == "0,1,1" and nodeUses == "1,2" and maxIssues == 256
      and revTag == "revbranch" and diag == "" and not(hasRelated)),
    (op == "run" and fix == "agent") implies (dispatches == 1 and prompt == "hi"),
    (op == "run" and fix != "agent") implies (dispatches == 0 and prompt == ""),
    (op == "open") implies (prompt == "" and dispatches == 0),
    (op == "project") implies (plan != "" and published)
  }

  run rejection_run = init.then(open("validate", "bad", "nocheck"))
    .expect(not(published) and diag == "schemaInvalidValue" and dispatches == 0)
    .then(open("inspect", "dup", "check"))
    .expect(not(published) and diag == "duplicateKey" and hasRelated)

  run denial_run = init.then(open("serve", "agent", "nocheck"))
    .expect(not(published) and plan == "" and diag == "deniedAgent")
    .then(open("validate", "agent", "check"))
    .expect(published and plan == "agent" and edges == "0>1")

  run publication_run = init.then(open("inspect", "fanout", "nocheck"))
    .expect(published and entry == 0 and maxIssues == 256 and revTag == "fanout")
    .then(project).expect(edges == "0>1,1>2" and stepNodes == "0,1,1")
    .then(releasePlan).expect(plan == "" and not(published))
    .then(open("run", "fanout", "check"))
    .expect(published and revTag == "fanout" and edges == "0>1,1>2")

  run wave_run = init.then(open("serve", "fanout", "check"))
    .expect(edges == "0>1,1>2" and stepNodes == "0,1,1" and nodeUses == "1,2")
    .then(project).expect(edges == "0>1,1>2" and dispatches == 0)
    .then(releasePlan)
    .then(open("run", "agent", "nocheck"))
    .expect(not(published) and diag == "deniedAgent" and dispatches == 0)

  run run_boundary_run = init.then(open("run", "fanout", "check"))
    .expect(published and dispatches == 0 and prompt == "")
    .then(project).expect(edges == "0>1,1>2" and dispatches == 0)
    .then(runStep("run"))
    .expect(dispatches == 0 and prompt == "" and edges == "0>1,1>2")
    .then(releasePlan).expect(plan == "" and not(published) and prompt == "")
    .then(open("run", "agent", "check"))
    .expect(published and plan == "agent" and dispatches == 0)
    .then(runStep("run"))
    .expect(dispatches == 1 and prompt == "hi" and edges == "0>1")
    .then(releasePlan)
    .then(open("inspect", "revbranch", "nocheck"))
    .expect(published and edges == "0>2,0>1" and stepNodes == "0,1,1")
    .then(project).expect(edges == "0>2,0>1")
    .then(runStep("run")).expect(dispatches == 0 and prompt == "")
}
