module owner {
  // Bounded model of the shared configuration owner. Member 1 is "default",
  // 2 is "p002", 3 is "p003" and 0 is an invalid name. `s` is the visible and
  // durable state. `inp` carries one step so that replay can drive the
  // production decisions from the trace alone.
  type S = {
    rev: int, active: int, m1: bool, m2: bool, m3: bool,
    c1: int, c2: int, c3: int, port: int, status: str
  }
  type Inp = { op: str, kind: str, ex: int, ea: int, n: int, value: int }
  var s: S
  var inp: Inp

  pure val MAX_REV = 2147483647

  pure def mk(o: str, k: str, ex: int, ea: int, n: int, v: int): Inp =
    { op: o, kind: k, ex: ex, ea: ea, n: n, value: v }
  pure def has(c: S, n: int): bool =
    (n == 1 and c.m1) or (n == 2 and c.m2) or (n == 3 and c.m3)
  pure def colorOf(c: S, n: int): int =
    if (n == 1) c.c1 else if (n == 2) c.c2 else c.c3
  pure def paintMember(c: S, n: int, v: int): S =
    if (n == 1) { ...c, c1: v } else if (n == 2) { ...c, c2: v } else { ...c, c3: v }
  pure def present(c: S, n: int, v: bool): S =
    if (n == 1) { ...c, m1: v } else if (n == 2) { ...c, m2: v } else { ...c, m3: v }

  pure def accept(c: S): S = { ...c, rev: c.rev + 1, status: "ok" }

  // Exhaustion, then both fences, then the typed rule.
  pure def decide(c: S, k: str, ex: int, ea: int, n: int, v: int): S =
    if (c.rev >= MAX_REV) { ...c, status: "exhausted" }
    else if (ex != c.rev or ea != c.active) { ...c, status: "conflict" }
    else if (k == "create") {
      if (n == 0 or has(c, n)) { ...c, status: "invalid" }
      else accept(paintMember(present(c, n, true), n, colorOf(c, c.active)))
    } else if (k == "switch") {
      if (not(has(c, n))) { ...c, status: "invalid" }
      else accept({ ...c, active: n })
    } else if (k == "remove") {
      if (not(has(c, n)) or n == c.active) { ...c, status: "invalid" }
      else accept(paintMember(present(c, n, false), n, 0))
    } else if (k == "paint") accept(paintMember(c, c.active, v))
    else accept({ ...c, port: v })

  action init: bool = all {
    s' = { rev: 1, active: 1, m1: true, m2: false, m3: false,
           c1: 0, c2: 0, c3: 0, port: 0, status: "ok" },
    inp' = mk("start", "none", 0, 0, 0, 0)
  }

  action commitChange(k: str, ex: int, ea: int, n: int, v: int): bool = all {
    s' = decide(s, k, ex, ea, n, v),
    inp' = mk("write", k, ex, ea, n, v)
  }

  // Interrupted before publication. An admitted candidate is discarded.
  action crashBefore(k: str, ex: int, ea: int, n: int, v: int): bool = all {
    s' = if (decide(s, k, ex, ea, n, v).status == "ok") { ...s, status: "io" }
         else decide(s, k, ex, ea, n, v),
    inp' = mk("before", k, ex, ea, n, v)
  }

  // Interrupted after publication. The candidate stays and is uncertain.
  action crashAfter(k: str, ex: int, ea: int, n: int, v: int): bool = all {
    s' = if (decide(s, k, ex, ea, n, v).status == "ok")
           { ...decide(s, k, ex, ea, n, v), status: "uncertain" }
         else decide(s, k, ex, ea, n, v),
    inp' = mk("after", k, ex, ea, n, v)
  }

  action seedRevision(r: int): bool = all {
    r >= 1, r <= MAX_REV,
    s' = { ...s, rev: r, status: "ok" },
    inp' = mk("seed", "none", r, 0, 0, 0)
  }

  action step = {
    nondet k = oneOf(Set("create", "switch", "remove", "paint", "port"))
    nondet ex = oneOf(1.to(6))
    nondet ea = oneOf(1.to(3))
    nondet n = oneOf(0.to(3))
    nondet paint = oneOf(1.to(3))
    any {
      commitChange(k, ex, ea, n, if (k == "port") 9000 else paint),
      crashBefore(k, ex, ea, n, if (k == "port") 9000 else paint),
      crashAfter(k, ex, ea, n, if (k == "port") 9000 else paint)
    }
  }

  val activeMember = has(s, s.active)
  val revisionBounded = s.rev >= 1 and s.rev <= MAX_REV
  val absentUnpainted = 1.to(3).forall(n => has(s, n) or colorOf(s, n) == 0)
  val safe = and { activeMember, revisionBounded, absentUnpainted }

  run sharedCounterTest = init.then(commitChange("paint", 1, 1, 0, 2))
    .then(commitChange("create", 2, 1, 2, 0)).then(commitChange("switch", 3, 1, 2, 0))
    .then(commitChange("port", 4, 2, 0, 9000))
    .expect(s.rev == 5 and s.active == 2 and s.c2 == 2 and s.port == 9000 and safe)

  run staleIdentityTest = init.then(commitChange("switch", 1, 2, 1, 0))
    .then(commitChange("paint", 0, 1, 0, 1))
    .expect(s.rev == 1 and s.status == "conflict")

  run competingWriteTest = init.then(commitChange("create", 1, 1, 2, 0))
    .then(commitChange("create", 1, 1, 3, 0))
    .expect(s.rev == 2 and not(s.m3) and s.status == "conflict")

  run removalTest = init.then(commitChange("create", 1, 1, 2, 0))
    .then(commitChange("remove", 2, 1, 1, 0)).then(commitChange("remove", 2, 1, 2, 0))
    .expect(s.rev == 3 and not(s.m2) and s.status == "ok" and safe)

  run interruptedTest = init.then(crashBefore("create", 1, 1, 2, 0))
    .then(crashAfter("create", 1, 1, 2, 0)).then(commitChange("create", 1, 1, 2, 0))
    .expect(s.rev == 2 and s.m2 and s.status == "conflict")

  run exhaustionTest = init.then(seedRevision(MAX_REV - 1))
    .then(commitChange("switch", MAX_REV - 1, 1, 1, 0))
    .then(commitChange("switch", 1, 1, 1, 0))
    .expect(s.rev == MAX_REV and s.status == "exhausted" and safe)
}
