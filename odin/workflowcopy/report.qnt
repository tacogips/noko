// The order of `workflow checkout|create` (copy_complete in
// odin/cmd/noko/workflow_copy_darwin.odin). The catalog owner holds the writer
// lock from open to close. The selection is finished once, the owner is closed
// once, and only then is a stream written. A failed cleanup or output never
// undoes a publication.
module report {
  // "start", "open", "selected", "worked", "closing", "reporting", "done"
  var phase: str
  // "none", "held", "closed", or "stuck" after a failed close
  var owner: str
  var selected: bool
  var finishes: int
  var closes: int
  var published: bool
  var unclean: bool
  var printed: bool
  var failed: bool

  action init = all {
    phase' = "start", owner' = "none", selected' = false, finishes' = 0,
    closes' = 0, published' = false, unclean' = false, printed' = false,
    failed' = false,
  }

  action openAs(acquired: bool): bool = all {
    phase == "start",
    phase' = if (acquired) "open" else "reporting",
    owner' = if (acquired) "held" else "none",
    selected' = selected, finishes' = finishes, closes' = closes,
    published' = published, unclean' = unclean, printed' = printed,
    failed' = not(acquired),
  }

  // acquired false: a missing or mismatched head, or a refused selection.
  action selectAs(acquired: bool): bool = all {
    phase == "open",
    phase' = if (acquired) "selected" else "closing",
    selected' = acquired,
    owner' = owner, finishes' = finishes, closes' = closes,
    published' = published, unclean' = unclean, printed' = printed,
    failed' = not(acquired),
  }

  // commit false: a refusal before or during publication.
  action workAs(commit: bool): bool = all {
    phase == "selected",
    phase' = "worked", published' = commit,
    owner' = owner, selected' = selected, finishes' = finishes,
    closes' = closes, unclean' = unclean, printed' = printed,
    failed' = not(commit),
  }

  action finishAs(clean: bool): bool = all {
    phase == "worked",
    phase' = "closing", selected' = false, finishes' = finishes + 1,
    unclean' = not(clean),
    owner' = owner, closes' = closes, published' = published,
    printed' = printed, failed' = failed or not(clean),
  }

  action closeAs(clean: bool): bool = all {
    phase == "closing",
    phase' = "reporting", closes' = closes + 1,
    owner' = if (clean) "closed" else "stuck",
    unclean' = unclean or not(clean),
    selected' = selected, finishes' = finishes, published' = published,
    printed' = printed, failed' = failed or not(clean),
  }

  action printAs(written: bool): bool = all {
    phase == "reporting",
    phase' = "done", printed' = true,
    failed' = failed or not(written),
    owner' = owner, selected' = selected, finishes' = finishes,
    closes' = closes, published' = published, unclean' = unclean,
  }

  action step = any {
    nondet opened = Bool.oneOf()
    openAs(opened),
    nondet taken = Bool.oneOf()
    selectAs(taken),
    nondet commit = Bool.oneOf()
    workAs(commit),
    nondet finishClean = Bool.oneOf()
    finishAs(finishClean),
    nondet closeClean = Bool.oneOf()
    closeAs(closeClean),
    nondet written = Bool.oneOf()
    printAs(written),
  }

  val safe = and {
    finishes <= 1,
    closes <= 1,
    printed implies and {
      owner != "held",
      not(selected),
    },
    phase == "done" and owner != "none" implies closes == 1,
    phase == "done" and unclean implies failed,
    phase == "done" and not(published) implies failed,
  }

  run committed_run = init
    .then(openAs(true)).then(selectAs(true)).then(workAs(true))
    .then(finishAs(true)).then(closeAs(true)).then(printAs(true))
    .expect(safe and published and finishes == 1 and not(failed))

  run unclean_close_run = init
    .then(openAs(true)).then(selectAs(true)).then(workAs(true))
    .then(finishAs(true)).then(closeAs(false)).then(printAs(true))
    .expect(safe and published and failed and owner == "stuck")

  run unclean_finish_run = init
    .then(openAs(true)).then(selectAs(true)).then(workAs(true))
    .then(finishAs(false)).then(closeAs(true)).then(printAs(true))
    .expect(safe and published and failed)

  run refused_select_run = init
    .then(openAs(true)).then(selectAs(false)).then(closeAs(true))
    .then(printAs(true))
    .expect(safe and finishes == 0 and closes == 1 and failed)

  run busy_open_run = init
    .then(openAs(false)).then(printAs(true))
    .expect(safe and closes == 0 and failed)
}
