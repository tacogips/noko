// Quint model of the durable inventory console decisions
// (docs/migration/noko-graphql-console-inventory.md, "Acceptance plan" item 2).
//
// One grant, one stored image and one publication. Every action records its
// name and inputs, then the observable state. replay/ applies each step to the
// public production decisions. `safe` calls no transition function.
module consoleinventory {
  type St = {
    accepted: bool, published: bool, revision: int, publishedKeys: List[int], retired: bool,
    captured: bool, capBase: int, capRevision: int, capKeys: List[int],
    pageRows: List[int], hasMore: bool, foundKey: int, runOrder: List[int], commits: int,
    grantCode: int, imageCode: int, ownerCode: int, memberCode: int
  }

  var op: str
  var inA: int
  var inB: int
  var st: St

  pure val cold: St = {
    accepted: true, published: false, revision: 0, publishedKeys: List(), retired: false,
    captured: false, capBase: 0, capRevision: 0, capKeys: List(),
    pageRows: List(), hasMore: false, foundKey: -1, runOrder: List(), commits: 0,
    grantCode: 0, imageCode: 0, ownerCode: 0, memberCode: 0
  }

  pure def grantOf(code: int): Set[int] =
    if (code == 1) Set(1, 3) else if (code == 2) Set(0, 1, 2) else Set()

  // Code 3 repeats a key.
  pure def imageOf(code: int): List[int] =
    if (code == 1) [0, 1] else if (code == 2) [0, 1, 2, 3] else if (code == 3) [1, 1, 2]
    else if (code == 4) [0, 2, 3] else List()

  pure def rising(l: List[int]): bool =
    l.indices().forall(i => if (i == 0) true else l[i - 1] < l[i])

  pure def refused(s: St): St = { ...s, accepted: false }

  // Owner code 1 lets every member claim the one reader. Member code 0 follows
  // the stored image. Any other code names the image the membership came from.
  pure def loadOp(s: St, rev: int): St =
    val image = imageOf(s.imageCode)
    val allowed = grantOf(s.grantCode)
    val selected = image.select(k => allowed.contains(k))
    val members = if (s.memberCode == 0) selected else imageOf(s.memberCode).select(k => allowed.contains(k))
    val aliased = s.ownerCode == 1 and members.length() > 1
    if (s.retired or s.captured or not(rising(image)) or members != selected or aliased
        or rev < 0 or (s.published and rev <= s.revision)) refused(s)
    else { ...s, accepted: true, captured: true, capBase: s.revision, capRevision: rev, capKeys: selected }

  pure def finishOp(s: St): St =
    if (not(s.captured)) refused(s)
    else if (s.retired or s.revision != s.capBase) { ...s, accepted: false, captured: false }
    else { ...s, accepted: true, captured: false, published: true, revision: s.capRevision,
           publishedKeys: s.capKeys, commits: s.commits + 1 }

  // Another publication wins while a load is in flight.
  pure def supersedeOp(s: St, rev: int): St =
    if (s.retired or rev <= s.revision) refused(s)
    else { ...s, accepted: true, published: true, revision: rev }

  pure def pageOp(s: St, after: int, limit: int): St =
    val rest = s.publishedKeys.select(k => k > after)
    val count = if (rest.length() < limit) rest.length() else limit
    if (s.retired or not(s.published) or limit < 1) refused(s)
    else { ...s, accepted: true, pageRows: rest.slice(0, count), hasMore: count < rest.length() }

  pure def detailOp(s: St, key: int): St =
    if (s.retired or not(s.published)) refused(s)
    else { ...s, accepted: true,
           foundKey: if (s.publishedKeys.indices().exists(i => s.publishedKeys[i] == key)) key else -1 }

  pure def overviewOp(s: St, code: int): St =
    if (s.retired or not(s.published) or code == 2) refused(s)
    else { ...s, accepted: true, runOrder: if (code == 1) [9, 2, 1] else List() }

  action initState = all { op' = "init", inA' = 0, inB' = 0, st' = cold }

  action doGrant(code: int): bool = all {
    op' = "grant", inA' = code, inB' = 0,
    st' = if (st.published or st.captured) refused(st) else { ...st, accepted: true, grantCode: code },
  }
  action doImage(code: int): bool = all {
    op' = "image", inA' = code, inB' = 0, st' = { ...st, accepted: true, imageCode: code },
  }
  action doOwners(code: int): bool = all {
    op' = "owners", inA' = code, inB' = 0, st' = { ...st, accepted: true, ownerCode: code },
  }
  action doMembers(code: int): bool = all {
    op' = "members", inA' = code, inB' = 0, st' = { ...st, accepted: true, memberCode: code },
  }
  action doLoad(rev: int): bool = all { op' = "load", inA' = rev, inB' = 0, st' = loadOp(st, rev) }
  action doFinish: bool = all { op' = "finish", inA' = 0, inB' = 0, st' = finishOp(st) }
  action doSupersede(rev: int): bool = all { op' = "supersede", inA' = rev, inB' = 0, st' = supersedeOp(st, rev) }
  action doPage(after: int, limit: int): bool = all { op' = "page", inA' = after, inB' = limit, st' = pageOp(st, after, limit) }
  action doDetail(key: int): bool = all { op' = "detail", inA' = key, inB' = 0, st' = detailOp(st, key) }
  action doOverview(code: int): bool = all { op' = "overview", inA' = code, inB' = 0, st' = overviewOp(st, code) }
  action doRetire: bool = all { op' = "retire", inA' = 0, inB' = 0, st' = { ...st, accepted: true, retired: true } }

  action init = initState

  action step = {
    nondet code = 0.to(4).oneOf()
    nondet rev = 0.to(6).oneOf()
    nondet after = (-1).to(3).oneOf()
    nondet limit = 1.to(4).oneOf()
    nondet key = 0.to(3).oneOf()
    nondet membership = Set(0, 1, 2, 4).oneOf()
    any {
      doGrant(code % 3), doImage(code), doLoad(rev), doFinish, doSupersede(rev),
      doPage(after, limit), doDetail(key), doOverview(code % 3), doRetire,
      doOwners(code % 2), doMembers(membership),
    }
  }

  val safe: bool = and {
    rising(st.publishedKeys),
    st.publishedKeys.indices().forall(i => grantOf(st.grantCode).contains(st.publishedKeys[i])),
    rising(st.pageRows),
    (op == "page" and st.accepted) implies st.pageRows.length() <= inB,
    (op == "finish" and st.accepted) implies (not(st.retired) and st.published and st.revision == st.capRevision),
    (op == "load" and st.accepted) implies rising(imageOf(st.imageCode)),
    (op == "load" and st.accepted and st.ownerCode == 1) implies st.capKeys.length() <= 1,
  }

  // Deterministic witnesses.
  run hidden_run = initState
    .then(doGrant(1)).then(doImage(2)).then(doLoad(1)).then(doFinish)
    .expect(st.accepted and st.publishedKeys == [1, 3])
    .then(doPage(-1, 1)).expect(st.pageRows == [1] and st.hasMore)
    .then(doPage(1, 1)).expect(st.pageRows == [3] and not(st.hasMore))
    .then(doDetail(0)).expect(st.foundKey == -1)
    .then(doDetail(3)).expect(st.foundKey == 3)
    .then(doImage(4)).then(doPage(-1, 4)).expect(st.pageRows == [1, 3])
    .then(doLoad(2)).then(doFinish).expect(st.publishedKeys == [3] and st.revision == 2)

  run duplicate_run = initState
    .then(doGrant(2)).then(doImage(2)).then(doLoad(1)).then(doFinish)
    .then(doImage(3)).then(doLoad(2))
    .expect(not(st.accepted) and st.revision == 1 and st.publishedKeys == [0, 1, 2])

  run empty_run = initState
    .then(doImage(2)).then(doLoad(0)).then(doFinish)
    .expect(st.published and st.publishedKeys == List())
    .then(doPage(-1, 4)).expect(st.accepted and st.pageRows == List() and not(st.hasMore))
    .then(doLoad(0)).expect(not(st.accepted))

  run refresh_run = initState
    .then(doGrant(2)).then(doImage(4)).then(doLoad(1)).then(doSupersede(2))
    .then(doFinish).expect(not(st.accepted) and st.publishedKeys == List())
    .then(doLoad(3)).then(doFinish).expect(st.publishedKeys == [0, 2])
    .then(doOverview(1)).expect(st.runOrder == [9, 2, 1])
    .then(doOverview(2)).expect(not(st.accepted))

  run retire_run = initState
    .then(doGrant(2)).then(doImage(1)).then(doLoad(1)).then(doRetire)
    .then(doFinish).expect(not(st.accepted) and not(st.published) and st.commits == 0)

  run alias_run = initState
    .then(doGrant(2)).then(doImage(1)).then(doLoad(1)).then(doFinish)
    .expect(st.accepted and st.publishedKeys == [0, 1])
    .then(doOwners(1)).then(doLoad(2))
    .expect(not(st.accepted) and not(st.captured) and st.revision == 1 and st.publishedKeys == [0, 1])
    .then(doOwners(0)).then(doLoad(2)).then(doFinish)
    .expect(st.accepted and st.revision == 2 and st.commits == 2)

  run stale_run = initState
    .then(doGrant(2)).then(doImage(2)).then(doLoad(1)).then(doFinish)
    .expect(st.publishedKeys == [0, 1, 2])
    .then(doImage(1)).then(doMembers(2)).then(doLoad(2))
    .expect(not(st.accepted) and st.revision == 1 and st.publishedKeys == [0, 1, 2])
    .then(doMembers(0)).then(doLoad(2)).then(doFinish)
    .expect(st.accepted and st.revision == 2 and st.publishedKeys == [0, 1])
}
