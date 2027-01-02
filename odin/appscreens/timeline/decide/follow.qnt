// What the Timeline screen wants and what its worker follows. Key 0 is nothing.
// odin/appscreens/timeline/decide/replay drives rundecide through these traces.
module follow {
  type Request = { ticket: int, key: int }
  type Answer = { ticket: int, ok: bool }

  var wanted: int
  var sent: int
  var known: bool
  var asked: int            // Follow.pending
  var ticket: int           // 0: none
  var held: bool
  var ready: bool           // the screen has the first snapshot
  var opened: bool          // the worker opened the source
  var nextTicket: int
  var queue: List[Request]  // accepted, not yet run
  var answers: List[Answer] // run, not yet delivered
  var target: int           // what the worker follows
  var lastAction: str
  var argument: int

  pure def isDue(r: bool, t: int, h: bool, k: bool, w: int, s: int): bool =
    r and t == 0 and not(h) and (not(k) or w != s)

  action keepOpening = all { ready' = ready, opened' = opened }

  action init = all {
    wanted' = 0, sent' = 0, known' = true, asked' = 0, ticket' = 0, held' = false,
    nextTicket' = 1, queue' = [], answers' = [], target' = 0, lastAction' = "init", argument' = 0,
    ready' = false, opened' = false,
  }

  action want(k: int): bool = all {
    wanted' = k, held' = if (k != wanted) false else held,
    sent' = sent, known' = known, asked' = asked, ticket' = ticket, nextTicket' = nextTicket,
    queue' = queue, answers' = answers, target' = target, lastAction' = "want", argument' = k,
    keepOpening,
  }

  action post = all {
    isDue(ready, ticket, held, known, wanted, sent),
    queue' = queue.append({ ticket: nextTicket, key: wanted }),
    asked' = wanted, ticket' = nextTicket, nextTicket' = nextTicket + 1,
    wanted' = wanted, sent' = sent, known' = known, held' = held,
    answers' = answers, target' = target, lastAction' = "post", argument' = 0,
    keepOpening,
  }

  // The hub had no room.
  action refuse = all {
    isDue(ready, ticket, held, known, wanted, sent),
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket, held' = held,
    nextTicket' = nextTicket, queue' = queue, answers' = answers, target' = target,
    lastAction' = "refuse", argument' = 0, keepOpening,
  }

  action work(ok: bool): bool = all {
    length(queue) > 0,
    queue' = tail(queue), answers' = answers.append({ ticket: head(queue).ticket, ok: ok }),
    target' = if (ok) head(queue).key else target,
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket, held' = held,
    nextTicket' = nextTicket, lastAction' = "work", argument' = if (ok) 1 else 0,
    keepOpening,
  }

  action deliver = all {
    length(answers) > 0,
    answers' = tail(answers),
    ticket' = if (head(answers).ticket == ticket) 0 else ticket,
    sent' = if (head(answers).ticket == ticket and head(answers).ok) asked else sent,
    known' = if (head(answers).ticket == ticket) head(answers).ok else known,
    held' = if (head(answers).ticket == ticket) not(head(answers).ok) else held,
    wanted' = wanted, asked' = asked, nextTicket' = nextTicket, queue' = queue, target' = target,
    lastAction' = "deliver", argument' = if (head(answers).ok) 1 else 0,
    keepOpening,
  }

  // The first read of the worker opens the source and publishes a snapshot.
  action openSource = all {
    not(opened),
    opened' = true, ready' = ready,
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket, held' = held,
    nextTicket' = nextTicket, queue' = queue, answers' = answers, target' = target,
    lastAction' = "openSource", argument' = 0,
  }

  // The health changed and there is no snapshot yet.
  action notice = all {
    not(ready),
    held' = false, keepOpening,
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket,
    nextTicket' = nextTicket, queue' = queue, answers' = answers, target' = target,
    lastAction' = "notice", argument' = 0,
  }

  // A snapshot arrives.
  action data = all {
    opened,
    ready' = true, opened' = opened, held' = false,
    wanted' = wanted, sent' = sent, known' = known, asked' = asked, ticket' = ticket,
    nextTicket' = nextTicket, queue' = queue, answers' = answers, target' = target,
    lastAction' = "data", argument' = 0,
  }

  action step = {
    nondet k = Set(0, 1, 2).oneOf()
    nondet ok = Set(true, false).oneOf()
    any { want(k), post, refuse, work(ok), deliver, openSource, notice, data }
  }

  val safe = and {
    ready implies opened,
    (length(queue) > 0) implies opened,
    length(queue) + length(answers) <= 1,
    (ticket == 0) iff (length(queue) + length(answers) == 0),
    (ticket == 0 and known) implies sent == target,
    (ready and ticket == 0 and not(held) and not(isDue(ready, ticket, held, known, wanted, sent))) implies target == wanted,
  }

  run latest_wins_run =
    init.then(openSource).then(data).then(want(1)).then(post).then(want(2)).then(work(true)).then(deliver)
      .expect(target == 1 and isDue(ready, ticket, held, known, wanted, sent))
      .then(post).then(work(true)).then(deliver).expect(target == 2 and sent == 2)

  run failed_waits_run =
    init.then(openSource).then(data).then(want(1)).then(post).then(work(false)).then(deliver)
      .expect(held and not(isDue(ready, ticket, held, known, wanted, sent)))
      .then(data).expect(isDue(ready, ticket, held, known, wanted, sent))
      .then(post).then(work(true)).then(deliver).expect(target == 1)

  run pause_run =
    init.then(openSource).then(data).then(want(1)).then(post).then(work(true)).then(deliver)
      .then(want(0)).then(post).then(work(true)).then(deliver).expect(target == 0)

  run refused_run =
    init.then(openSource).then(data).then(want(1)).then(refuse).expect(ticket == 0)
      .then(post).expect(ticket == 1)

  run opening_run =
    init.then(want(1)).expect(not(isDue(ready, ticket, held, known, wanted, sent)))
      .then(notice).expect(not(isDue(ready, ticket, held, known, wanted, sent)))
      .then(openSource).expect(not(isDue(ready, ticket, held, known, wanted, sent)))
      .then(data).expect(isDue(ready, ticket, held, known, wanted, sent))
      .then(post).then(work(true)).then(deliver).expect(target == 1 and sent == 1)
}
