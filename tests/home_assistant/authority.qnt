// One stored service attempt. Only admission can create a live ticket, and
// recovery classifies a consumed start without a successful receipt as lost.
module authority {
  type State = {
    member: bool, entities: bool, bound: bool, current: bool, ticket: bool,
    lookup: bool, consumed: bool, posts: int, receipt: bool, lost: bool,
    checked: bool, op: str
  }
  var s: State

  action init = s' = {
    member: false, entities: false, bound: false, current: true, ticket: false,
    lookup: false, consumed: false, posts: 0, receipt: false, lost: false,
    checked: false, op: "init"
  }
  pure def scope(q: State): bool = q.member and q.entities and q.bound
  pure def live(q: State): bool = scope(q) and q.current and q.ticket and not(q.lost or q.receipt)

  action admit(member: bool, entities: bool, bound: bool): bool = s' = {
    ...s, member: member, entities: entities, bound: bound,
    ticket: member and entities and bound and s.current, checked: true, op: "admit"
  }
  action lookup = s' = { ...s, lookup: s.lookup or live(s), op: "lookup" }
  action post = {
    val send = live(s) and s.lookup and not(s.consumed)
    s' = { ...s, consumed: s.consumed or send, posts: s.posts + (if (send) 1 else 0), op: "post" }
  }
  action confirmed = s' = { ...s, receipt: s.receipt or (live(s) and s.consumed), op: "confirmed" }
  action revoke = s' = { ...s, current: false, op: "revoke" }
  action loss = s' = { ...s, ticket: false, lost: s.lost or (s.consumed and not(s.receipt)), op: "loss" }
  action reopen = s' = { ...s, ticket: s.current and scope(s) and not(s.consumed), op: "reopen" }

  action step = any {
    all {
      not(s.checked),
      any { admit(true, true, true), admit(false, true, true), admit(true, false, true), admit(true, true, false) }
    },
    all { s.checked, any { lookup, post, confirmed, revoke, loss, reopen } }
  }

  val safe = and {
    s.lookup implies scope(s),
    s.posts > 0 implies scope(s) and s.lookup,
    s.posts >= 0 and s.posts <= 1,
    s.consumed == (s.posts == 1),
    s.lost implies s.consumed and not(s.receipt),
    s.receipt implies s.posts == 1
  }

  run denied_run = init.then(admit(false, true, true)).then(lookup).then(post)
    .expect(not(s.lookup) and s.posts == 0)
  run revoked_run = init.then(admit(true, true, true)).then(lookup).then(revoke).then(post)
    .expect(s.lookup and s.posts == 0)
  run lost_run = init.then(admit(true, true, true)).then(lookup).then(post).then(loss)
    .then(reopen).then(post).then(confirmed).expect(s.posts == 1 and s.lost and not(s.receipt))
  run confirmed_run = init.then(admit(true, true, true)).then(lookup).then(post).then(confirmed)
    .then(loss).then(reopen).then(post).expect(s.posts == 1 and s.receipt and not(s.lost))
}
