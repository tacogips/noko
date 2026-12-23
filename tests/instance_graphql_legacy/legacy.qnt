// Model of the historical GraphQL callers
// (docs/migration/noko-instance-public-compatibility.md). Key 0 is the user
// partition and key 1 the project partition of one identity. The launch
// partition is user and the granted catalog is the user one. Every step records
// its inputs. replay drives the production decisions from those inputs alone.
module legacy {
  var op: str
  var inVerb: str
  var inScope: str
  var inHasRevision: bool
  var inExpected: int
  var inCatalog: bool
  var inExtra: bool
  var inHasSelector: bool
  var inSelector: str
  var inWorkflow: int
  var inPatch: int
  var keyState: List[str]
  var keyRev: List[int]
  var keyBind: List[int]
  var keySelector: List[str]
  var keyVars: List[int]
  var why: str
  var fx: str

  action init: bool = all {
    op' = "init",
    inVerb' = "show",
    inScope' = "none",
    inHasRevision' = false,
    inExpected' = 0,
    inCatalog' = false,
    inExtra' = false,
    inHasSelector' = false,
    inSelector' = "auto",
    inWorkflow' = 0,
    inPatch' = 0,
    keyState' = ["unused", "unused"],
    keyRev' = [0, 0],
    keyBind' = [0, 0],
    keySelector' = ["auto", "auto"],
    keyVars' = [0, 0],
    why' = "none",
    fx' = "none",
  }

  // Variables are a two name set encoded as a bit pattern.
  pure def merged(held: int, patch: int): int =
    if (patch == 0 or held == patch) held
    else if (held == 0) patch
    else 3

  action request(verb: str, sc: str, hasRevision: bool, expected: int, catalog: bool, extra: bool,
                 hasSelector: bool, selector: str, workflow: int, patch: int): bool = {
    val partitionOk = sc != "project" or (catalog and extra)
    val k = if (sc == "project") 1 else 0
    val prior = keyState[k]
    val live = prior == "live"
    val chosen =
      if (hasSelector) selector
      else if (verb == "update") keySelector[k]
      else "auto"
    val rebind = verb == "update" and live and (workflow > 0 or (hasSelector and selector != keySelector[k]))
    val admits = verb == "create" or rebind
    val reason =
      if (not(partitionOk)) "scope"
      else if (verb != "show" and not(hasRevision) and not(catalog)) "revisionRequired"
      else if (verb == "create" and live) "alreadyExists"
      else if (verb != "create" and not(live)) "notFound"
      else if (verb != "show" and hasRevision and expected != keyRev[k]) "stale"
      else if (admits and not(catalog and (chosen == "auto" or chosen == "user"))) "selector"
      else "none"
    val change =
      if (reason != "none" or verb == "show") "none"
      else if (verb == "create") "install"
      else if (verb == "update") "rename"
      else "tombstone"
    val kept = if (change == "tombstone") 0 else keyVars[k]
    all {
      op' = "request",
      inVerb' = verb,
      inScope' = sc,
      inHasRevision' = hasRevision,
      inExpected' = expected,
      inCatalog' = catalog,
      inExtra' = extra,
      inHasSelector' = hasSelector,
      inSelector' = selector,
      inWorkflow' = workflow,
      inPatch' = patch,
      why' = reason,
      fx' = change,
      keyState' =
        if (change == "install" or change == "rename") keyState.replaceAt(k, "live")
        else if (change == "tombstone") keyState.replaceAt(k, "deleted")
        else keyState,
      keyRev' = if (change != "none") keyRev.replaceAt(k, keyRev[k] + 1) else keyRev,
      keyBind' =
        if (change == "install" or (change == "rename" and rebind and workflow > 0)) keyBind.replaceAt(k, workflow)
        else if (change == "tombstone") keyBind.replaceAt(k, 0)
        else keyBind,
      keySelector' =
        if (change == "install") keySelector.replaceAt(k, chosen)
        else if (change == "rename" and hasSelector) keySelector.replaceAt(k, selector)
        else if (change == "tombstone") keySelector.replaceAt(k, "auto")
        else keySelector,
      keyVars' =
        if (change == "install") keyVars.replaceAt(k, patch)
        else if (change == "rename") keyVars.replaceAt(k, merged(keyVars[k], patch))
        else keyVars.replaceAt(k, kept),
    }
  }

  action step: bool = {
    nondet verb = Set("create", "show", "update", "remove").oneOf()
    nondet sc = Set("none", "user", "project").oneOf()
    nondet hasRevision = Set(true, false).oneOf()
    nondet expected = 0.to(4).oneOf()
    nondet catalog = Set(true, true, false).oneOf()
    nondet extra = Set(true, false).oneOf()
    nondet hasSelector = Set(true, false).oneOf()
    nondet selector = Set("auto", "user", "project").oneOf()
    nondet workflow = Set(1, 2).oneOf()
    nondet patch = 0.to(2).oneOf()
    // An update may omit its workflow. A create always names one.
    nondet named = Set(true, false).oneOf()
    request(verb, sc, hasRevision, expected, catalog, extra, hasSelector, selector,
      if (verb == "create" or named) workflow else 0, patch)
  }

  val safe = all {
    0.to(1).forall(i => (keyState[i] == "unused") == (keyRev[i] == 0)),
    0.to(1).forall(i => keyState[i] != "live" implies (keyBind[i] == 0 and keyVars[i] == 0)),
    0.to(1).forall(i => keyState[i] == "live" implies keyBind[i] > 0),
    fx != "none" implies why == "none",
  }

  run journey_run = init
    .then(request("create", "none", false, 0, true, false, false, "auto", 1, 1)).expect(fx == "install")
    .then(request("update", "user", false, 0, true, false, false, "auto", 0, 2))
    .expect(keyRev[0] == 2 and keyVars[0] == 3)
    .then(request("update", "none", false, 0, true, false, false, "auto", 2, 0)).expect(keyBind[0] == 2)
    .then(request("remove", "none", false, 0, true, false, false, "auto", 0, 0)).expect(keyVars[0] == 0)
    .then(request("create", "none", false, 0, true, false, false, "auto", 1, 0))
    .expect(keyRev[0] == 5 and keyVars[0] == 0 and safe)

  run partitions_run = init
    .then(request("create", "user", false, 0, true, true, false, "auto", 1, 1))
    .then(request("create", "project", false, 0, true, true, false, "auto", 2, 2))
    .expect(keyBind[0] == 1 and keyBind[1] == 2)
    .then(request("update", "project", true, 1, true, true, false, "auto", 0, 1))
    .expect(keyRev[0] == 1 and keyVars[1] == 3)
    .then(request("show", "user", false, 0, true, true, false, "auto", 0, 0)).expect(why == "none" and safe)

  run stale_run = init
    .then(request("create", "none", false, 0, true, false, false, "auto", 1, 1))
    .then(request("update", "none", true, 0, true, false, false, "auto", 0, 2))
    .expect(why == "stale" and keyRev[0] == 1 and keyVars[0] == 1 and safe)

  run refusals_run = init
    .then(request("create", "project", false, 0, true, false, false, "auto", 1, 0)).expect(why == "scope")
    .then(request("create", "none", false, 0, false, false, false, "auto", 1, 0))
    .expect(why == "revisionRequired")
    .then(request("create", "none", false, 0, true, false, true, "project", 1, 0)).expect(why == "selector")
    .then(request("create", "none", false, 0, true, false, true, "user", 1, 0)).expect(why == "none")
    .then(request("update", "none", false, 0, true, false, true, "project", 0, 0))
    .expect(why == "selector" and keySelector[0] == "user" and safe)
}
