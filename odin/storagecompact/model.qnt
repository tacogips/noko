module model {
  // One `storage compact` command. Discovery collapses repeated files, each
  // store is measured, the plan is sealed and then one vacuum at a time is
  // issued and completed. `inp` carries each step's operation and inputs so the
  // replay drives the public decisions of odin/storagecompact from the trace.
  type Seen = { ino: int, octets: int }
  type S = {
    phase: str, refusal: str, apply: bool, live: bool,
    measured: int, issued: int, completed: int, kept: int, reclaim: int
  }
  type Inp = {
    op: str, apply: bool, live: bool, seen: List[Seen],
    bytes: int, pages: int, free: int, page: int,
    unchanged: bool, lock: str, same: bool, why: str
  }

  var s: S
  var inp: Inp

  pure val U32 = 4294967295
  pure val PAGE_SIZES = Set(512, 1024, 2048, 4096, 8192, 16384, 32768, 65536)

  pure def mk(o: str): Inp = {
    op: o, apply: false, live: false, seen: [], bytes: 0, pages: 0, free: 0, page: 0,
    unchanged: false, lock: "Unheld", same: false, why: "None"
  }
  pure def fresh(ap: bool, lv: bool): S = {
    phase: "Measuring", refusal: "None", apply: ap, live: lv,
    measured: 0, issued: 0, completed: 0, kept: 0, reclaim: 0
  }

  pure def failed(state: S, why: str): S =
    if (state.phase == "Failed" or state.phase == "Done") state
    else { ...state, phase: "Failed", refusal: why }

  pure def verdict(bytes: int, pages: int, free: int, page: int): str =
    if (pages < 0 or free < 0 or page < 0) "Corrupt"
    else if (pages > U32 or free > U32) "Overflow"
    else if (pages == 0 or free > pages) "Corrupt"
    else if (not(PAGE_SIZES.contains(page))) "Corrupt"
    else if (pages * page != bytes) "Corrupt"
    else "None"

  action init: bool = all {
    s' = fresh(false, false),
    inp' = mk("start")
  }

  action newCommand(ap: bool, lv: bool): bool = all {
    s' = fresh(ap, lv),
    inp' = { ...mk("new"), apply: ap, live: lv }
  }

  pure def inodes(files: List[Seen]): Set[int] =
    files.foldl(Set(), (acc, f) => acc.union(Set(f.ino)))

  pure def consistent(files: List[Seen]): bool =
    files.indices().forall(i => files.indices().forall(j =>
      files[i].ino != files[j].ino or files[i].octets == files[j].octets))

  action discoverFiles(files: List[Seen]): bool = all {
    s.phase == "Measuring", s.measured == 0,
    s' = if (consistent(files)) { ...s, kept: inodes(files).size() } else failed(s, "Changed"),
    inp' = { ...mk("discover"), seen: files }
  }

  action measureStore(bytes: int, pages: int, free: int, page: int): bool = all {
    s.phase == "Measuring",
    s' = if (verdict(bytes, pages, free, page) == "None")
           { ...s, measured: s.measured + 1, reclaim: free * page }
         else failed(s, verdict(bytes, pages, free, page)),
    inp' = { ...mk("measure"), bytes: bytes, pages: pages, free: free, page: page }
  }

  action sealPlan: bool = all {
    s.phase == "Measuring",
    s' = { ...s, phase: if (s.apply and s.measured > 0) "Ready" else "Done" },
    inp' = mk("seal")
  }

  // Offered in every phase. Only a ready apply can issue or fail here.
  action issueVacuum(unchanged: bool, lock: str): bool = all {
    s' = if (not(s.apply) or s.phase != "Ready") s
         else if (not(unchanged)) failed(s, "Changed")
         else if (not(s.live) and lock != "Exclusive") failed(s, "Busy")
         else { ...s, phase: "Issuing", issued: s.issued + 1 },
    inp' = { ...mk("issue"), unchanged: unchanged, lock: lock }
  }

  action completeVacuum(same: bool): bool = all {
    s.phase == "Issuing",
    s' = if (not(same)) failed(s, "Changed")
         else { ...s, completed: s.completed + 1,
                phase: if (s.completed + 1 == s.measured) "Done" else "Ready" },
    inp' = { ...mk("complete"), same: same }
  }

  action failStep(why: str): bool = all {
    s' = failed(s, why),
    inp' = { ...mk("fail"), why: why }
  }

  action step: bool = any {
    nondet ap = Set(true, false).oneOf()
    nondet lv = Set(true, false).oneOf()
    newCommand(ap, lv),
    nondet ino = Set(1, 2).oneOf()
    nondet octets = Set(512, 1024).oneOf()
    discoverFiles([{ ino: 1, octets: 512 }, { ino: ino, octets: octets }]),
    nondet pages = Set(-1, 0, 1, 2, U32 + 1).oneOf()
    nondet free = Set(0, 1, 3).oneOf()
    nondet page = Set(512, 513, 65536).oneOf()
    nondet extra = Set(0, 1).oneOf()
    measureStore(pages * page + extra, pages, free, page),
    sealPlan,
    nondet unchanged = Set(true, false).oneOf()
    nondet lock = Set("Unheld", "Exclusive", "Busy").oneOf()
    issueVacuum(unchanged, lock),
    nondet same = Set(true, false).oneOf()
    completeVacuum(same),
    nondet why = Set("Busy", "Sqlite", "Changed").oneOf()
    failStep(why),
  }

  val safe: bool = and {
    s.apply or s.issued == 0,
    s.completed <= s.issued,
    s.issued <= s.completed + 1,
    s.completed <= s.measured,
    s.phase == "Issuing" implies s.issued == s.completed + 1,
    s.phase == "Failed" iff s.refusal != "None",
  }

  run overlap_run = init.then(newCommand(false, false))
    .then(discoverFiles([{ ino: 1, octets: 512 }, { ino: 2, octets: 512 }, { ino: 1, octets: 512 }]))
    .expect(s.kept == 2)

  run zero_free_run = init.then(newCommand(false, false))
    .then(measureStore(1024, 2, 0, 512)).then(sealPlan)
    .expect(s.phase == "Done" and s.reclaim == 0 and s.measured == 1)

  run bad_counts_run = init.then(newCommand(true, false))
    .then(measureStore(1024, 2, 3, 512)).then(issueVacuum(true, "Exclusive"))
    .expect(s.refusal == "Corrupt" and s.issued == 0)

  run overflow_run = init.then(newCommand(true, false))
    .then(measureStore(0, U32 + 1, 0, 512)).then(issueVacuum(true, "Exclusive"))
    .expect(s.refusal == "Overflow" and s.issued == 0)

  run plan_live_run = init.then(newCommand(false, true))
    .then(measureStore(1024, 2, 1, 512)).then(sealPlan).then(issueVacuum(true, "Unheld"))
    .expect(s.issued == 0 and s.phase == "Done")

  run busy_default_run = init.then(newCommand(true, false))
    .then(measureStore(1024, 2, 1, 512)).then(sealPlan).then(issueVacuum(true, "Busy"))
    .expect(s.refusal == "Busy" and s.issued == 0)

  run live_success_run = init.then(newCommand(true, true))
    .then(measureStore(1024, 2, 1, 512)).then(sealPlan).then(issueVacuum(true, "Unheld"))
    .then(completeVacuum(true))
    .expect(s.phase == "Done" and s.completed == 1)

  run live_busy_run = init.then(newCommand(true, true))
    .then(measureStore(1024, 2, 1, 512)).then(sealPlan).then(issueVacuum(true, "Unheld"))
    .then(failStep("Busy")).then(issueVacuum(true, "Exclusive"))
    .expect(s.refusal == "Busy" and s.issued == 1 and s.completed == 0)

  run swap_run = init.then(newCommand(true, false))
    .then(measureStore(1024, 2, 1, 512)).then(sealPlan).then(issueVacuum(false, "Exclusive"))
    .expect(s.refusal == "Changed" and s.issued == 0)

  run partial_run = init.then(newCommand(true, false))
    .then(measureStore(1024, 2, 1, 512)).then(measureStore(65536, 1, 1, 65536)).then(sealPlan)
    .then(issueVacuum(true, "Exclusive")).then(completeVacuum(true))
    .then(issueVacuum(true, "Exclusive")).then(completeVacuum(false))
    .then(issueVacuum(true, "Exclusive"))
    .expect(s.refusal == "Changed" and s.issued == 2 and s.completed == 1)
}
