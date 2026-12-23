// One waiting task, one claim, heartbeats, settlement and exact retry.
// phase: 0 unclaimed, 1 authorized, 2 settled.
module Attempt {
  type Obs = { ver: int, rev: int, phase: int, fence: int, generation: int, expiry: int, now: int, writes: int, reason: str }
  type Input = { op: str, staleVer: bool, staleRev: bool, sourceOk: bool, bound: bool, cred: bool, good: bool, dt: int }

  var s: Obs
  var inp: Input

  pure val TTL = 300000

  pure def refuse(o: Obs, why: str): Obs = { ...o, reason: why }

  pure def claim(o: Obs, i: Input): Obs =
    if (i.staleVer) refuse(o, "Stale_Version")
    else if (i.staleRev) refuse(o, "Stale_Revision")
    else if (o.phase != 0) refuse(o, "Not_Waiting")
    else if (not(i.sourceOk)) refuse(o, "Bad_Source")
    else { ...o, ver: o.ver + 1, rev: o.rev + 1, phase: 1, fence: 5, generation: 2,
           expiry: o.now + TTL, writes: o.writes + 1, reason: "None" }

  pure def live(o: Obs, i: Input): str =
    if (i.staleVer) "Stale_Version"
    else if (i.staleRev) "Stale_Revision"
    else if (not(i.bound) or o.phase != 1) "Foreign_Binding"
    else if (not(i.cred)) "Bad_Credential"
    else if (o.now >= o.expiry) "Expired"
    else "None"

  pure def beat(o: Obs, i: Input): Obs =
    if (o.phase == 0) refuse(o, "Foreign_Binding")
    else if (live(o, i) != "None") refuse(o, live(o, i))
    else if (o.now + TTL > o.expiry)
      { ...o, expiry: o.now + TTL, ver: o.ver + 1, writes: o.writes + 1, reason: "None" }
    else { ...o, reason: "None" }

  // A settled receipt never looks at the topic version.
  pure def receipt(o: Obs, i: Input, same: bool): Obs =
    if (i.staleRev) refuse(o, "Stale_Revision")
    else if (not(i.bound)) refuse(o, "Foreign_Binding")
    else if (not(i.cred)) refuse(o, "Bad_Credential")
    else if (not(same)) refuse(o, "Bad_Receipt")
    else if (o.now >= o.expiry) refuse(o, "Expired")
    else { ...o, reason: "None" }

  pure def finish(o: Obs, i: Input): Obs =
    if (o.phase == 0) refuse(o, "Foreign_Binding")
    else if (o.phase == 2) receipt(o, i, true)
    else if (live(o, i) != "None") refuse(o, live(o, i))
    else if (not(i.good)) refuse(o, "Bad_Evidence")
    else { ...o, phase: 2, ver: o.ver + 1, rev: o.rev + 1, fence: o.fence + 1, writes: o.writes + 1, reason: "None" }

  pure def retry(o: Obs, i: Input): Obs =
    if (o.phase == 0) refuse(o, "Foreign_Binding")
    else if (o.phase != 2) refuse(o, "Bad_Receipt")
    else receipt(o, i, i.good)

  pure def decide(o: Obs, i: Input): Obs =
    val t = { ...o, now: o.now + i.dt }
    if (i.op == "claim") claim(t, i)
    else if (i.op == "beat") beat(t, i)
    else if (i.op == "finish") finish(t, i)
    else retry(t, i)

  pure val start: Obs = { ver: 4, rev: 2, phase: 0, fence: 0, generation: 0, expiry: 0, now: 1000, writes: 0, reason: "None" }
  pure val quiet: Input = { op: "init", staleVer: false, staleRev: false, sourceOk: true, bound: true, cred: true, good: true, dt: 0 }

  action init = all { s' = start, inp' = quiet }

  action request(i: Input): bool = all { s' = decide(s, i), inp' = i }

  action step = {
    nondet verb = Set("claim", "beat", "finish", "retry").oneOf()
    nondet staleVer = Set(false, false, false, true).oneOf()
    nondet staleRev = Set(false, false, false, true).oneOf()
    nondet sourceOk = Set(true, true, false).oneOf()
    nondet bound = Set(true, true, true, false).oneOf()
    nondet cred = Set(true, true, true, false).oneOf()
    nondet good = Set(true, true, false).oneOf()
    nondet dt = Set(0, 1, 1000, 299999, 300000).oneOf()
    request({ op: verb, staleVer: staleVer, staleRev: staleRev, sourceOk: sourceOk, bound: bound, cred: cred, good: good, dt: dt })
  }

  val safe = and {
    s.writes >= 0,
    s.ver == 4 + s.writes,
    s.phase == 0 iff s.fence == 0,
    (s.phase == 2) implies (s.fence == 6 and s.rev == 4),
    (s.phase == 1) implies (s.fence == 5 and s.rev == 3),
  }

  pure def op(name: str): Input = { ...quiet, op: name }

  run lifecycle_run = init
    .then(request(op("claim")))
    .then(request({ ...op("beat"), dt: 1000 }))
    .then(request(op("beat")))
    .then(request(op("finish")))
    .then(request(op("retry")))
    .then(request(op("finish")))
    .then(request(op("beat")))

  run stale_run = init
    .then(request(op("beat")))
    .then(request({ ...op("claim"), staleVer: true }))
    .then(request({ ...op("claim"), staleRev: true }))
    .then(request({ ...op("claim"), sourceOk: false }))
    .then(request(op("claim")))
    .then(request(op("claim")))
    .then(request(op("retry")))
    .then(request({ ...op("beat"), staleVer: true }))
    .then(request({ ...op("beat"), staleRev: true }))
    .then(request({ ...op("beat"), bound: false }))
    .then(request({ ...op("beat"), cred: false }))
    .then(request({ ...op("finish"), good: false }))

  run expiry_run = init
    .then(request(op("claim")))
    .then(request({ ...op("beat"), dt: 300000 }))
    .then(request(op("finish")))

  run retry_run = init
    .then(request(op("claim")))
    .then(request(op("finish")))
    .then(request({ ...op("retry"), good: false }))
    .then(request({ ...op("retry"), cred: false }))
    .then(request({ ...op("retry"), bound: false }))
    .then(request({ ...op("retry"), staleVer: true }))
    .then(request({ ...op("retry"), staleRev: true }))
    .then(request({ ...op("finish"), staleVer: true }))
    .then(request({ ...op("finish"), staleRev: true }))
    .then(request({ ...op("retry"), dt: 300000 }))
}
