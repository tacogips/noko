// Two callers, one user workflow and one package workflow. Every event records
// the outcome that odin/workflowcli must reproduce.
module workflowcli {
  type Entry = { live: bool, kind: str, pkgScope: str, root: str, claimed: bool, active: bool, revision: int }
  type Event = {
    op: str, wf: str, caller: str, scope: str, arg: str, expected: int,
    outcome: str, listed: List[str], wasMutable: bool,
  }

  var entries: str -> Entry
  var observed: Event

  pure val ids = List("alpha", "beta")
  pure val projectRoot = "/p"

  pure def event(op: str, wf: str, caller: str, scope: str, arg: str, expected: int, outcome: str,
                 listed: List[str], wasMutable: bool): Event =
    { op: op, wf: wf, caller: caller, scope: scope, arg: arg, expected: expected, outcome: outcome,
      listed: listed, wasMutable: wasMutable }

  pure def visible(e: Entry, scope: str): bool =
    e.live and (
      if (e.kind == "user") scope == "auto"
      else if (e.pkgScope == "user") (scope == "auto" or scope == "user")
      else if (e.pkgScope == "project") ((scope == "auto" or scope == "project") and e.root == projectRoot)
      else false
    )

  pure def mutable(e: Entry): bool = e.kind == "user" and not(e.claimed)

  pure def activationMatches(e: Entry, wanted: str): bool =
    if (wanted == "active") e.active
    else if (wanted == "deactivated") not(e.active)
    else true

  // The owner holds every right. The reader may only read.
  pure def hasSource(caller: str): bool = caller == "owner"

  action init = all {
    entries' = Map(
      "alpha" -> { live: true, kind: "user", pkgScope: "none", root: "", claimed: false, active: true, revision: 1 },
      "beta" -> { live: true, kind: "package", pkgScope: "user", root: "", claimed: false, active: true, revision: 1 }
    ),
    observed' = event("init", "alpha", "owner", "auto", "", 0, "Admitted", List(), false),
  }

  action listWorkflows(scope: str, wanted: str): bool = all {
    entries' = entries,
    observed' = event("list", "alpha", "reader", scope, wanted, 0, "Admitted",
      ids.select(wf => visible(entries.get(wf), scope) and activationMatches(entries.get(wf), wanted)), false),
  }

  action showWorkflow(wf: str, caller: str, scope: str): bool =
    val outcome =
      if (not(hasSource(caller))) "Forbidden"
      else if (not(visible(entries.get(wf), scope))) "Missing"
      else "Admitted"
    all {
      entries' = entries,
      observed' = event("show", wf, caller, scope, "", 0, outcome, List(), false),
    }

  // arg is the authored ID of the replacement. expected 0 is unfenced.
  action updateWorkflow(wf: str, caller: str, arg: str, expected: int): bool =
    val e = entries.get(wf)
    val outcome =
      if (not(hasSource(caller))) "Forbidden"
      else if (arg != wf) "IdMismatch"
      else if (not(e.live)) "Missing"
      else if (not(mutable(e))) "Ownership"
      else if (expected != 0 and expected != e.revision) "Stale"
      else "Admitted"
    all {
      entries' = if (outcome == "Admitted") entries.set(wf, e.with("revision", e.revision + 1)) else entries,
      observed' = event("update", wf, caller, "auto", arg, expected, outcome, List(), e.live and mutable(e)),
    }

  action deleteWorkflow(wf: str, caller: str): bool =
    val e = entries.get(wf)
    val outcome =
      if (caller != "owner") "Forbidden"
      else if (not(e.live)) "Missing"
      else if (not(mutable(e))) "Ownership"
      else "Admitted"
    all {
      entries' = if (outcome == "Admitted")
        entries.set(wf, e.with("live", false).with("revision", e.revision + 1)) else entries,
      observed' = event("delete", wf, caller, "auto", "", 0, outcome, List(), e.live and mutable(e)),
    }

  action restoreWorkflow(wf: str, consent: str): bool =
    val e = entries.get(wf)
    val outcome =
      if (not(e.live)) "Missing"
      else if (consent != "yes") "Consent"
      else if (not(mutable(e))) "Ownership"
      else "Admitted"
    all {
      entries' = if (outcome == "Admitted") entries.set(wf, e.with("revision", e.revision + 1)) else entries,
      observed' = event("restore", wf, "owner", "auto", consent, 0, outcome, List(), e.live and mutable(e)),
    }

  // arg is the removed flag and scope carries the verb.
  action removedFlagCall(verb: str, flag: str): bool = all {
    entries' = entries,
    observed' = event("removed", "alpha", "owner", verb, flag, 0, "RemovedFlag", List(), false),
  }

  // Store facts that other writers establish.
  action claimEntry(wf: str): bool = all {
    entries' = entries.set(wf, entries.get(wf).with("claimed", true)),
    observed' = event("claim", wf, "owner", "auto", "", 0, "Admitted", List(), false),
  }

  action deactivateEntry(wf: str): bool = all {
    entries' = entries.set(wf, entries.get(wf).with("active", false)),
    observed' = event("deactivate", wf, "owner", "auto", "", 0, "Admitted", List(), false),
  }

  action installProject(root: str): bool = all {
    entries' = entries.set("beta", entries.get("beta").with("pkgScope", "project").with("root", root)),
    observed' = event("install", "beta", "owner", "auto", root, 0, "Admitted", List(), false),
  }

  action step = {
    nondet wf = oneOf(Set("alpha", "beta"))
    nondet caller = oneOf(Set("owner", "reader"))
    nondet scope = oneOf(Set("auto", "user", "project"))
    nondet wanted = oneOf(Set("any", "active", "deactivated"))
    nondet expected = oneOf(Set(0, 1, 2, 3))
    nondet authored = oneOf(Set("alpha", "beta"))
    nondet consent = oneOf(Set("yes", "no"))
    nondet root = oneOf(Set("/p", "/q"))
    nondet verb = oneOf(Set("list", "show", "update", "delete", "restore"))
    nondet flag = oneOf(Set("--workflow-definition-dir", "--session-store", "--mutable", "--exclude-mutable"))
    any {
      listWorkflows(scope, wanted),
      showWorkflow(wf, caller, scope),
      updateWorkflow(wf, caller, authored, expected),
      deleteWorkflow(wf, caller),
      restoreWorkflow(wf, consent),
      removedFlagCall(verb, flag),
      claimEntry(wf),
      deactivateEntry(wf),
      installProject(root),
    }
  }

  val safe = and {
    (Set("update", "delete", "restore").contains(observed.op) and observed.outcome == "Admitted")
      implies observed.wasMutable,
    ids.indices().forall(i => entries.get(ids[i]).revision >= 1),
    (observed.op == "list") implies
      observed.listed.indices().forall(i => visible(entries.get(observed.listed[i]), observed.scope)),
  }

  run listing_run = init
    .then(listWorkflows("auto", "any"))
    .then(showWorkflow("alpha", "owner", "auto"))
    .then(showWorkflow("alpha", "reader", "auto"))
    .then(deactivateEntry("alpha"))
    .then(listWorkflows("auto", "active"))
    .then(listWorkflows("auto", "deactivated"))
    .then(showWorkflow("alpha", "owner", "auto"))

  run scope_hiding_run = init
    .then(listWorkflows("user", "any"))
    .then(showWorkflow("alpha", "owner", "user"))
    .then(showWorkflow("beta", "owner", "user"))
    .then(installProject("/q"))
    .then(listWorkflows("project", "any"))
    .then(installProject("/p"))
    .then(listWorkflows("project", "any"))
    .then(showWorkflow("beta", "owner", "user"))

  run ownership_run = init
    .then(updateWorkflow("beta", "owner", "beta", 0))
    .then(deleteWorkflow("beta", "owner"))
    .then(restoreWorkflow("alpha", "no"))
    .then(restoreWorkflow("alpha", "yes"))
    .then(claimEntry("alpha"))
    .then(updateWorkflow("alpha", "owner", "alpha", 0))
    .then(deleteWorkflow("alpha", "owner"))
    .then(restoreWorkflow("alpha", "yes"))

  run revision_fence_run = init
    .then(updateWorkflow("alpha", "reader", "alpha", 1))
    .then(updateWorkflow("alpha", "owner", "beta", 1))
    .then(updateWorkflow("alpha", "owner", "alpha", 1))
    .then(updateWorkflow("alpha", "owner", "alpha", 1))
    .then(updateWorkflow("alpha", "owner", "alpha", 2))
    .then(updateWorkflow("alpha", "owner", "alpha", 0))

  run tombstone_run = init
    .then(deleteWorkflow("alpha", "reader"))
    .then(deleteWorkflow("alpha", "owner"))
    .then(listWorkflows("auto", "any"))
    .then(showWorkflow("alpha", "owner", "auto"))
    .then(updateWorkflow("alpha", "owner", "alpha", 0))
    .then(deleteWorkflow("alpha", "owner"))
    .then(restoreWorkflow("alpha", "yes"))

  run removed_flag_run = init
    .then(removedFlagCall("list", "--workflow-definition-dir"))
    .then(removedFlagCall("show", "--session-store"))
    .then(removedFlagCall("update", "--mutable"))
    .then(removedFlagCall("delete", "--exclude-mutable"))
    .then(removedFlagCall("restore", "--mutable"))
}
