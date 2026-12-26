// The order of `workflow checkout|create` (copy_complete in
// odin/cmd/noko/workflow_copy_darwin.odin). The catalog owner holds the writer
// lock from open to close. The selection is finished once, the owner is closed
// once, then both folders are released once, and only then is a stream written.
// A retained owner keeps both folders. A failed cleanup or output never undoes a
// publication; with unclean cleanup a published copy ends 1 and prints nothing
// to stdout.
module report {
  // "start", "open", "selected", "worked", "closing", "reporting", "done"
  var phase: str
  // "none", "held", or what close answered: "closed", "cleanup_failed", "retained"
  var owner: str
  var folders: int // held of the two
  var selected: bool
  var finishes: int
  var closes: int
  var published: bool
  var unclean: bool
  var printed: bool
  var stdout: bool // the success line went to stdout
  var status: int // -1 before the end
  var failed: bool

  action init = all {
    phase' = "start", owner' = "none", folders' = 2, selected' = false,
    finishes' = 0, closes' = 0, published' = false, unclean' = false,
    printed' = false, stdout' = false, status' = -1, failed' = false,
  }

  // Without an owner the folders are released at once; released false: that
  // release reported an error.
  action openAs(acquired: bool, released: bool): bool = all {
    phase == "start",
    phase' = (if (acquired) "open" else "reporting"),
    owner' = (if (acquired) "held" else "none"),
    folders' = (if (acquired) folders else 0),
    unclean' = (not(acquired) and not(released)),
    selected' = selected, finishes' = finishes, closes' = closes,
    published' = published, printed' = printed, stdout' = stdout,
    status' = status,
    failed' = (not(acquired)),
  }

  // acquired false: a missing or mismatched head, or a refused selection.
  action selectAs(acquired: bool): bool = all {
    phase == "open",
    phase' = (if (acquired) "selected" else "closing"),
    selected' = acquired,
    owner' = owner, folders' = folders, finishes' = finishes, closes' = closes,
    published' = published, unclean' = unclean, printed' = printed,
    stdout' = stdout, status' = status,
    failed' = (not(acquired)),
  }

  // commit false: a refusal before or during publication.
  action workAs(commit: bool): bool = all {
    phase == "selected",
    phase' = "worked", published' = commit,
    owner' = owner, folders' = folders, selected' = selected,
    finishes' = finishes, closes' = closes, unclean' = unclean,
    printed' = printed, stdout' = stdout, status' = status,
    failed' = (not(commit)),
  }

  action finishAs(clean: bool): bool = all {
    phase == "worked",
    phase' = "closing", selected' = false, finishes' = finishes + 1,
    unclean' = (not(clean)),
    owner' = owner, folders' = folders, closes' = closes,
    published' = published, printed' = printed, stdout' = stdout,
    status' = status, failed' = (failed or not(clean)),
  }

  // state is what close answered. released counts only when the folders are
  // released, which a retained owner does not allow.
  pure def dirtyClose(state: str, released: bool): bool =
    state != "closed" or (state != "retained" and not(released))

  action closeAs(state: str, released: bool): bool = all {
    phase == "closing",
    phase' = "reporting", closes' = closes + 1, owner' = state,
    folders' = (if (state == "retained") folders else 0),
    unclean' = (unclean or dirtyClose(state, released)),
    selected' = selected, finishes' = finishes, published' = published,
    printed' = printed, stdout' = stdout, status' = status,
    failed' = (failed or dirtyClose(state, released)),
  }

  pure def successLine(committed: bool, dirty: bool): bool = committed and not(dirty)

  action printAs(written: bool): bool = all {
    phase == "reporting",
    phase' = "done", printed' = true,
    stdout' = successLine(published, unclean),
    status' = (if (successLine(published, unclean) and written) 0 else 1),
    failed' = (failed or not(written)),
    owner' = owner, folders' = folders, selected' = selected,
    finishes' = finishes, closes' = closes, published' = published,
    unclean' = unclean,
  }

  action step = any {
    nondet opened = Bool.oneOf()
    nondet released = Bool.oneOf()
    openAs(opened, released),
    nondet taken = Bool.oneOf()
    selectAs(taken),
    nondet commit = Bool.oneOf()
    workAs(commit),
    nondet finishClean = Bool.oneOf()
    finishAs(finishClean),
    nondet closeState = Set("closed", "cleanup_failed", "retained").oneOf()
    nondet rootReleased = Bool.oneOf()
    closeAs(closeState, rootReleased),
    nondet written = Bool.oneOf()
    printAs(written),
  }

  val safe = and {
    finishes <= 1,
    closes <= 1,
    // Output follows the close and the folders.
    printed implies and {
      owner != "held",
      not(selected),
      owner == "retained" or folders == 0,
    },
    owner == "retained" implies folders == 2,
    phase == "done" and owner != "none" implies closes == 1,
    phase == "done" and unclean implies failed and status == 1,
    phase == "done" and published and unclean implies not(stdout),
    phase == "done" and not(published) implies failed and status == 1,
    status == 0 implies published and stdout and not(failed),
  }

  run committed_run = init
    .then(openAs(true, true)).then(selectAs(true)).then(workAs(true))
    .then(finishAs(true)).then(closeAs("closed", true)).then(printAs(true))
    .expect(safe and published and finishes == 1 and not(failed) and status == 0 and folders == 0)

  run unclean_close_run = init
    .then(openAs(true, true)).then(selectAs(true)).then(workAs(true))
    .then(finishAs(true)).then(closeAs("retained", true)).then(printAs(true))
    .expect(safe and published and failed and owner == "retained" and folders == 2 and status == 1 and not(stdout))

  run unclean_finish_run = init
    .then(openAs(true, true)).then(selectAs(true)).then(workAs(true))
    .then(finishAs(false)).then(closeAs("closed", true)).then(printAs(true))
    .expect(safe and published and failed and status == 1 and not(stdout))

  run refused_select_run = init
    .then(openAs(true, true)).then(selectAs(false)).then(closeAs("closed", true))
    .then(printAs(true))
    .expect(safe and finishes == 0 and closes == 1 and failed)

  run busy_open_run = init
    .then(openAs(false, true)).then(printAs(true))
    .expect(safe and closes == 0 and failed and folders == 0)

  run unclean_folders_run = init
    .then(openAs(true, true)).then(selectAs(true)).then(workAs(true))
    .then(finishAs(true)).then(closeAs("closed", false)).then(printAs(true))
    .expect(safe and published and unclean and status == 1 and not(stdout))
}
