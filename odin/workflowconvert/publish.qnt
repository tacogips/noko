// The order of effects of `workflow convert --dir`
// (odin/cmd/noko/workflow_convert_publish_darwin.odin): nothing is written
// before the destination is verified and the report fits, only an acquired
// stage file is removed, and one directory sync follows the last rename.
module publish {
  var phase: str
  var made: bool
  var owned: bool
  var foreignRemoved: bool
  var pending: int
  var committed: int
  var syncs: int

  action init = all {
    phase' = "walk",
    made' = false,
    owned' = false,
    foreignRemoved' = false,
    pending' = 2,
    committed' = 0,
    syncs' = 0,
  }

  action walkAs(outcome: str): bool = all {
    phase == "walk",
    phase' = if (outcome == "ok") "prepare" else "refused",
    made' = made, owned' = owned, foreignRemoved' = foreignRemoved,
    pending' = pending, committed' = committed, syncs' = syncs,
  }

  // false: an allocation failed or the report is over its bound.
  action prepareAs(ready: bool): bool = all {
    phase == "prepare",
    phase' = if (ready) "mkdir" else "refused",
    made' = made, owned' = owned, foreignRemoved' = foreignRemoved,
    pending' = pending, committed' = committed, syncs' = syncs,
  }

  action mkdirAs(ok: bool): bool = all {
    phase == "mkdir",
    phase' = if (ok) "publish" else "refused",
    made' = ok,
    owned' = owned, foreignRemoved' = foreignRemoved,
    pending' = pending, committed' = committed, syncs' = syncs,
  }

  // A collision acquires nothing, so nothing is removed.
  action stageAs(collision: bool): bool = all {
    phase == "publish", pending > 0, not(owned),
    owned' = not(collision),
    pending' = if (collision) pending - 1 else pending,
    phase' = phase, made' = made, foreignRemoved' = foreignRemoved,
    committed' = committed, syncs' = syncs,
  }

  // Either way the acquired stage is gone afterwards.
  action finishStageAs(renamed: bool): bool = all {
    phase == "publish", owned,
    owned' = false,
    pending' = pending - 1,
    committed' = if (renamed) committed + 1 else committed,
    phase' = phase, made' = made, foreignRemoved' = foreignRemoved, syncs' = syncs,
  }

  action sync = all {
    phase == "publish", pending == 0, not(owned),
    syncs' = if (committed > 0) syncs + 1 else syncs,
    phase' = "report",
    made' = made, owned' = owned, foreignRemoved' = foreignRemoved,
    pending' = pending, committed' = committed,
  }

  action report = all {
    phase == "report",
    phase' = "done",
    made' = made, owned' = owned, foreignRemoved' = foreignRemoved,
    pending' = pending, committed' = committed, syncs' = syncs,
  }

  action step = any {
    nondet o = Set("ok", "inside", "failed").oneOf()
    walkAs(o),
    nondet ready = Bool.oneOf()
    prepareAs(ready),
    nondet ok = Bool.oneOf()
    mkdirAs(ok),
    nondet collision = Bool.oneOf()
    stageAs(collision),
    nondet renamed = Bool.oneOf()
    finishStageAs(renamed),
    sync,
    report,
  }

  val safe = and {
    not(foreignRemoved),
    phase == "refused" implies and { not(made), committed == 0 },
    owned implies phase == "publish",
    committed > 0 implies made,
    phase == "done" and committed > 0 implies syncs == 1,
    syncs <= 1,
  }

  run mixed_run = init
    .then(walkAs("ok"))
    .then(prepareAs(true))
    .then(mkdirAs(true))
    .then(stageAs(false))
    .then(finishStageAs(true))
    .then(stageAs(false))
    .then(finishStageAs(false))
    .then(sync)
    .then(report)
    .expect(safe and committed == 1 and syncs == 1 and phase == "done")

  run unverified_run = init
    .then(walkAs("failed"))
    .expect(safe and phase == "refused" and not(made))

  run no_room_run = init
    .then(walkAs("ok"))
    .then(prepareAs(false))
    .expect(safe and not(made))
}
