// Quint model of odin/launchgate, the decision gate of one authenticated
// workflow launch listener (docs/migration/noko-graphql-launch.md).
//
// Every action records its name and inputs in the post-state and sets
// `accepted`. A refused action leaves every gate variable unchanged, with the
// two named exceptions of the design: a commit with a failed fact invalidates
// the right forever, and a create that loses the claim settles with no start.
// `inFacts` is a bitmask: 1 intent, 2 owner, 4 unused, 8 live. A contender is the
// `rival` action. It models a second host or a CLI creating the entry first.
//
// `safe` is written from the design text over the recorded state and does not
// call the transitions. odin/launchgate/replay applies each recorded step to the
// production lg_* procedures and compares every observable.
//
// check.py mutates the exact guard texts marked MUTATE below. Each mutant must
// break `safe`.
module launchgate {
  var op: str
  var inOk: bool
  var inFacts: int
  var inCatalog: int
  var accepted: bool
  var phase: str
  var rights: int
  var published: bool
  var borrow: bool
  var authenticated: bool
  var admitted: bool
  var attempts: int
  var stop: bool
  var claimed: bool
  var starts: int
  var rivalStarts: int
  var releases: int
  var everCommitted: bool
  var everInvalidated: bool

  action record(o: str, ok: bool, fa: int, cat: int, acc: bool, ph: str, ri: int, pub: bool, bw: bool,
                au: bool, ad: bool, at: int, sp: bool, cl: bool, st: int, rv: int, rl: int,
                ec: bool, ei: bool): bool = all {
    op' = o,
    inOk' = ok,
    inFacts' = fa,
    inCatalog' = cat,
    accepted' = acc,
    phase' = ph,
    rights' = ri,
    published' = pub,
    borrow' = bw,
    authenticated' = au,
    admitted' = ad,
    attempts' = at,
    stop' = sp,
    claimed' = cl,
    starts' = st,
    rivalStarts' = rv,
    releases' = rl,
    everCommitted' = ec,
    everInvalidated' = ei,
  }

  action commit(o: str, ok: bool, fa: int, acc: bool, ph: str, ri: int, pub: bool, bw: bool,
                au: bool, ad: bool, at: int, sp: bool, cl: bool, st: int, rv: int, rl: int,
                ec: bool, ei: bool): bool =
    record(o, ok, fa, 0, acc, ph, ri, pub, bw, au, ad, at, sp, cl, st, rv, rl, ec, ei)

  // A refused action: only the record of the attempt changes.
  action rej(o: str, ok: bool, fa: int): bool =
    commit(o, ok, fa, false, phase, rights, published, borrow, authenticated, admitted, attempts,
           stop, claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)

  action init: bool =
    commit("init", false, 0, true, "New", 0, false, false, false, false, 0, false, false, 0, 0, 0, false, false)

  action prepare(ok: bool): bool =
    if (phase == "New")
      commit("prepare", ok, 0, true, if (ok) "Prepared" else "Settled", rights, published, borrow,
             authenticated, admitted, attempts, stop, claimed, starts, rivalStarts, releases,
             everCommitted, everInvalidated)
    else rej("prepare", ok, 0)

  action publish(ok: bool): bool =
    if (phase == "Prepared")
      if (ok)
        commit("publish", ok, 0, true, "Published", 1, true, borrow, authenticated, admitted, attempts,
               stop, claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)
      else
        commit("publish", ok, 0, true, "Invalidated", rights, published, borrow, authenticated, admitted,
               attempts, stop, claimed, starts, rivalStarts, releases, everCommitted, true)
    else rej("publish", ok, 0)

  action begin: bool =
    if (phase == "Published" and rights == 1 and not(stop) and attempts == 0)
      commit("begin", false, 0, true, phase, rights, published, true, false, false, 1, stop, claimed,
             starts, rivalStarts, releases, everCommitted, everInvalidated)
    else rej("begin", false, 0)

  action identify(ok: bool): bool =
    if (borrow and not(authenticated) and ok)
      commit("identify", ok, 0, true, phase, rights, published, borrow, true, admitted, attempts, stop,
             claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)
    else rej("identify", ok, 0)

  action admit(ok: bool): bool =
    if (borrow and authenticated and not(admitted) and ok)
      commit("admit", ok, 0, true, phase, rights, published, borrow, authenticated, true, attempts, stop,
             claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)
    else rej("admit", ok, 0)

  // The last check. MUTATE-STATE guards the live published right with the
  // authenticated, admitted borrow. MUTATE-FACTS guards the measured facts.
  action commitA(fa: int): bool =
    if (phase == "Published" and rights == 1 and borrow and authenticated and admitted)
      if (not(stop) and not(claimed) and fa % 2 == 1 and (fa / 2) % 2 == 1 and (fa / 4) % 2 == 1 and (fa / 8) % 2 == 1)
        commit("commit", false, fa, true, "Committed", 0, published, borrow, authenticated, admitted,
               attempts, stop, claimed, starts, rivalStarts, releases, true, everInvalidated)
      else
        commit("commit", false, fa, false, "Invalidated", 0, published, borrow, authenticated, admitted,
               attempts, stop, claimed, starts, rivalStarts, releases, everCommitted, true)
    else rej("commit", false, fa)

  // Catalog bits in order: Read, Source, launch, owner pair, current key,
  // active head, revision, instance, frozen request and grants (one fact).
  action catalogCommit(fa: int, cat: int): bool =
    if (phase == "Published" and rights == 1 and borrow and authenticated and admitted) {
      if (not(stop) and not(claimed) and fa == 15 and cat == 511)
        record("catalogCommit", false, fa, cat, true, "Committed", 0, published, borrow, authenticated,
               admitted, attempts, stop, claimed, starts, rivalStarts, releases, true, everInvalidated)
      else
        record("catalogCommit", false, fa, cat, false, "Invalidated", 0, published, borrow, authenticated,
               admitted, attempts, stop, claimed, starts, rivalStarts, releases, everCommitted, true)
    } else
      record("catalogCommit", false, fa, cat, false, phase, rights, published, borrow, authenticated,
             admitted, attempts, stop, claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)

  // The durable create under the claim. Accepted means this listener started.
  action create: bool =
    if (phase == "Committed" and starts == 0)
      if (claimed)
        commit("create", false, 0, false, "Settled", rights, published, borrow, authenticated, admitted,
               attempts, stop, claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)
      else
        commit("create", false, 0, true, phase, rights, published, borrow, authenticated, admitted,
               attempts, stop, true, 1, rivalStarts, releases, everCommitted, everInvalidated)
    else rej("create", false, 0)

  action rival: bool =
    if (not(claimed))
      commit("rival", false, 0, true, phase, rights, published, borrow, authenticated, admitted, attempts,
             stop, true, starts, 1, releases, everCommitted, everInvalidated)
    else rej("rival", false, 0)

  // Disconnect, expiry or drift before commit.
  action invalidate: bool =
    if (phase == "Published")
      commit("invalidate", false, 0, true, "Invalidated", 0, published, borrow, authenticated, admitted,
             attempts, stop, claimed, starts, rivalStarts, releases, everCommitted, true)
    else rej("invalidate", false, 0)

  action stopA: bool =
    if (not(stop) and phase != "Dead" and phase != "Settled")
      if (phase == "Published")
        commit("stop", false, 0, true, "Invalidated", 0, published, borrow, authenticated, admitted,
               attempts, true, claimed, starts, rivalStarts, releases, everCommitted, true)
      else
        commit("stop", false, 0, true, phase, rights, published, borrow, authenticated, admitted,
               attempts, true, claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)
    else rej("stop", false, 0)

  action finish: bool =
    if (borrow)
      commit("finish", false, 0, true, phase, rights, published, false, authenticated, admitted, attempts,
             stop, claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)
    else rej("finish", false, 0)

  action settle: bool =
    if (not(borrow) and (phase == "Committed" or phase == "Invalidated"))
      commit("settle", false, 0, true, "Settled", rights, published, borrow, authenticated, admitted,
             attempts, stop, claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)
    else rej("settle", false, 0)

  action release: bool =
    if (not(borrow) and phase == "Settled" and releases == 0)
      commit("release", false, 0, true, phase, rights, published, borrow, authenticated, admitted,
             attempts, stop, claimed, starts, rivalStarts, 1, everCommitted, everInvalidated)
    else rej("release", false, 0)

  action hardExit: bool =
    if (phase != "Dead" and releases == 0)
      commit("hardExit", false, 0, true, "Dead", 0, published, false, authenticated, admitted, attempts,
             true, claimed, starts, rivalStarts, releases, everCommitted, everInvalidated)
    else rej("hardExit", false, 0)

  action stepCommit: bool = {
    nondet fa = Set(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15).oneOf()
    commitA(fa)
  }
  action stepCatalogCommit: bool = {
    nondet fa = 0.to(15).oneOf()
    nondet cat = Set(511, 510, 509, 507, 503, 495, 479, 447, 383, 255, 0).oneOf()
    catalogCommit(fa, cat)
  }
  action stepPrepare: bool = {
    nondet ok = Set(true, false).oneOf()
    prepare(ok)
  }
  action stepPublish: bool = {
    nondet ok = Set(true, false).oneOf()
    publish(ok)
  }
  action stepIdentify: bool = {
    nondet ok = Set(true, false).oneOf()
    identify(ok)
  }
  action stepAdmit: bool = {
    nondet ok = Set(true, false).oneOf()
    admit(ok)
  }

  action step: bool = any {
    stepPrepare,
    stepPublish,
    begin,
    stepIdentify,
    stepAdmit,
    stepCommit,
    stepCatalogCommit,
    create,
    rival,
    invalidate,
    stopA,
    finish,
    settle,
    release,
    hardExit,
  }

  // The checked invariant, from the design text over the recorded state.
  val safe = all {
    rights >= 0 and rights <= 1,
    rights == 1 implies (phase == "Published" and published),
    attempts >= 0 and attempts <= 1,
    releases >= 0 and releases <= 1,
    starts >= 0 and rivalStarts >= 0 and starts + rivalStarts <= 1,
    starts == 1 implies (everCommitted and claimed),
    everCommitted implies (not(everInvalidated) and published and authenticated and admitted and attempts == 1),
    phase == "Committed" implies everCommitted,
    phase == "Invalidated" implies (rights == 0 and starts == 0),
    admitted implies authenticated,
    authenticated implies attempts == 1,
    borrow implies attempts == 1,
    phase == "Dead" implies (rights == 0 and not(borrow)),
    releases == 1 implies (phase == "Settled" and not(borrow)),
    // a commit needs every measured fact and a live, unclaimed, unstopped right
    (op == "commit" and accepted) implies
      (inFacts == 15 and everCommitted and rights == 0 and phase == "Committed" and not(stop) and authenticated and admitted),
    (op == "commit" and not(accepted) and phase == "Invalidated") implies (rights == 0 and not(everCommitted)),
    (op == "catalogCommit" and accepted) implies
      (inFacts == 15 and inCatalog == 511 and everCommitted and rights == 0 and
       phase == "Committed" and not(stop) and not(claimed) and authenticated and admitted),
    (op == "catalogCommit" and not(accepted) and phase == "Invalidated") implies
      (rights == 0 and not(everCommitted)),
    op != "catalogCommit" implies inCatalog == 0,
    (op == "create" and accepted) implies (starts == 1 and claimed and everCommitted),
    (op == "release" and accepted) implies not(borrow),
    (op == "begin" and accepted) implies (not(stop) and borrow and attempts == 1),
    op == "init" implies (phase == "New" and accepted),
  }

  // ---------------------------------------------------------------------
  // Named traces
  // ---------------------------------------------------------------------

  action up: bool = init.then(prepare(true)).then(publish(true)).then(begin).then(identify(true)).then(admit(true))

  run success_run = up
    .then(commitA(15)).expect(phase == "Committed" and rights == 0 and accepted and safe)
    .then(commitA(15)).expect(not(accepted) and phase == "Committed")
    .then(create).expect(starts == 1 and claimed and accepted)
    .then(create).expect(not(accepted) and starts == 1)
    .then(invalidate).expect(not(accepted) and phase == "Committed")
    .then(settle).expect(not(accepted))
    .then(finish).then(settle).then(release).expect(phase == "Settled" and releases == 1 and safe)

  run denied_run = init
    .then(prepare(true)).then(publish(true)).then(begin)
    .then(commitA(15)).expect(not(accepted) and phase == "Published")
    .then(identify(false)).expect(not(accepted) and not(authenticated))
    .then(admit(true)).expect(not(accepted))
    .then(identify(true)).then(admit(false)).expect(not(accepted) and not(admitted))
    .then(commitA(15)).expect(not(accepted) and phase == "Published" and rights == 1)
    .then(finish).then(begin).expect(not(accepted) and attempts == 1)

  run stale_grant_run = up
    .then(commitA(14)).expect(not(accepted) and phase == "Invalidated" and rights == 0 and safe)
    .then(commitA(15)).expect(not(accepted) and phase == "Invalidated")
    .then(create).expect(not(accepted) and starts == 0)
    .then(finish).then(settle).then(release).expect(releases == 1 and starts == 0 and safe)

  run owner_lost_run = up
    .then(commitA(13)).expect(not(accepted) and phase == "Invalidated" and rights == 0 and safe)
    .then(create).expect(not(accepted) and starts == 0)

  run id_taken_run = up
    .then(commitA(11)).expect(not(accepted) and phase == "Invalidated" and safe)

  run expired_run = up
    .then(commitA(7)).expect(not(accepted) and phase == "Invalidated" and safe)

  run stop_before_run = up
    .then(stopA).expect(phase == "Invalidated" and rights == 0 and stop and safe)
    .then(commitA(15)).expect(not(accepted) and phase == "Invalidated")
    .then(create).expect(not(accepted) and starts == 0)

  run stop_after_run = up
    .then(commitA(15)).then(stopA).expect(phase == "Committed" and stop and not(everInvalidated))
    .then(create).expect(accepted and starts == 1 and safe)

  run two_contenders_run = up
    .then(commitA(15)).then(rival).expect(claimed and rivalStarts == 1)
    .then(create).expect(not(accepted) and starts == 0 and phase == "Settled" and rivalStarts == 1 and safe)

  run contender_first_run = up
    .then(rival).then(commitA(15))
    .expect(not(accepted) and phase == "Invalidated" and starts == 0 and rivalStarts == 1 and safe)
    .then(rival).expect(not(accepted))

  run failed_claim_run = up
    .then(commitA(15)).then(rival).then(create).then(rival)
    .expect(not(accepted) and starts == 0 and rivalStarts == 1 and safe)

  run crash_before_create_run = up
    .then(commitA(15)).then(hardExit)
    .expect(phase == "Dead" and rights == 0 and not(borrow) and starts == 0 and not(claimed) and safe)
    .then(create).expect(not(accepted) and starts == 0)
    .then(release).expect(not(accepted) and releases == 0)

  run crash_after_create_run = up
    .then(commitA(15)).then(create).then(hardExit)
    .expect(phase == "Dead" and starts == 1 and releases == 0 and safe)
    .then(rival).expect(not(accepted) and rivalStarts == 0)
    .then(hardExit).expect(not(accepted))

  run release_borrowed_run = up
    .then(commitA(15)).then(create)
    .then(settle).expect(not(accepted) and phase == "Committed")
    .then(release).expect(not(accepted) and releases == 0)
    .then(finish).then(settle).then(release).expect(releases == 1 and safe)

  run expiry_run = init
    .then(prepare(true)).then(publish(true))
    .then(invalidate).expect(phase == "Invalidated" and rights == 0 and safe)
    .then(begin).expect(not(accepted))
    .then(settle).then(release).expect(phase == "Settled" and releases == 1 and starts == 0 and safe)

  run failed_publish_run = init
    .then(prepare(true)).then(publish(false)).expect(phase == "Invalidated" and rights == 0 and not(published))
    .then(begin).expect(not(accepted))
    .then(settle).then(release).expect(releases == 1 and safe)

  run failed_prepare_run = init
    .then(prepare(false)).expect(phase == "Settled" and rights == 0)
    .then(publish(true)).expect(not(accepted))
    .then(release).expect(releases == 1 and safe)

  run catalog_success_run = up.then(catalogCommit(15, 511))
    .expect(accepted and safe)
    .then(create).expect(accepted and starts == 1 and safe)
    .then(finish).then(settle).then(release).expect(releases == 1 and safe)

  action refuseCatalog(mask: int): bool = up.then(catalogCommit(15, mask))
    .expect(not(accepted) and phase == "Invalidated" and safe)
    .then(catalogCommit(15, 511)).then(create).expect(not(accepted) and starts == 0)
    .then(finish).then(settle).then(release).expect(releases == 1 and safe)

  run catalog_read_run = refuseCatalog(510)
  run catalog_source_run = refuseCatalog(509)
  run catalog_launch_run = refuseCatalog(507)
  run catalog_foreign_owner_run = refuseCatalog(503)
  run catalog_replaced_key_run = refuseCatalog(495)
  run catalog_inactive_run = refuseCatalog(479)
  run catalog_changed_source_run = refuseCatalog(447)
  run catalog_changed_inputs_run = refuseCatalog(383)
  run catalog_changed_request_run = refuseCatalog(255)

  run catalog_stop_run = up.then(stopA).then(catalogCommit(15, 511))
    .expect(not(accepted) and phase == "Invalidated" and starts == 0 and safe)
    .then(finish).then(settle).then(release).expect(releases == 1 and safe)

  run catalog_rival_run = up.then(rival).then(catalogCommit(15, 511))
    .expect(not(accepted) and phase == "Invalidated" and starts == 0 and rivalStarts == 1 and safe)
    .then(finish).then(settle).then(release).expect(releases == 1 and safe)

  // Seeded start for the mutant controls: an authenticated, admitted borrow.
  action mutantInit: bool = up
  action mutantInvalidated: bool = up.then(invalidate)
}
