// The detail request of odin/appscreens/fence/fence.odin (ask_step) in the world
// around it: a selection, a list whose stamp changes, the reader that accepts or
// refuses a request and publishes details, and a hub that can be full.
//
// odin/appscreens/fence/replay feeds the event of every step to ask_step and
// compares ticket, asked and the post decision.
module ask {
  type Ask = { ticket: int, asked: int }
  type Event = { kind: str, key: int, shown: bool, ticket: int, done: bool }
  type Flight = { ticket: int, key: int }

  var a: Ask
  var ev: Event             // the event of the last step
  var post: bool            // its post decision
  var selected: int         // 0 none, 1 or 2
  var seen: { stamp: int, detail: int } // the data on screen
  var list: int             // the reader's stamp, 1 to 3
  var want: int             // identity the reader was asked for, 0 none
  var read: int             // identity of the detail it last published
  var flight: Set[Flight]
  var nextTicket: int
  var posts: int
  var refusals: int
  var moves: int            // selections and changes of seen.stamp
  var posting: bool         // a post was decided and is not yet sent

  pure val none: Event = { kind: "none", key: 0, shown: false, ticket: 0, done: false }

  pure def transition(x: Ask, e: Event): { a: Ask, post: bool } = {
    val same = { a: x, post: false }
    if (e.kind == "need") {
      { a: x, post: x.ticket == 0 and e.key != 0 and not(e.shown) and x.asked != e.key }
    } else if (e.kind == "posted") {
      if (x.ticket == 0 and e.ticket != 0 and e.key != 0) { a: { ticket: e.ticket, asked: e.key }, post: false }
      else same
    } else if (e.kind == "outcome") {
      if (x.ticket != 0 and e.ticket == x.ticket)
        { a: { ticket: 0, asked: if (e.done) x.asked else 0 }, post: false }
      else same
    } else same
  }

  def selKey: int = if (selected == 0) 0 else seen.stamp * 10 + selected

  action init = all {
    a' = { ticket: 0, asked: 0 }, ev' = none, post' = false, selected' = 0, seen' = { stamp: 1, detail: 0 },
    list' = 1, want' = 0, read' = 0, flight' = Set(), nextTicket' = 1, posts' = 0, refusals' = 0,
    moves' = 0, posting' = false,
  }

  action select(i: int): bool = all {
    not(posting), moves < 6,
    selected' = i, moves' = moves + 1, ev' = none, post' = false,
    a' = a, seen' = seen, list' = list, want' = want, read' = read, flight' = flight,
    nextTicket' = nextTicket, posts' = posts, refusals' = refusals, posting' = false,
  }

  action need: bool = {
    val e = { kind: "need", key: selKey, shown: selected != 0 and seen.detail == selected, ticket: 0, done: false }
    val r = transition(a, e)
    all {
      not(posting),
      a' = r.a, ev' = e, post' = r.post, posting' = r.post,
      selected' = selected, seen' = seen, list' = list, want' = want, read' = read, flight' = flight,
      nextTicket' = nextTicket, posts' = posts, refusals' = refusals, moves' = moves,
    }
  }

  action posted: bool = {
    val e = { kind: "posted", key: selKey, shown: false, ticket: nextTicket, done: false }
    val r = transition(a, e)
    all {
      posting,
      a' = r.a, ev' = e, post' = r.post, posting' = false,
      flight' = flight.union(Set({ ticket: nextTicket, key: selKey })),
      nextTicket' = nextTicket + 1, posts' = posts + 1,
      selected' = selected, seen' = seen, list' = list, want' = want, read' = read,
      refusals' = refusals, moves' = moves,
    }
  }

  action hubFull: bool = all {
    posting,
    a' = a, ev' = none, post' = false, posting' = false,
    selected' = selected, seen' = seen, list' = list, want' = want, read' = read, flight' = flight,
    nextTicket' = nextTicket, posts' = posts, refusals' = refusals, moves' = moves,
  }

  action change: bool = all {
    not(posting), list < 3,
    list' = list + 1, ev' = none, post' = false,
    a' = a, selected' = selected, seen' = seen, want' = want, read' = read, flight' = flight,
    nextTicket' = nextTicket, posts' = posts, refusals' = refusals, moves' = moves, posting' = false,
  }

  action take: bool = all {
    not(posting),
    seen' = { stamp: list, detail: read },
    moves' = if (seen.stamp != list) moves + 1 else moves,
    ev' = none, post' = false,
    a' = a, selected' = selected, list' = list, want' = want, read' = read, flight' = flight,
    nextTicket' = nextTicket, posts' = posts, refusals' = refusals, posting' = false,
  }

  // The reader handles a request. As in the shell, the data of a newer list is
  // taken before the outcome arrives.
  action answer(t: int): bool = {
    // The fold gives a harmless record when no flight has this ticket.
    val f = flight.filter(x => x.ticket == t).fold({ ticket: 0, key: 0 }, (_, x) => x)
    val ok = f.key / 10 == list
    val e = { kind: "outcome", key: 0, shown: false, ticket: t, done: ok }
    val r = transition(a, e)
    all {
      not(posting),
      flight.exists(x => x.ticket == t),
      a' = r.a, ev' = e, post' = r.post,
      flight' = flight.exclude(Set(f)),
      want' = if (ok) f.key % 10 else want,
      refusals' = if (ok) refusals else refusals + 1,
      moves' = if (seen.stamp != list) moves + 1 else moves,
      seen' = { stamp: list, detail: seen.detail },
      selected' = selected, list' = list, read' = read, nextTicket' = nextTicket, posts' = posts,
      posting' = false,
    }
  }

  action load: bool = all {
    not(posting),
    read' = want, ev' = none, post' = false,
    a' = a, selected' = selected, seen' = seen, list' = list, want' = want, flight' = flight,
    nextTicket' = nextTicket, posts' = posts, refusals' = refusals, moves' = moves, posting' = false,
  }

  action step = {
    nondet i = oneOf(Set(0, 1, 2))
    nondet t = oneOf(flight.map(f => f.ticket).union(Set(0)))
    any {
      select(i), need, posted, hubFull, change, take, answer(t), load,
    }
  }

  val safe = and {
    flight.size() <= 1,
    flight.forall(f => f.ticket == a.ticket),
    (a.ticket == 0) == (flight.size() == 0),
    post implies ev.key != a.asked,
    posts <= moves + refusals,
  }

  run detail_run =
    init.then(select(1)).then(need).then(posted).then(answer(1)).then(load).then(take).then(need)
      .expect(not(post) and posts == 1)

  // Accepted, but the detail is not on screen yet: no second request.
  run answered_waits_run =
    init.then(select(1)).then(need).then(posted).then(answer(1)).then(need)
      .expect(not(post))

  // The list changed while the request was open; the refusal asks again.
  run stale_run =
    init.then(select(1)).then(need).then(posted).then(change).then(answer(1)).then(need)
      .expect(post and ev.key == 21 and refusals == 1)

  run back_and_forth_run =
    init.then(select(1)).then(need).then(posted).then(select(2)).then(need).expect(not(post))
      .then(answer(1)).then(need).then(posted).then(select(1)).then(answer(2)).then(need).then(posted)
      .expect(posts == 3 and posts <= moves)

  run full_hub_run =
    init.then(select(1)).then(need).then(hubFull).then(need).expect(post)
      .then(posted).expect(posts == 1)
}
