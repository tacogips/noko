// The order of effects of `workflow convert --dir`
// (odin/cmd/noko/workflow_convert_publish_darwin.odin): nothing is written
// before the destination is verified and the report fits, files go only into a
// directory the caller alone can change, only an acquired stage file is renamed
// or removed, and one directory sync follows the last rename. Another writer
// may take over the stage name; the identity comparison is what keeps its entry
// out of the rename and the removal. The comparison and the rename are two
// steps in production: the model assumes no replacement between them, which is
// the same-user assumption the source states.
module publish {
  var phase: str
  var made: bool
  var owned: bool
  // what the current stage name holds: "free", "ours" or "foreign"
  var name: str
  var foreignRemoved: bool
  var foreignPublished: bool
  var pending: int
  var committed: int
  var syncs: int

  action init = all {
    phase' = "walk",
    made' = false,
    owned' = false,
    name' = "free",
    foreignRemoved' = false,
    foreignPublished' = false,
    pending' = 2,
    committed' = 0,
    syncs' = 0,
  }

  action walkAs(outcome: str): bool = all {
    phase == "walk",
    phase' = if (outcome == "ok") "prepare" else "refused",
    made' = made, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
  }

  // false: an allocation failed or the report is over its bound.
  action prepareAs(ready: bool): bool = all {
    phase == "prepare",
    phase' = if (ready) "mkdir" else "refused",
    made' = made, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
  }

  // "shared": the directory, made now or found, is one others can change.
  action mkdirAs(outcome: str): bool = all {
    phase == "mkdir",
    phase' = if (outcome == "ok") "publish" else "refused",
    made' = (outcome == "ok"),
    owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
  }

  // A collision acquires nothing: the entry under that name is left alone and
  // the next attempt has another name.
  action stageAs(collision: bool): bool = all {
    phase == "publish", pending > 0, not(owned),
    owned' = not(collision),
    name' = if (collision) "free" else "ours",
    pending' = if (collision) pending - 1 else pending,
    phase' = phase, made' = made,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    committed' = committed, syncs' = syncs,
  }

  // Another writer replaces the acquired stage.
  action replace = all {
    phase == "publish", owned, name == "ours",
    name' = "foreign",
    phase' = phase, made' = made, owned' = owned,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
  }

  // renamed false stands for any failure, which ends with a removal. checked
  // false is the blind variant, which acts on whatever holds the name.
  action finishAs(renamed: bool, checked: bool): bool = {
    val acts = not(checked) or name == "ours"
    all {
      phase == "publish", owned,
      owned' = false,
      pending' = pending - 1,
      committed' = if (acts and renamed) committed + 1 else committed,
      foreignPublished' = foreignPublished or (acts and renamed and name == "foreign"),
      foreignRemoved' = foreignRemoved or (acts and not(renamed) and name == "foreign"),
      name' = if (acts) "free" else name,
      phase' = phase, made' = made, syncs' = syncs,
    }
  }

  action finishStageAs(renamed: bool): bool = finishAs(renamed, true)

  action sync = all {
    phase == "publish", pending == 0, not(owned),
    syncs' = if (committed > 0) syncs + 1 else syncs,
    phase' = "report",
    made' = made, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed,
  }

  action report = all {
    phase == "report",
    phase' = "done",
    made' = made, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
  }

  action step = any {
    nondet o = Set("ok", "inside", "failed").oneOf()
    walkAs(o),
    nondet ready = Bool.oneOf()
    prepareAs(ready),
    nondet m = Set("ok", "shared", "failed").oneOf()
    mkdirAs(m),
    nondet collision = Bool.oneOf()
    stageAs(collision),
    replace,
    nondet renamed = Bool.oneOf()
    finishStageAs(renamed),
    sync,
    report,
  }

  val safe = and {
    not(foreignRemoved),
    not(foreignPublished),
    phase == "refused" implies and { not(made), committed == 0 },
    owned implies phase == "publish",
    committed > 0 implies made,
    phase == "done" and committed > 0 implies syncs == 1,
    syncs <= 1,
  }

  action publishing = walkAs("ok")
    .then(prepareAs(true))
    .then(mkdirAs("ok"))
    .then(stageAs(false))

  run mixed_run = init
    .then(publishing)
    .then(finishStageAs(true))
    .then(stageAs(false))
    .then(finishStageAs(false))
    .then(sync)
    .then(report)
    .expect(safe and committed == 1 and syncs == 1 and phase == "done")

  run replaced_run = init
    .then(publishing)
    .then(replace)
    .then(finishStageAs(true))
    .expect(safe and committed == 0 and name == "foreign")

  run replaced_cleanup_run = init
    .then(publishing)
    .then(replace)
    .then(finishStageAs(false))
    .expect(safe and name == "foreign")

  // The controls: without the comparison both effects reach the foreign entry.
  run blind_publish_run = init
    .then(publishing)
    .then(replace)
    .then(finishAs(true, false))
    .expect(foreignPublished and not(safe))

  run blind_cleanup_run = init
    .then(publishing)
    .then(replace)
    .then(finishAs(false, false))
    .expect(foreignRemoved and not(safe))

  run shared_run = init
    .then(walkAs("ok"))
    .then(prepareAs(true))
    .then(mkdirAs("shared"))
    .expect(safe and phase == "refused" and committed == 0)

  run unverified_run = init
    .then(walkAs("failed"))
    .expect(safe and phase == "refused" and not(made))

  run no_room_run = init
    .then(walkAs("ok"))
    .then(prepareAs(false))
    .expect(safe and not(made))
}
