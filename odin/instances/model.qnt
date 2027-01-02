// Quint model of the workflow instance key transition
// (docs/migration/noko-instances-graphql.md). Four keys form two partitions:
// index 0 is user a, 1 is user b, 2 is project a, 3 is project b. Every step
// records its inputs, reason and effect. `full` stands for a store that already
// holds 4096 keys. odin/instances/replay drives the production decision with
// only these inputs and compares every observable.
module model {
  var op: str
  var inVerb: str
  var inScope: str
  var inIdent: str
  var inExpected: int
  var inBinding: int
  var inName: int
  var inFull: bool
  var keyState: List[str]
  var keyRev: List[int]
  var keyBind: List[int]
  var keyName: List[int]
  var why: str
  var fx: str

  val usedKeys = keyState.foldl(0, (acc, s) => if (s != "unused") acc + 1 else acc)

  action init: bool = all {
    op' = "init",
    inVerb' = "show",
    inScope' = "user",
    inIdent' = "a",
    inExpected' = 0,
    inBinding' = 0,
    inName' = 0,
    inFull' = false,
    keyState' = ["unused", "unused", "unused", "unused"],
    keyRev' = [0, 0, 0, 0],
    keyBind' = [0, 0, 0, 0],
    keyName' = [0, 0, 0, 0],
    why' = "none",
    fx' = "none",
  }

  action request(verb: str, sc: str, ident: str, expected: int, binding: int, label: int, full: bool): bool = {
    val k = (if (sc == "user") 0 else 2) + (if (ident == "a") 0 else 1)
    val prior = keyState[k]
    val used = if (full) 4096 else usedKeys
    val reason =
      if (verb == "create" and prior == "live") "alreadyExists"
      else if (verb != "create" and prior != "live") "notFound"
      else if (verb == "show") "none"
      else if (expected != keyRev[k]) "stale"
      else if (prior == "unused" and used >= 4096) "limit"
      else "none"
    val change =
      if (reason != "none" or verb == "show") "none"
      else if (verb == "create") "install"
      else if (verb == "update") "rename"
      else "tombstone"
    all {
      op' = "request",
      inVerb' = verb,
      inScope' = sc,
      inIdent' = ident,
      inExpected' = expected,
      inBinding' = binding,
      inName' = label,
      inFull' = full,
      why' = reason,
      fx' = change,
      keyState' =
        if (change == "install" or change == "rename") keyState.replaceAt(k, "live")
        else if (change == "tombstone") keyState.replaceAt(k, "deleted")
        else keyState,
      keyRev' = if (change != "none") keyRev.replaceAt(k, keyRev[k] + 1) else keyRev,
      keyBind' =
        if (change == "install") keyBind.replaceAt(k, binding)
        else if (change == "tombstone") keyBind.replaceAt(k, 0)
        else keyBind,
      keyName' =
        if (change == "install" or change == "rename") keyName.replaceAt(k, label)
        else if (change == "tombstone") keyName.replaceAt(k, 0)
        else keyName,
    }
  }

  action step: bool = {
    nondet verb = Set("create", "show", "update", "remove").oneOf()
    nondet sc = Set("user", "project").oneOf()
    nondet ident = Set("a", "b").oneOf()
    nondet expected = 0.to(4).oneOf()
    nondet binding = Set(1, 2).oneOf()
    nondet label = Set(1, 2).oneOf()
    nondet fill = 0.to(7).oneOf()
    request(verb, sc, ident, expected, binding, label, fill == 0)
  }

  val safe = all {
    0.to(3).forall(i => (keyState[i] == "unused") == (keyRev[i] == 0)),
    0.to(3).forall(i => keyState[i] != "live" implies (keyBind[i] == 0 and keyName[i] == 0)),
    0.to(3).forall(i => keyState[i] == "live" implies (keyBind[i] > 0 and keyName[i] > 0)),
    fx != "none" implies why == "none",
  }

  run lifecycle_run = init
    .then(request("create", "user", "a", 0, 1, 1, false)).expect(fx == "install" and keyRev[0] == 1)
    .then(request("update", "user", "a", 1, 2, 2, false)).expect(fx == "rename" and keyRev[0] == 2 and keyBind[0] == 1)
    .then(request("remove", "user", "a", 2, 1, 1, false)).expect(fx == "tombstone" and keyRev[0] == 3)
    .then(request("create", "user", "a", 3, 2, 1, false)).expect(fx == "install" and keyRev[0] == 4)
    .then(request("update", "user", "a", 1, 1, 2, false)).expect(why == "stale" and keyRev[0] == 4 and safe)
    .then(request("remove", "user", "a", 3, 1, 1, false)).expect(why == "stale" and keyState[0] == "live" and safe)

  run already_exists_run = init
    .then(request("create", "user", "a", 0, 1, 1, false))
    .then(request("create", "user", "a", 1, 2, 2, false))
    .expect(why == "alreadyExists" and keyRev[0] == 1 and keyBind[0] == 1 and safe)

  run not_found_run = init
    .then(request("show", "user", "a", 0, 1, 1, false)).expect(why == "notFound")
    .then(request("update", "user", "a", 0, 1, 1, false)).expect(why == "notFound")
    .then(request("create", "user", "a", 0, 1, 1, false))
    .then(request("show", "user", "a", 0, 1, 1, false)).expect(why == "none" and fx == "none")
    .then(request("remove", "user", "a", 1, 1, 1, false))
    .then(request("show", "user", "a", 2, 1, 1, false)).expect(why == "notFound" and keyRev[0] == 2)
    .then(request("remove", "user", "a", 2, 1, 1, false)).expect(why == "notFound" and keyRev[0] == 2 and safe)

  run stale_denial_run = init
    .then(request("create", "user", "a", 0, 1, 1, false))
    .then(request("update", "user", "a", 0, 1, 2, false))
    .expect(why == "stale" and keyRev[0] == 1 and keyName[0] == 1 and safe)

  run full_store_run = init
    .then(request("create", "user", "a", 0, 1, 1, true))
    .expect(why == "limit" and keyState[0] == "unused" and safe)

  run full_reuse_run = init
    .then(request("create", "user", "a", 0, 1, 1, false))
    .then(request("remove", "user", "a", 1, 1, 1, false))
    .then(request("create", "user", "a", 2, 2, 2, true))
    .expect(why == "none" and keyRev[0] == 3 and safe)

  run isolation_run = init
    .then(request("create", "user", "a", 0, 1, 1, false))
    .then(request("create", "project", "a", 0, 2, 2, false)).expect(why == "none" and keyRev[2] == 1)
    .then(request("update", "project", "a", 1, 1, 1, false))
    .expect(keyRev[0] == 1 and keyName[0] == 1 and keyRev[2] == 2)
    .then(request("show", "project", "b", 0, 1, 1, false)).expect(why == "notFound" and safe)

  run race_fresh_first_run = init
    .then(request("create", "user", "b", 0, 1, 1, false))
    .then(request("update", "user", "b", 1, 1, 2, false)).expect(why == "none")
    .then(request("update", "user", "b", 1, 1, 1, false)).expect(why == "stale" and keyName[1] == 2 and safe)

  run race_stale_first_run = init
    .then(request("create", "user", "b", 0, 1, 1, false))
    .then(request("update", "user", "b", 1, 1, 2, false))
    .then(request("remove", "user", "b", 1, 1, 1, false)).expect(why == "stale")
    .then(request("update", "user", "b", 2, 1, 1, false)).expect(why == "none" and keyRev[1] == 3 and safe)

  run tombstone_run = init
    .then(request("create", "user", "a", 0, 1, 1, false))
    .then(request("remove", "user", "a", 1, 1, 1, false))
    .then(request("create", "user", "a", 0, 2, 2, false))
    .expect(why == "stale" and keyState[0] == "deleted" and keyRev[0] == 2 and safe)
}
