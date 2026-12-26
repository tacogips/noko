// The exchange between the worker and the main thread of odin/appmodel, for one
// section with room for two actions: snapshot places and action tickets.
// Revisions and tickets count from 1; 0 means none.
//
// odin/appmodel/replay drives the production hub on one thread through these
// traces. The model says nothing about threads, files or pixels.
module feed {
  pure val ROOM = 2

  var draft: int              // the worker's unpublished snapshot
  var pending: int            // published and not yet taken
  var current: int            // the model's snapshot
  var previous: int           // current before the step
  var queue: List[int]        // tickets
  var running: int
  var outcomes: List[int]
  var delivered: List[int]
  var nextRevision: int
  var nextTicket: int
  var accepted: bool          // the answer to the last post
  var stopped: bool
  var dropped: List[int]      // tickets the stop settled without running them
  var lastAction: str

  action init = all {
    draft' = 0, pending' = 0, current' = 0, previous' = 0, queue' = [], running' = 0,
    outcomes' = [], delivered' = [], nextRevision' = 1, nextTicket' = 1, accepted' = false,
    stopped' = false, dropped' = [], lastAction' = "init",
  }

  action keepSnapshots = all { draft' = draft, pending' = pending, current' = current, nextRevision' = nextRevision }
  action keepActions = all {
    queue' = queue, running' = running, outcomes' = outcomes, delivered' = delivered,
    nextTicket' = nextTicket, accepted' = accepted,
  }

  // Nothing but a stop changes what was dropped.
  action keepDropped = dropped' = dropped

  action build = all {
    draft == 0, not(stopped),
    draft' = nextRevision, nextRevision' = nextRevision + 1, pending' = pending, current' = current,
    previous' = current, stopped' = stopped, keepActions, keepDropped, lastAction' = "build",
  }

  // A pending snapshot that was not taken is replaced and freed.
  action publish = all {
    draft != 0,
    pending' = draft, draft' = 0, current' = current, nextRevision' = nextRevision,
    previous' = current, stopped' = stopped, keepActions, keepDropped, lastAction' = "publish",
  }

  action take = all {
    pending != 0,
    current' = pending, pending' = 0, draft' = draft, nextRevision' = nextRevision,
    previous' = current, stopped' = stopped, keepActions, keepDropped, lastAction' = "take",
  }

  action post = {
    val room = not(stopped) and length(queue) + (if (running == 0) 0 else 1) + length(outcomes) < ROOM
    all {
      queue' = if (room) queue.append(nextTicket) else queue,
      nextTicket' = if (room) nextTicket + 1 else nextTicket,
      accepted' = room,
      running' = running, outcomes' = outcomes, delivered' = delivered,
      keepSnapshots, previous' = current, stopped' = stopped, keepDropped, lastAction' = "post",
    }
  }

  action start = all {
    not(stopped), running == 0, length(queue) > 0,
    running' = head(queue), queue' = tail(queue),
    outcomes' = outcomes, delivered' = delivered, nextTicket' = nextTicket, accepted' = accepted,
    keepSnapshots, previous' = current, stopped' = stopped, keepDropped, lastAction' = "start",
  }

  action finish = all {
    running != 0,
    outcomes' = outcomes.append(running), running' = 0,
    queue' = queue, delivered' = delivered, nextTicket' = nextTicket, accepted' = accepted,
    keepSnapshots, previous' = current, stopped' = stopped, keepDropped, lastAction' = "finish",
  }

  action deliver = all {
    length(outcomes) > 0,
    delivered' = delivered.append(head(outcomes)), outcomes' = tail(outcomes),
    queue' = queue, running' = running, nextTicket' = nextTicket, accepted' = accepted,
    keepSnapshots, previous' = current, stopped' = stopped, keepDropped, lastAction' = "deliver",
  }

  // Settles the queue once. A later stop finds it empty and changes nothing.
  action stop = all {
    stopped' = true,
    queue' = [],
    outcomes' = queue.foldl(outcomes, (l, t) => l.append(t)),
    dropped' = queue.foldl(dropped, (l, t) => l.append(t)),
    running' = running, delivered' = delivered, nextTicket' = nextTicket, accepted' = accepted,
    keepSnapshots, previous' = current, lastAction' = "stop",
  }

  // Seldom, so that random traces do real work before the stop refuses it.
  action seldomStop = {
    nondet n = 1.to(6).oneOf()
    all { n == 1, stop }
  }

  action step = any { build, publish, take, post, start, finish, deliver, seldomStop }

  def times(l: List[int], t: int): int = l.indices().filter(i => l[i] == t).size()

  val safe = and {
    draft == 0 or (draft != pending and draft != current),
    pending == 0 or pending != current,
    current >= previous,
    length(queue) + (if (running == 0) 0 else 1) + length(outcomes) <= ROOM,
    stopped implies length(queue) == 0,
    dropped.indices().forall(i => {
      val t = dropped[i]
      t != running and times(dropped, t) == 1 and times(outcomes, t) + times(delivered, t) == 1
    }),
    1.to(nextTicket - 1).forall(t =>
      times(queue, t) + (if (running == t) 1 else 0) + times(outcomes, t) + times(delivered, t) == 1),
  }

  run replace_pending_run =
    init.then(build).then(publish).then(build).then(publish).expect(pending == 2)
      .then(take).expect(current == 2 and pending == 0)

  run full_run =
    init.then(post).then(post).then(post).expect(not(accepted) and length(queue) == 2)
      .then(start).then(finish).then(post).expect(not(accepted))
      .then(deliver).then(post).expect(accepted)

  run stop_with_work_run =
    init.then(post).then(start).then(build).then(stop).then(finish).then(deliver)
      .expect(delivered == [1] and running == 0 and dropped == [])

  run queued_stop_run =
    init.then(post).then(post).then(stop)
      .expect(length(queue) == 0 and outcomes == [1, 2] and dropped == [1, 2])
      .then(stop).expect(outcomes == [1, 2] and dropped == [1, 2])
      .then(deliver).then(deliver).expect(delivered == [1, 2])

  // Refused with both places free: only the stop refuses it.
  run late_post_run =
    init.then(stop).then(post).expect(not(accepted) and nextTicket == 1 and length(queue) == 0)
}
