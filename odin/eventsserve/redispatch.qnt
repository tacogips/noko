// Independent model of a complete attempt and its durable prefix. A command
// loses all in-memory rights on every return or cut. Caller 0 and caller 1
// compete for the receipt lock. The model's volume and catalog are abstract.
module redispatch {
  type Inp = {
    op: str, key: int, original: int, caller: int, holder: int,
    grant: bool, room: bool, cut: int
  }
  type Entry = { phase: int, binding: int, starts: int, lineage: int }
  var inp: Inp
  var entries: List[Entry]
  var correction: bool
  var result: int
  var ordinary: int
  var replyWrites: int
  var personaWrites: int

  pure val initial: Inp = { op: "init", key: 0, original: 0, caller: 0, holder: 0,
                           grant: false, room: true, cut: 0 }
  pure val absent: Entry = { phase: 0, binding: -1, starts: 0, lineage: 0 }

  action init = all {
    inp' = initial,
    entries' = List(absent, absent),
    correction' = false,
    result' = 0,
    ordinary' = 1,
    replyWrites' = 0,
    personaWrites' = 0
  }

  action correct = all {
    inp' = { ...initial, op: "correct" },
    entries' = entries,
    correction' = true,
    result' = 0,
    ordinary' = 2,
    replyWrites' = replyWrites,
    personaWrites' = personaWrites
  }

  action attempt(key: int, original: int, caller: int, holder: int, grant: bool, room: bool, cut: int): bool = {
    val prior = entries[key]
    val binding = original * 2 + (if (original == 0 and correction) 1 else 0)
    val eligible = caller == holder and grant and original < 2
    val allowed = eligible and (prior.phase == 0 or prior.binding == binding)
    val fresh = prior.phase == 0 and room
    val phase =
      if (not(allowed)) prior.phase
      else if (fresh and cut > 0) {
        if (cut == 1) 1 else if (cut <= 3) 2 else if (cut <= 5) 3 else 4
      } else if (prior.phase == 3 and (prior.lineage == 1 or room) and cut >= 6) 4
      else prior.phase
    val lineage =
      if (allowed and fresh and cut >= 5) 1
      else if (allowed and prior.phase == 3 and room and cut >= 5) 1
      else prior.lineage
    val updated = {
      phase: phase,
      binding: if (allowed and fresh and cut > 0) binding else prior.binding,
      starts: prior.starts + (if (allowed and fresh and cut >= 3) 1 else 0),
      lineage: lineage
    }
    all {
      inp' = { op: "attempt", key: key, original: original, caller: caller, holder: holder,
               grant: grant, room: room, cut: cut },
      entries' = entries.replaceAt(key, updated),
      correction' = correction,
      result' =
        if (not(allowed)) 0
        else if (prior.phase == 4 or phase == 4) 3
        else if (phase == 3) 2
        else if (phase > 0) 1
        else 0,
      ordinary' = if (correction) 2 else 1,
      replyWrites' = replyWrites,
      personaWrites' = personaWrites
    }
  }

  action step = {
    nondet key = 0.to(1).oneOf()
    nondet original = 0.to(2).oneOf()
    nondet caller = 0.to(1).oneOf()
    nondet holder = 0.to(1).oneOf()
    nondet grant = Set(false, true).oneOf()
    nondet room = Set(false, true).oneOf()
    nondet cut = 0.to(6).oneOf()
    any { attempt(key, original, caller, holder, grant, room, cut), correct }
  }

  val safe = and {
    entries.indices().forall(i => {
      val entry = entries[i]
      and {
        entry.starts <= 1,
        entry.lineage <= entry.starts,
        entry.phase >= 3 implies entry.starts == 1,
        entry.phase == 4 implies entry.lineage == 1
      }
    }),
    ordinary == (if (correction) 2 else 1),
    replyWrites == 0,
    personaWrites == 0
  }

  run denied_run = init.then(attempt(0, 0, 0, 0, false, true, 6))
    .expect(entries[0].phase == 0)
  run issued_run = init.then(attempt(0, 0, 0, 0, true, true, 3))
    .then(attempt(0, 0, 1, 1, true, true, 6))
    .expect(entries[0].starts == 1 and result == 1)
  run cuts_run = init.then(attempt(0, 0, 0, 0, true, true, 0))
    .then(attempt(0, 0, 0, 0, true, true, 1))
    .then(attempt(0, 0, 1, 1, true, true, 6))
    .then(attempt(1, 1, 0, 0, true, true, 2))
    .then(attempt(1, 1, 1, 1, true, true, 6))
    .expect(entries[0].phase == 1 and entries[1].phase == 2 and entries[1].starts == 0)
  run recovery_run = init.then(attempt(0, 0, 0, 0, true, true, 4))
    .then(attempt(0, 0, 1, 1, true, false, 6))
    .then(attempt(0, 0, 1, 1, true, true, 5))
    .then(attempt(0, 0, 1, 1, true, false, 6))
    .then(attempt(0, 0, 0, 0, true, false, 6))
    .expect(entries[0].phase == 4 and entries[0].starts == 1)
  run correction_run = init.then(attempt(0, 0, 0, 0, true, true, 6))
    .then(correct)
    .then(attempt(0, 0, 1, 1, true, true, 6))
    .then(attempt(1, 1, 0, 1, true, true, 6))
    .then(attempt(1, 1, 1, 1, true, true, 6))
    .expect(ordinary == 2 and entries[0].starts == 1 and entries[1].starts == 1)
}
