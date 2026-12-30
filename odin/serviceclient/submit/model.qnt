// One invocation. A positive first write spends the only mutation;
// profile revision changes model selection ABA, removal and replacement.
// Publication observes the revalidated read grants and ticket under lock.
module service_submit {
  type State = {
    phase: str, op: str, saved: bool, ticket: int, view: int,
    human: bool, managed: bool, stopped: bool, elapsed: int,
    posts: int, locals: int, published: bool
  }
  var s: State

  pure val initial: State = {
    phase: "ready", op: "init", saved: true, ticket: 1, view: 1,
    human: true, managed: true, stopped: false, elapsed: 0,
    posts: 0, locals: 0, published: false
  }

  pure def live(x: State): bool = not(x.stopped) and x.elapsed < 3
  pure def authorized(x: State): bool =
    live(x) and (not(x.saved) or (x.ticket == x.view and x.human and x.managed))

  action init = s' = initial
  action initDirect = s' = { ...initial, saved: false }
  action switchView = s' = { ...s, op: "switch", view: s.view + 1 }
  action revokeHuman = s' = { ...s, op: "revokeHuman", human: false }
  action revokeManaged = s' = { ...s, op: "revokeManaged", managed: false }
  action stop = s' = { ...s, op: "cancel", stopped: true }
  action tick = s' = { ...s, op: "tick", elapsed: s.elapsed + 1 }

  action firstWrite(peer: bool, wrote: bool): bool =
    s' = if (s.phase == "ready" and authorized(s) and peer and wrote)
      { ...s, op: "write", phase: "sent", posts: s.posts + 1 }
    else { ...s, op: "write" }

  action receive(confirmed: bool): bool =
    s' = if (s.phase != "sent") { ...s, op: "receive" }
    else { ...s, op: "receive", phase: if (confirmed) "replied" else "closed" }

  action publish = s' =
    if (s.phase != "replied") { ...s, op: "publish" }
    else if (authorized(s)) { ...s, op: "publish", phase: "published", published: true }
    else { ...s, op: "publish", phase: "closed" }

  action step = any {
    switchView, revokeHuman, revokeManaged, stop, tick,
    firstWrite(true, true), firstWrite(true, false), firstWrite(false, true),
    receive(true), receive(false), publish
  }

  val safe = s.locals == 0 and s.posts <= 1 and
    (s.published implies (s.posts == 1 and s.phase == "published"))

  run completed_run = init
    .then(firstWrite(true, true)).then(receive(true)).then(publish)
    .expect(s.published and s.posts == 1)
  run before_send_run = init
    .then(firstWrite(true, false)).then(switchView).then(firstWrite(true, true))
    .expect(s.posts == 0)
  run aba_run = init
    .then(firstWrite(true, true)).then(receive(true)).then(switchView).then(switchView).then(publish)
    .expect(not(s.published) and s.posts == 1)
  run human_revoke_run = init
    .then(firstWrite(true, true)).then(receive(true)).then(revokeHuman).then(publish)
    .expect(not(s.published) and s.posts == 1)
  run managed_revoke_run = init
    .then(firstWrite(true, true)).then(receive(true)).then(revokeManaged).then(publish)
    .expect(not(s.published) and s.posts == 1)
  run lost_reply_run = initDirect
    .then(firstWrite(true, true)).then(receive(false)).then(firstWrite(true, true)).then(publish)
    .expect(not(s.published) and s.posts == 1)
  run signal_run = initDirect
    .then(firstWrite(true, true)).then(receive(true)).then(stop).then(publish)
    .expect(not(s.published) and s.posts == 1)
  run deadline_run = init
    .then(firstWrite(true, true)).then(receive(true)).then(tick).then(tick).then(tick).then(publish)
    .expect(not(s.published) and s.posts == 1)
}
