// Independent Quint model of the confirmed receipt repair rule (docs/migration/
// receipt-repair.md). The destination entry is one of absent, current (exact
// canonical projection of the head), prefix (canonical strict prefix whose
// ancestry the committed journal confirms), wrong (prefix shaped but not an
// ancestor of the head) and foreign (anything else). Operations are the
// crash cut that leaves the journal one commit ahead of the entry, a read
// only status, and a repair by the exclusive writer with an optional
// publication failure. The decision table is computed here from the design
// text and replayed against the production runhost decision by the native
// test in receipt_repair_test.odin. Out of scope: filesystem races, which
// have native and process tests.
module receipt_repair {
  type Inp = {
    op: str, dest0: str, head0: int, launches0: int, failPub: bool,
    missing: bool, exact: bool, shape: bool, ancestry: bool
  }
  type Obs = { missing: bool, exact: bool, shape: bool, ancestry: bool }

  var inp: Inp
  var dest: str
  var journalRev: int
  var launches: int
  var commits: int
  var dec: str
  var wrote: bool
  var err: bool
  var visible: bool
  var destChanged: bool
  var moved: bool

  pure val noInp: Inp = {
    op: "init", dest0: "absent", head0: 1, launches0: 0, failPub: false,
    missing: false, exact: false, shape: false, ancestry: false
  }

  pure def obsOf(d: str): Obs = {
    missing: d == "absent", exact: d == "current",
    shape: d == "prefix" or d == "wrong", ancestry: d == "prefix"
  }

  pure def decide(o: Obs): str =
    if (o.missing) "install"
    else if (o.exact) "unchanged"
    else if (o.shape and o.ancestry) "replace"
    else "reject"

  action setup(d: str, h: int, l: int): bool = all {
    d != "prefix" or h >= 2,
    d != "wrong" or h >= 2,
    inp' = { ...noInp, dest0: d, head0: h, launches0: l },
    dest' = d, journalRev' = h, launches' = l, commits' = 0, dec' = "none",
    wrote' = false, err' = false, visible' = (d == "current"),
    destChanged' = false, moved' = false,
  }

  // The journal commits and the process dies before the entry is updated.
  action commitCrash: bool = all {
    journalRev < 4,
    inp' = { ...noInp, op: "commit_crash" },
    journalRev' = journalRev + 1, commits' = commits + 1,
    dest' = if (dest == "current") "prefix" else dest,
    launches' = launches, dec' = "none", wrote' = false, err' = false,
    visible' = false, destChanged' = (dest == "current"), moved' = true,
  }

  // Status never creates, repairs or launches. It is unavailable unless the
  // entry is the exact projection.
  action status: bool = all {
    inp' = { ...noInp, op: "status" },
    dest' = dest, journalRev' = journalRev, launches' = launches, commits' = commits,
    dec' = "none", wrote' = false, err' = (dest != "current"),
    visible' = (dest == "current"), destChanged' = false, moved' = false,
  }

  pure def writes(o: Obs, f: bool): bool =
    (decide(o) == "install" or decide(o) == "replace") and not(f)

  action repairWith(o: Obs, f: bool): bool = all {
    inp' = { ...noInp, op: "repair", failPub: f, missing: o.missing, exact: o.exact,
             shape: o.shape, ancestry: o.ancestry },
    dest' = if (writes(o, f)) "current" else dest,
    journalRev' = journalRev, launches' = launches, commits' = commits,
    dec' = decide(o), wrote' = writes(o, f),
    err' = ((decide(o) == "reject") or
            ((decide(o) == "install" or decide(o) == "replace") and f)),
    visible' = (writes(o, f) or dest == "current"),
    destChanged' = writes(o, f), moved' = false,
  }

  action repair(f: bool): bool = repairWith(obsOf(dest), f)

  action step: bool = any {
    commitCrash,
    status,
    all {
      nondet f = oneOf(Set(true, false))
      repair(f)
    },
  }

  action initAny: bool = all {
    nondet d = oneOf(Set("absent", "current", "prefix", "wrong", "foreign"))
    nondet h = oneOf(Set(1, 2))
    nondet l = oneOf(Set(0, 1))
    setup(d, h, l)
  }

  val writeDecs = Set("install", "replace")

  // Reads change nothing. A write happens only for install or replace and
  // never on failure. Reject and unchanged leave the entry in place. The
  // journal head, launches and commits move only by the crash cut.
  val safe = all {
    visible == (dest == "current"),
    inp.op == "status" implies (not(destChanged) and not(moved) and not(wrote)),
    inp.op == "repair" implies not(moved),
    wrote implies (writeDecs.contains(dec) and destChanged),
    (destChanged and inp.op == "repair") implies wrote,
    dec == "reject" implies (not(destChanged) and err),
    dec == "unchanged" implies (not(destChanged) and not(err)),
    (inp.op == "repair" and inp.failPub) implies not(wrote),
    commits >= 0 and journalRev >= 1 and launches >= 0,
  }

  // Positive witnesses and the crash, read, recovery, failure and retry
  // traces required by the design.
  run absent_run =
    setup("absent", 1, 0)
      .then(status)
      .then(repair(false))
      .expect(dest == "current" and wrote and dec == "install")
      .then(status)
      .expect(visible and not(err))
      .then(repair(false))
      .expect(dec == "unchanged" and not(wrote) and dest == "current")
      .then(status)

  run stale_run =
    setup("current", 1, 1)
      .then(commitCrash)
      .then(status)
      .expect(err and not(visible) and dest == "prefix")
      .then(repair(false))
      .expect(dec == "replace" and wrote and journalRev == 2 and launches == 1)
      .then(repair(false))
      .expect(dec == "unchanged" and not(wrote))
      .then(status)

  run failure_retry_run =
    setup("prefix", 2, 1)
      .then(repair(true))
      .expect(err and not(wrote) and dest == "prefix" and not(visible))
      .then(status)
      .expect(err)
      .then(repair(false))
      .expect(wrote and dest == "current" and launches == 1)
      .then(status)
      .expect(visible and not(err))
      .then(commitCrash)
      .expect(dest == "prefix")
      .then(repair(false))
      .expect(dec == "replace" and journalRev == 3 and commits == 1)
      .then(status)

  run reject_run =
    setup("foreign", 2, 0)
      .then(repair(false))
      .expect(dec == "reject" and err and dest == "foreign" and not(wrote))
      .then(repair(false))
      .expect(dec == "reject" and dest == "foreign")
      .then(status)
      .expect(err and not(visible))
      .then(repair(true))
      .expect(dest == "foreign" and not(wrote))
      .then(status)

  run wrong_prefix_run =
    setup("wrong", 2, 1)
      .then(repair(false))
      .expect(dec == "reject" and dest == "wrong" and not(wrote) and err)
      .then(repair(false))
      .expect(dest == "wrong" and launches == 1 and journalRev == 2)
      .then(status)

  run install_failure_run =
    setup("absent", 1, 0)
      .then(repair(true))
      .expect(err and dest == "absent" and not(wrote))
      .then(repair(false))
      .expect(dest == "current" and wrote and commits == 0)
      .then(status)

  run terminal_cut_run =
    setup("current", 2, 1)
      .then(commitCrash)
      .then(commitCrash)
      .expect(journalRev == 4 and dest == "prefix")
      .then(repair(false))
      .expect(dec == "replace" and journalRev == 4 and commits == 2)
      .then(repair(false))
      .expect(dec == "unchanged" and not(wrote))
      .then(status)
}
