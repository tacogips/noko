// Independent finite model of memory record defaults. Requests name no root, an
// absolute root or a relative root. The world tracks the ambient directories
// and one database under each root. The model never reads the implementation.
// tests/memory_defaults/replay drives decide_legacy_policy from the decoded
// requests and compares the decision and the world.
module defaults {
  type Ask = { op:str, verb:str, root:str, home:str, links:bool, payload:str, output:str }
  type Answer = { outcome:str, root:str, dir:str, db:str, payload:str }
  type World = { dirs:bool, ambientDb:bool, explicitDb:bool }

  var world: World
  var ask: Ask
  var answer: Answer

  pure val verbs = Set("save", "load", "update", "search", "tags", "related-ids", "metadata",
    "history", "show-version", "restore-version", "undo", "redo", "retire-history")

  pure def mk(verb: str, root: str, payload: str): Ask =
    { op:"ask", verb:verb, root:root, home:"safe", links:false, payload:payload, output:"absent" }

  pure def refuse(why: str): Answer = { outcome:why, root:"none", dir:"none", db:"none", payload:"none" }
  pure def writes(verb: str): bool = verb == "save" or verb == "update"
  pure def versioned(verb: str): bool = Set("history", "show-version", "restore-version", "undo", "redo").contains(verb)
  pure def whenAbsent(verb: str, links: bool): str =
    if (verb == "save" and links) "link"
    else if (verb == "save") "create"
    else if (verb == "metadata") "describe"
    else if (Set("load", "search", "tags", "related-ids").contains(verb)) "empty"
    else "missing"

  pure def settle(w: World, a: Ask, choice: str): Answer = {
    val present = if (choice == "explicit") w.explicitDb else w.ambientDb and w.dirs
    val mode = if (writes(a.verb)) a.payload else "none"
    val kind = whenAbsent(a.verb, a.links)
    if (present) { outcome:"proceed", root:choice, dir:"none", db:"use", payload:mode }
    else if (kind == "link") refuse("link")
    else if (kind == "missing") refuse("not-found")
    else {
      outcome:"proceed", root:choice,
      dir:(if (kind == "create" and choice == "ambient" and not(w.dirs)) "create" else "none"),
      db:(if (kind == "create") "create" else "none"), payload:mode,
    }
  }

  pure def judge(w: World, a: Ask): Answer =
    if (a.output == "text" or (a.output != "absent" and not(versioned(a.verb)))) refuse("bad")
    else if (a.payload == "both") refuse("bad")
    else if (writes(a.verb) and a.payload == "absent") refuse("bad")
    else if (not(writes(a.verb)) and a.payload != "absent") refuse("bad")
    else if (a.verb == "retire-history" and a.root != "absolute") refuse("incomplete")
    else if (a.root == "relative") refuse("bad")
    else if (a.root == "absolute") settle(w, a, "explicit")
    else if (a.home == "unsafe") refuse("unsafe-home")
    else settle(w, a, "ambient")

  action init = all {
    world' = { dirs:false, ambientDb:false, explicitDb:false },
    ask' = { ...mk("load", "absent", "absent"), op:"init" },
    answer' = refuse("init"),
  }

  action perform(a: Ask): bool = {
    val r = judge(world, a)
    all {
      world' = {
        dirs: world.dirs or r.dir == "create",
        ambientDb: world.ambientDb or (r.db == "create" and r.root == "ambient"),
        explicitDb: world.explicitDb or (r.db == "create" and r.root == "explicit"),
      },
      ask' = a,
      answer' = r,
    }
  }

  action step = {
    nondet verb = oneOf(verbs)
    nondet root = oneOf(Set("absent", "absolute", "relative"))
    nondet home = oneOf(Set("safe", "unsafe"))
    nondet links = oneOf(Set(true, false))
    nondet payload = oneOf(Set("absent", "inline", "file", "both"))
    nondet output = oneOf(Set("absent", "absent", "json", "text"))
    perform({ op:"ask", verb:verb, root:root, home:home, links:links, payload:payload, output:output })
  }

  val safe = and {
    world.dirs == world.ambientDb,
    answer.dir == "create" implies and { ask.verb == "save", ask.root == "absent", ask.home == "safe", not(ask.links) },
    answer.db == "create" implies and { ask.verb == "save", not(ask.links) },
    (answer.outcome == "proceed" and ask.verb == "retire-history") implies ask.root == "absolute",
    (answer.outcome == "proceed" and answer.root == "ambient") implies ask.home == "safe",
  }

  run explicit_precedence_run = init
    .then(perform({ ...mk("save", "absolute", "inline"), home:"unsafe" }))
    .expect(answer.outcome == "proceed" and answer.root == "explicit" and not(world.dirs))
  run retire_explicit_run = init
    .then(perform(mk("save", "absent", "inline")))
    .then(perform(mk("retire-history", "absent", "absent")))
    .expect(answer.outcome == "incomplete")
  run save_creates_run = init
    .then(perform(mk("save", "absent", "file")))
    .then(perform(mk("load", "absent", "absent")))
    .expect(answer.db == "use" and world.dirs)
  run unsafe_home_run = init
    .then(perform({ ...mk("save", "absent", "inline"), home:"unsafe" }))
    .expect(answer.outcome == "unsafe-home" and not(world.dirs))
  run both_payloads_run = init
    .then(perform(mk("save", "absent", "both")))
    .expect(answer.outcome == "bad" and not(world.dirs))
  run absent_metadata_run = init
    .then(perform(mk("metadata", "absent", "absent")))
    .expect(answer.outcome == "proceed" and answer.dir == "none" and not(world.dirs))
  run output_text_run = init
    .then(perform(mk("save", "absent", "inline")))
    .then(perform({ ...mk("history", "absent", "absent"), output:"text" }))
    .expect(answer.outcome == "bad")
}
