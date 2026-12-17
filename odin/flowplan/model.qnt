// Bounded R1 fixtures. Build only into an empty owner. The alternate
// branch or fanout worker is an agent requiring reviewer and dependency D.
// Entry is a literal. Step order is entry, equal, fallback (or worker, join).
// The wave has two identical items with concurrency two. Route decisions
// here follow successful admission as a consumer policy. They grant no
// launch authority. Replay consumes only op and arg, never the post-state.
module model {
  var op: str
  var arg: str
  var plan: str
  var allowed: bool
  var result: str
  var target: int
  var joinStep: int
  var lastCaps: str

  action init = all {
    op' = "init", arg' = "", plan' = "", allowed' = false,
    result' = "empty", target' = -1, joinStep' = -1, lastCaps' = ""
  }

  // badTail has an invalid final JSON token after an unresolved reference.
  // Parsing must finish before semantic resolution can win.
  action build(kind: str): bool = all {
    plan == "",
    op' = "build", arg' = kind,
    plan' = if (kind == "badTail") "" else kind,
    result' = if (kind == "badTail") "syntax" else "published",
    allowed' = false, target' = -1, joinStep' = -1, lastCaps' = ""
  }

  action admit(caps: str): bool = all {
    op' = "admit", arg' = caps, lastCaps' = caps,
    plan' = plan, target' = -1, joinStep' = -1,
    allowed' = (plan != "" and caps == "full"),
    result' = if (plan == "") "invalidHandle"
      else if (caps == "duplicate") "duplicateId"
      else if (caps == "noRole") "denyRole"
      else if (caps == "noDependency") "denyDependency"
      else if (caps == "noAgent") "denyAgent"
      else "admitted"
  }

  action route(output: str): bool = all {
    allowed,
    op' = "route", arg' = output, plan' = plan,
    lastCaps' = lastCaps, allowed' = allowed,
    result' = if (plan == "wave") "fanout" else "local",
    target' = if (plan == "wave" or output == "yes") 1 else 2,
    joinStep' = if (plan == "wave") 2 else -1
  }

  action releasePlan = all {
    plan != "",
    op' = "release", arg' = "", plan' = "", lastCaps' = "",
    allowed' = false, result' = "released", target' = -1, joinStep' = -1
  }

  action step = any {
    build("pair"), build("reversed"), build("wave"), build("badTail"),
    admit("full"), admit("noRole"), admit("noDependency"),
    admit("noAgent"), admit("duplicate"),
    route("yes"), route("yet"), releasePlan
  }

  val safe = and {
    Set("", "pair", "reversed", "wave").contains(plan),
    allowed == (plan != "" and lastCaps == "full"),
    (op == "build" and arg == "badTail") implies (plan == "" and result == "syntax"),
    (op == "build" and arg != "badTail") implies (plan == arg and result == "published"),
    (op == "release" or op == "init") implies (plan == "" and lastCaps == ""),
    (op == "admit" and plan == "") implies (result == "invalidHandle"),
    (op == "admit" and plan != "") implies Set(
      ("full","admitted"), ("noRole","denyRole"), ("noDependency","denyDependency"),
      ("noAgent","denyAgent"), ("duplicate","duplicateId")).contains((arg,result)),
    (op != "route") implies (target == -1 and joinStep == -1),
    (op == "route") implies (allowed and
      ((plan == "wave" and result == "fanout" and target == 1 and joinStep == 2)
       or (Set("pair","reversed").contains(plan) and result == "local" and joinStep == -1
           and Set(("yes",1), ("yet",2)).contains((arg,target)))))
  }

  run malformed_run = init.then(build("badTail")).expect(plan == "" and result == "syntax")
    .then(admit("full")).expect(result == "invalidHandle" and not(allowed))
  run untaken_run = init.then(build("pair")).then(admit("noRole"))
    .expect(not(allowed) and result == "denyRole")
    .then(admit("noDependency")).expect(result == "denyDependency")
    .then(admit("noAgent")).expect(result == "denyAgent")
    .then(admit("full")).then(route("yes")).expect(target == 1)
  run reversed_run = init.then(build("reversed")).then(admit("full"))
    .then(route("yet")).expect(target == 2)
    .then(route("yes")).expect(target == 1)
    .then(admit("duplicate")).expect(not(allowed) and result == "duplicateId")
  run wave_run = init.then(build("wave")).then(admit("full"))
    .then(route("yes")).expect(target == 1 and joinStep == 2)
    .then(releasePlan).then(admit("full")).expect(result == "invalidHandle")
    .then(build("pair")).expect(not(allowed))
}
