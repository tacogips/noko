// Abstract publication and pin model. Bytes stand for identities observed by
// the native transactions. No filesystem or hash behavior is assumed here.
module acquisition {
  type Image = { wire: int, tree: int }
  type State = {
    visible: Image,
    staged: Image,
    pinned: Image,
    ticket: int,
    active: int,
    unchanged: bool,
    cancelled: bool,
    admitted: bool,
    phase: str,
  }

  pure val old = { wire: 1, tree: 2 }
  pure val fresh = { wire: 3, tree: 2 }
  pure val initial: State = {
    visible: old, staged: old, pinned: old, ticket: 0, active: 0,
    unchanged: true, cancelled: false, admitted: false, phase: "idle",
  }

  var state: State

  pure def current(s: State): bool =
    s.ticket != 0 and s.ticket == s.active and s.unchanged and not(s.cancelled)

  pure def pins(expected: Image, seen: Image): bool =
    expected.wire == seen.wire and expected.tree == seen.tree

  action init = state' = initial

  action begin = all {
    state.phase == "idle",
    state' = { ...state, phase: "fetch", ticket: 1, active: 1 },
  }

  action receive = all {
    state.phase == "fetch",
    state' = { ...state, phase: "stage", staged: fresh, admitted: true },
  }

  action cancel = all {
    state.phase == "stage" or state.phase == "fetch",
    state' = { ...state, cancelled: true },
  }

  action replace = all {
    state.phase == "stage" or state.phase == "fetch",
    state' = { ...state, active: 2, unchanged: false },
  }

  action publish = all {
    state.phase == "stage",
    if (current(state) and state.admitted)
      state' = { ...state, visible: state.staged, phase: "visible" }
    else
      state' = { ...state, phase: "refused" },
  }

  action syncParent = all {
    state.phase == "visible",
    state' = { ...state, phase: "durable" },
  }

  action interrupt = all {
    state.phase == "stage" or state.phase == "visible",
    state' = { ...state, phase: "interrupted" },
  }

  action finish = all {
    state.phase == "durable" or state.phase == "refused" or state.phase == "interrupted",
    state' = state,
  }

  action step = any { begin, receive, cancel, replace, publish, syncParent, interrupt, finish }

  val safe =
    (state.visible == old or state.visible == fresh) and
    (state.visible == fresh implies (current(state) and state.admitted)) and
    (state.phase == "refused" implies state.visible == old) and
    (state.phase == "durable" implies state.visible == fresh) and
    not(pins(state.pinned, fresh))

  run staleTest = init.then(begin).then(receive).then(replace).then(publish)
    .expect(state.phase == "refused" and state.visible == old)

  run interruptedTest = init.then(begin).then(receive).then(publish).then(interrupt)
    .expect(state.phase == "interrupted" and state.visible == fresh and not(pins(state.pinned, fresh)))
}
