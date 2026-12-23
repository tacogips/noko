// One sealed packet, one claim, heartbeats, settlement and exact replay under a
// write version that other changes advance. rev: 3 sealed, 4 claimed, 5 settled.
module TaskTransfer {
  type Obs = { ver: int, rev: int, fence: int, gen: int, expiry: int, now: int, writes: int, reason: str }
  type Input = { op: str, staleVer: bool, staleRev: bool, sourceOk: bool, bound: bool, cred: bool, good: bool, dt: int }

  var s: Obs
  var inp: Input

  pure val TTL = 300000

  pure def refuse(o: Obs, why: str): Obs = { ...o, reason: why }

  pure def claim(o: Obs, i: Input): Obs =
    if (i.staleVer) refuse(o, "Stale_Version")
    else if (i.staleRev) refuse(o, "Stale_Revision")
    else if (o.rev != 3) refuse(o, "Not_Waiting")
    else if (not(i.sourceOk)) refuse(o, "Bad_Source")
    else { ...o, ver: o.ver + 1, rev: 4, fence: o.fence + 1, gen: o.gen + 1, expiry: o.now + TTL, writes: o.writes + 1, reason: "None" }

  pure def live(o: Obs, i: Input): str =
    if (i.staleVer) "Stale_Version"
    else if (i.staleRev) "Stale_Revision"
    else if (not(i.bound)) "Foreign_Binding"
    else if (o.rev != 4) "Not_Live"
    else if (not(i.cred)) "Bad_Credential"
    else if (o.now >= o.expiry) "Expired"
    else "None"

  pure def beat(o: Obs, i: Input): Obs =
    if (live(o, i) != "None") refuse(o, live(o, i))
    else if (o.now + TTL > o.expiry)
      { ...o, expiry: o.now + TTL, ver: o.ver + 1, writes: o.writes + 1, reason: "None" }
    else { ...o, reason: "None" }

  pure def receipt(o: Obs, i: Input, same: bool): Obs =
    if (i.staleRev) refuse(o, "Stale_Revision")
    else if (o.rev != 5) refuse(o, "Bad_Receipt")
    else if (not(i.bound)) refuse(o, "Foreign_Binding")
    else if (not(i.cred)) refuse(o, "Bad_Credential")
    else if (not(same)) refuse(o, "Bad_Receipt")
    else if (o.now >= o.expiry) refuse(o, "Expired")
    else { ...o, reason: "None" }

  pure def settle(o: Obs, i: Input): Obs =
    if (o.rev == 5) receipt(o, i, true)
    else if (live(o, i) != "None") refuse(o, live(o, i))
    else if (not(i.good)) refuse(o, "Bad_Evidence")
    else { ...o, ver: o.ver + 1, rev: 5, fence: o.fence + 1, writes: o.writes + 1, reason: "None" }

  pure def decide(o: Obs, i: Input): Obs =
    val t = { ...o, now: o.now + i.dt }
    if (i.op == "claim") claim(t, i)
    else if (i.op == "beat") beat(t, i)
    else if (i.op == "settle") settle(t, i)
    else if (i.op == "replay") receipt(t, i, i.good)
    else { ...t, ver: t.ver + 1, reason: "None" }

  pure val start: Obs = { ver: 3, rev: 3, fence: 1, gen: 1, expiry: 0, now: 1000, writes: 0, reason: "None" }
  pure val quiet: Input = { op: "init", staleVer: false, staleRev: false, sourceOk: true, bound: true, cred: true, good: true, dt: 0 }

  action init = all { s' = start, inp' = quiet }

  action request(i: Input): bool = all { s' = decide(s, i), inp' = i }

  action step = {
    nondet verb = Set("claim", "beat", "settle", "replay", "edit").oneOf()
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
    s.rev >= 3 and s.rev <= 5,
    s.fence == s.rev - 2,
    s.gen == (if (s.rev == 3) 1 else 2),
  }

  pure def call(name: str): Input = { ...quiet, op: name }

  run lifecycle_run = init
    .then(request(call("claim")))
    .then(request({ ...call("beat"), dt: 1000 }))
    .then(request(call("edit")))
    .then(request(call("settle")))
    .then(request(call("edit")))
    .then(request(call("replay")))
    .then(request({ ...call("settle"), staleVer: true }))
    .then(request(call("beat")))
    .then(request(call("claim")))

  run refusal_run = init
    .then(request(call("beat")))
    .then(request(call("replay")))
    .then(request({ ...call("claim"), staleVer: true }))
    .then(request({ ...call("claim"), staleRev: true }))
    .then(request({ ...call("claim"), sourceOk: false }))
    .then(request(call("claim")))
    .then(request(call("claim")))
    .then(request({ ...call("beat"), staleVer: true }))
    .then(request({ ...call("beat"), staleRev: true }))
    .then(request({ ...call("beat"), bound: false }))
    .then(request({ ...call("beat"), cred: false }))
    .then(request({ ...call("settle"), good: false }))

  run expiry_run = init
    .then(request(call("claim")))
    .then(request({ ...call("beat"), dt: 300000 }))
    .then(request(call("settle")))

  run receipt_run = init
    .then(request(call("claim")))
    .then(request(call("settle")))
    .then(request({ ...call("replay"), good: false }))
    .then(request({ ...call("replay"), cred: false }))
    .then(request({ ...call("replay"), bound: false }))
    .then(request({ ...call("replay"), staleRev: true }))
    .then(request({ ...call("replay"), dt: 300000 }))
}
