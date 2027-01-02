// The order of effects of `workflow convert --dir`
// (odin/cmd/noko/workflow_convert_publish_darwin.odin): nothing is written
// before the destination is verified and the report fits, a directory this call
// made is confirmed through its parent before the first stage, files go only
// into a directory the caller alone can change, only an acquired stage file is renamed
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
  // this call made the directory, and its parent was synced since
  var fresh: bool
  var confirmed: bool
  // the directory or its parent failed to close after the effects
  var lateFault: bool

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
    fresh' = false,
    confirmed' = false,
    lateFault' = false,
  }

  action walkAs(outcome: str): bool = all {
    phase == "walk",
    phase' = if (outcome == "ok") "prepare" else "refused",
    made' = made, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
    fresh' = fresh, confirmed' = confirmed,
    lateFault' = lateFault,
  }

  // false: an allocation failed or the report is over its bound.
  action prepareAs(ready: bool): bool = all {
    phase == "prepare",
    phase' = if (ready) "mkdir" else "refused",
    made' = made, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
    fresh' = fresh, confirmed' = confirmed,
    lateFault' = lateFault,
  }

  // "created": this call made the directory. "existing": it was there or
  // somebody else made it first. "shared": others can change it. made means a
  // directory that files may go into.
  action mkdirAs(outcome: str): bool = all {
    phase == "mkdir",
    phase' = if (outcome == "created") "confirm" else if (outcome == "existing") "publish" else "refused",
    made' = (outcome == "created" or outcome == "existing"),
    fresh' = (outcome == "created"),
    confirmed' = confirmed,
    owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
    lateFault' = lateFault,
  }

  // The parent of a new directory is synced before the first stage.
  action confirmAs(ok: bool): bool = all {
    phase == "confirm",
    phase' = if (ok) "publish" else "refused",
    confirmed' = ok,
    made' = ok,
    fresh' = fresh, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
    lateFault' = lateFault,
  }

  // The control: publication without the barrier. It is not part of step.
  action skipConfirm = all {
    phase == "confirm",
    phase' = "publish",
    confirmed' = confirmed,
    made' = made, fresh' = fresh, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
    lateFault' = lateFault,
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
    fresh' = fresh, confirmed' = confirmed,
    lateFault' = lateFault,
  }

  // Another writer replaces the acquired stage.
  action replace = all {
    phase == "publish", owned, name == "ours",
    name' = "foreign",
    phase' = phase, made' = made, owned' = owned,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
    fresh' = fresh, confirmed' = confirmed,
    lateFault' = lateFault,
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
      foreignPublished' = (foreignPublished or (acts and renamed and name == "foreign")),
      foreignRemoved' = (foreignRemoved or (acts and not(renamed) and name == "foreign")),
      name' = if (acts) "free" else name,
      phase' = phase, made' = made, syncs' = syncs,
      fresh' = fresh, confirmed' = confirmed,
      lateFault' = lateFault,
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
    fresh' = fresh, confirmed' = confirmed,
    lateFault' = lateFault,
  }

  action report = all {
    phase == "report",
    phase' = "release",
    made' = made, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
    fresh' = fresh, confirmed' = confirmed,
    lateFault' = lateFault,
  }

  // The directory and then its parent are closed. A failure here is late: the
  // committed files stay and the command fails. "refused" is only ever a stop
  // before publication.
  action releaseAs(ok: bool): bool = all {
    phase == "release",
    phase' = if (ok) "done" else "late",
    lateFault' = not(ok),
    made' = made, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
    fresh' = fresh, confirmed' = confirmed,
  }

  // The control: a failed close that is reported as success. It is not part of
  // step.
  action releaseBlind = all {
    phase == "release",
    phase' = "done",
    lateFault' = true,
    made' = made, owned' = owned, name' = name,
    foreignRemoved' = foreignRemoved, foreignPublished' = foreignPublished,
    pending' = pending, committed' = committed, syncs' = syncs,
    fresh' = fresh, confirmed' = confirmed,
  }

  action step = any {
    nondet o = Set("ok", "inside", "failed").oneOf()
    walkAs(o),
    nondet ready = Bool.oneOf()
    prepareAs(ready),
    nondet m = Set("created", "existing", "shared", "failed").oneOf()
    mkdirAs(m),
    nondet synced = Bool.oneOf()
    confirmAs(synced),
    nondet collision = Bool.oneOf()
    stageAs(collision),
    replace,
    nondet renamed = Bool.oneOf()
    finishStageAs(renamed),
    sync,
    report,
    nondet released = Bool.oneOf()
    releaseAs(released),
  }

  val safe = and {
    not(foreignRemoved),
    not(foreignPublished),
    phase == "refused" implies and { not(made), committed == 0 },
    owned implies phase == "publish",
    committed > 0 implies made,
    (phase == "done" or phase == "late") and committed > 0 implies syncs == 1,
    phase == "done" implies not(lateFault),
    phase == "late" implies lateFault,
    syncs <= 1,
    fresh and (owned or committed > 0) implies confirmed,
  }

  action publishing = walkAs("ok")
    .then(prepareAs(true))
    .then(mkdirAs("existing"))
    .then(stageAs(false))

  run mixed_run = init
    .then(publishing)
    .then(finishStageAs(true))
    .then(stageAs(false))
    .then(finishStageAs(false))
    .then(sync)
    .then(report)
    .then(releaseAs(true))
    .expect(safe and committed == 1 and syncs == 1 and phase == "done")

  action published = publishing
    .then(finishStageAs(true))
    .then(stageAs(false))
    .then(finishStageAs(true))
    .then(sync)
    .then(report)

  run late_failure_run = init
    .then(published)
    .then(releaseAs(false))
    .expect(safe and phase == "late" and committed == 2 and syncs == 1)

  // The control: success after a failed close breaks safety.
  run blind_release_run = init
    .then(published)
    .then(releaseBlind)
    .expect(phase == "done" and lateFault and not(safe))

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

  run created_run = init
    .then(walkAs("ok"))
    .then(prepareAs(true))
    .then(mkdirAs("created"))
    .then(confirmAs(true))
    .then(stageAs(false))
    .then(finishStageAs(true))
    .expect(safe and confirmed and committed == 1)

  run unconfirmed_run = init
    .then(walkAs("ok"))
    .then(prepareAs(true))
    .then(mkdirAs("created"))
    .then(confirmAs(false))
    .expect(safe and phase == "refused" and committed == 0 and not(owned))

  run skipped_barrier_run = init
    .then(walkAs("ok"))
    .then(prepareAs(true))
    .then(mkdirAs("created"))
    .then(skipConfirm)
    .then(stageAs(false))
    .expect(not(confirmed) and owned and not(safe))

  run unverified_run = init
    .then(walkAs("failed"))
    .expect(safe and phase == "refused" and not(made))

  run no_room_run = init
    .then(walkAs("ok"))
    .then(prepareAs(false))
    .expect(safe and not(made))
}
