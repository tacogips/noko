// Specialist catalog and refresh (docs/migration/noko-specialist-catalog.md).
// The single state record keeps the decoded input of the action that produced
// it, so a replay drives the production decisions from inputs alone.
module specialist_catalog {
  type Head = { live: bool, owned: bool, claimed: bool, rev: int }
  type Card = { id: int, rev: int }
  type State = {
    heads: int -> Head,
    commit: int,
    fenced: bool,
    complete: bool,
    staged: List[Card],
    stagedCommit: int,
    destination: int,
    observed: int,
    present: bool,
    published: List[Card],
    output: List[Card],
    status: str,
    writes: int,
    op: str,
    arg: int,
    flag: bool
  }

  pure val IDS: Set[int] = Set(1, 2, 3)
  pure val ORDER: List[int] = [1, 2, 3]

  var s: State

  pure def publishable(h: Head): bool = h.live and h.owned and not(h.claimed)

  pure def visible(heads: int -> Head): List[Card] =
    ORDER.foldl([], (cards, w) =>
      if (publishable(heads.get(w))) cards.append({ id: w, rev: heads.get(w).rev }) else cards)

  pure def began(x: State, name: str, w: int, f: bool): State =
    { ...x, op: name, arg: w, flag: f, status: "ok" }

  pure def initial: State = {
    heads: IDS.mapBy(_ => { live: false, owned: false, claimed: false, rev: 0 }),
    commit: 0, fenced: false, complete: false, staged: [], stagedCommit: 0,
    destination: 0, observed: 0, present: false, published: [], output: [],
    status: "ok", writes: 0, op: "init", arg: 0, flag: false
  }

  action init = s' = initial

  action authorDefinition(w: int): bool = all {
    s.heads.get(w).rev == 0,
    s' = { ...began(s, "author", w, false),
      heads: s.heads.set(w, { live: true, owned: true, claimed: false, rev: 1 }),
      commit: s.commit + 1 }
  }

  action updateDefinition(w: int): bool = all {
    publishable(s.heads.get(w)),
    s' = { ...began(s, "update", w, false),
      heads: s.heads.set(w, { ...s.heads.get(w), rev: s.heads.get(w).rev + 1 }),
      commit: s.commit + 1 }
  }

  action deleteDefinition(w: int): bool = all {
    publishable(s.heads.get(w)),
    s' = { ...began(s, "delete", w, false),
      heads: s.heads.set(w, { ...s.heads.get(w), live: false, rev: s.heads.get(w).rev + 1 }),
      commit: s.commit + 1 }
  }

  action reserveDefinition(w: int): bool = all {
    publishable(s.heads.get(w)),
    s' = { ...began(s, "reserve", w, false),
      heads: s.heads.set(w, { ...s.heads.get(w), claimed: true }) }
  }

  action listCards = s' = { ...began(s, "list", 0, false), output: visible(s.heads) }

  action acquireFence =
    s' = if (s.fenced) { ...began(s, "acquire", 0, false), status: "busy" }
         else { ...began(s, "acquire", 0, false), fenced: true, complete: false, observed: s.destination }

  action stageReply(whole: bool): bool = all {
    s.fenced,
    s' = { ...began(s, "stage", 0, whole), staged: visible(s.heads), stagedCommit: s.commit, complete: whole }
  }

  action driftLeaf = s' = { ...began(s, "drift", 0, false), destination: s.destination + 1 }

  action refuseRefresh =
    s' = { ...began(s, "refuse", 0, false), fenced: false, complete: false, status: "refused" }

  pure def replaced(x: State): State =
    val base = began(x, "replace", 0, false)
    if (not(x.fenced)) { ...base, status: "busy" }
    else if (not(x.complete)) { ...base, fenced: false, status: "refused" }
    else if (x.observed != x.destination or x.stagedCommit != x.commit or x.staged != visible(x.heads))
      { ...base, fenced: false, complete: false, status: "stale" }
    else { ...base, fenced: false, complete: false, present: true, published: x.staged,
           output: x.staged, destination: x.destination + 1, writes: x.writes + 1 }

  action replaceSnapshot = s' = replaced(s)

  action restartHost = s' = { ...began(s, "restart", 0, false), fenced: false, complete: false }

  action step = {
    nondet w = IDS.oneOf()
    nondet whole = Set(true, false).oneOf()
    any {
      authorDefinition(w), updateDefinition(w), deleteDefinition(w), reserveDefinition(w),
      listCards, acquireFence, stageReply(whole), driftLeaf, refuseRefresh, replaceSnapshot, restartHost
    }
  }

  val inv = and {
    s.present == (s.writes > 0),
    s.writes <= s.destination,
    s.published.indices().forall(i => s.published[i].rev >= 1),
    s.published.indices().forall(i =>
      s.published.indices().forall(j => i < j implies s.published[i].id < s.published[j].id))
  }

  run empty_run =
    init.then(listCards).then(acquireFence).then(stageReply(true)).then(replaceSnapshot)

  run populated_run =
    init.then(authorDefinition(3)).then(authorDefinition(1)).then(authorDefinition(2)).then(listCards)
      .then(acquireFence).then(stageReply(true)).then(replaceSnapshot).then(listCards)

  run filtered_run =
    init.then(authorDefinition(1)).then(authorDefinition(2)).then(authorDefinition(3))
      .then(reserveDefinition(2)).then(deleteDefinition(3)).then(listCards)
      .then(acquireFence).then(stageReply(true)).then(replaceSnapshot)

  run updated_run =
    init.then(authorDefinition(1)).then(acquireFence).then(stageReply(true)).then(replaceSnapshot)
      .then(updateDefinition(1)).then(listCards).then(acquireFence).then(stageReply(true))
      .then(replaceSnapshot).then(deleteDefinition(1)).then(acquireFence).then(stageReply(true))
      .then(replaceSnapshot)

  run busy_run =
    init.then(authorDefinition(1)).then(acquireFence).then(acquireFence).then(stageReply(true))
      .then(replaceSnapshot)

  run stale_run =
    init.then(authorDefinition(1)).then(acquireFence).then(stageReply(true)).then(driftLeaf)
      .then(replaceSnapshot).then(acquireFence).then(stageReply(true)).then(updateDefinition(1))
      .then(replaceSnapshot)

  run failed_run =
    init.then(authorDefinition(1)).then(acquireFence).then(stageReply(true)).then(replaceSnapshot)
      .then(updateDefinition(1)).then(acquireFence).then(stageReply(false)).then(replaceSnapshot)
      .then(acquireFence).then(refuseRefresh).then(restartHost).then(listCards)

  run restart_run =
    init.then(acquireFence).then(stageReply(true)).then(restartHost).then(replaceSnapshot)
}
