// Invariant: a receipt identifies one exact replacement under a matching
// prior version, identity and generation. Publication requires a durable
// matching receipt. A spent intent cannot perform a second replacement.
module x_digest_local {
  type Input = { op: str, writer: int, fixture: str }
  type Intent = { phase: str, prior: int, oldCursor: int, generation: int }
  type State = {
    backend: str, generation: int, version: int, disk: int, lock: int,
    left: Intent, right: Intent, commits: int, swaps: int, receipt: int,
    published: int, status: str
  }
  pure val initialInput: Input = { op: "init", writer: 0, fixture: "" }
  pure val idle: Intent = { phase: "idle", prior: 0, oldCursor: 0, generation: 0 }
  pure val initial: State = {
    backend: "none", generation: 1, version: 0, disk: 0, lock: 0,
    left: idle, right: idle, commits: 0, swaps: 0, receipt: 0, published: 0, status: "none"
  }

  var input: Input
  var s: State
  var noStale: bool

  pure def intent(x: State, w: int): Intent = if (w == 1) x.left else x.right
  pure def setIntent(x: State, w: int, a: Intent): State =
    if (w == 1) { ...x, left: a } else { ...x, right: a }
  pure def cursor(w: int): int = if (w == 1) 42 else 43

  action init = all { input' = initialInput, s' = initial, noStale' = true }

  pure def prepared(x: State, i: Input): bool =
    x.lock == i.writer and intent(x, i.writer).phase == "staged" and i.fixture == "valid"

  pure def advance(x: State, i: Input, stale: bool): State = {
    val w = i.writer
    val a = intent(x, w)
    if (i.op == "backend" and x.backend == "none")
      { ...x, backend: i.fixture }
    else if (x.backend == "none") x
    else if (i.op == "owner_change") { ...x, generation: 2 }
    else if (w != 1 and w != 2) x
    else if (i.op == "preview" and a.phase == "idle") {
      if (i.fixture == "empty") { ...x, status: "empty" }
      else if (i.fixture == "denied" or i.fixture == "bad_output" or i.fixture == "corrupt" or i.fixture == "sidecar")
        { ...x, status: i.fixture }
      else setIntent({ ...x, status: "planned" }, w, { phase: "approved", prior: x.version, oldCursor: x.disk, generation: x.generation })
    } else if (i.op == "claim" and a.phase == "approved" and x.lock == 0) {
      if (i.fixture == "valid" and a.generation == x.generation and (stale or a.prior == x.version))
        setIntent({ ...x, lock: w, status: "claimed" }, w, { ...a, phase: "claimed" })
      else setIntent({ ...x, status: "denied" }, w, { ...a, phase: "spent" })
    } else if (i.op == "stage" and x.lock == w and a.phase == "claimed")
      setIntent({ ...x, status: "staged" }, w, { ...a, phase: "staged" })
    else if (i.op == "replace" and prepared(x, i)) {
      // The lock protects this compare and replacement. Recheck generation
      // here even if claim and stage both saw a valid approval.
      if ((stale or a.prior == x.version) and a.generation == x.generation)
        setIntent({ ...x, version: x.version + 1, disk: cursor(w), commits: x.commits + 1, swaps: x.swaps + 1,
          receipt: 0, published: 0, status: "uncertain" }, w, { ...a, phase: "replaced" })
      else setIntent({ ...x, lock: 0, status: "denied" }, w, { ...a, phase: "spent" })
    } else if (i.op == "cancel" and x.lock == w and Set("claimed", "staged").contains(a.phase))
      setIntent({ ...x, lock: 0, status: "cancelled" }, w, { ...a, phase: "spent" })
    else if (i.op == "cut" and x.lock == w and Set("claimed", "staged", "replaced").contains(a.phase)) {
      // Directory or transaction durability was unconfirmed at the cut.
      // The crash seam supplies the old or new physical image on reopen.
      val visible = if (i.fixture == "old_image" and a.phase == "replaced")
        { ...x, version: a.prior, disk: a.oldCursor, commits: a.prior }
      else x
      setIntent({ ...visible, status: "uncertain" }, w, { ...a, phase: "cut" })
    }
    else if (i.op == "sync" and x.lock == w and a.phase == "replaced") {
      if (i.fixture == "valid" and a.generation == x.generation)
        setIntent({ ...x, lock: 0, receipt: w, status: "complete" }, w, { ...a, phase: "spent" })
      else setIntent({ ...x, status: "uncertain" }, w, { ...a, phase: "cut" })
    } else if (i.op == "reopen" and x.lock == w and a.phase == "cut") {
      if (i.fixture != "matching" or a.generation != x.generation) { ...x, status: "uncertain" }
      else if (x.version == a.prior and x.disk == a.oldCursor)
        setIntent({ ...x, lock: 0, status: "no_effect" }, w, { ...a, phase: "spent" })
      else if (x.version == a.prior + 1 and x.disk == cursor(w))
        setIntent({ ...x, lock: 0, receipt: w, status: "complete" }, w, { ...a, phase: "spent" })
      else { ...x, status: "uncertain" }
    } else if (i.op == "publish" and i.fixture == "valid" and x.receipt == w and a.generation == x.generation)
      { ...x, published: w, status: "complete" }
    else x
  }

  action apply(i: Input, stale: bool): bool = {
    val updatedState = advance(s, i, stale)
    all {
      input' = i, s' = updatedState,
      noStale' = (updatedState.swaps > s.swaps implies
        (intent(s, i.writer).prior == s.version and intent(s, i.writer).generation == s.generation))
    }
  }

  action act(kind: str, w: int, fixture: str): bool =
    apply({ op: kind, writer: w, fixture: fixture }, false)
  action useBackend(name: str): bool = act("backend", 0, name)
  action preview(w: int): bool = act("preview", w, "valid")
  action claim(w: int): bool = act("claim", w, "valid")
  action stage(w: int): bool = act("stage", w, "valid")
  action replace(w: int): bool = act("replace", w, "valid")
  action sync(w: int): bool = act("sync", w, "valid")
  action resume(w: int): bool = act("reopen", w, "matching")
  action publish(w: int): bool = act("publish", w, "valid")

  action step = any {
    useBackend("file"), useBackend("kv"), act("owner_change", 0, ""),
    {
      nondet w = Set(1, 2).oneOf()
      any {
        preview(w), act("preview", w, "empty"), act("preview", w, "denied"),
        act("preview", w, "bad_output"), act("preview", w, "corrupt"), act("preview", w, "sidecar"),
        claim(w), act("claim", w, "wrong_approval"), stage(w), replace(w),
        act("cancel", w, ""), act("cut", w, ""), act("cut", w, "old_image"), act("sync", w, "failure"),
        sync(w), resume(w), act("reopen", w, "foreign"), publish(w)
      }
    }
  }

  val safe = all {
    noStale, s.version == s.commits, s.commits <= s.swaps, s.swaps <= 2,
    (s.disk == 0) == (s.commits == 0),
    s.published != 0 implies s.published == s.receipt,
    s.receipt != 0 implies (s.disk == cursor(s.receipt) and intent(s, s.receipt).phase == "spent"),
    s.lock != 0 implies Set("claimed", "staged", "replaced", "cut").contains(intent(s, s.lock).phase)
  }

  // Fix both approvals at the same prior in the mutation search.
  action staleStep = any {
    useBackend("file"),
    all { s.version == 0, any { preview(1), preview(2) } },
    claim(1), stage(1), replace(1), sync(1), stage(2),
    apply({ op: "claim", writer: 2, fixture: "valid" }, true),
    apply({ op: "replace", writer: 2, fixture: "valid" }, true)
  }
  val no_stale_overwrite = noStale

  run empty_cursor_run = init.then(useBackend("file")).then(act("preview", 1, "empty"))
    .then(claim(1)).expect(safe and s.disk == 0 and s.status == "empty")
  run rejected_output_run = init.then(useBackend("kv")).then(act("preview", 1, "bad_output"))
    .then(claim(1)).expect(safe and s.disk == 0 and s.status == "bad_output")
  run corrupt_state_run = init.then(useBackend("file")).then(act("preview", 1, "corrupt"))
    .then(claim(1)).expect(safe and s.disk == 0 and s.status == "corrupt")
  run foreign_sidecar_run = init.then(useBackend("kv")).then(act("preview", 1, "sidecar"))
    .then(claim(1)).expect(safe and s.disk == 0 and s.status == "sidecar")
  run wrong_action_right_run = init.then(useBackend("kv")).then(act("preview", 1, "denied"))
    .then(claim(1)).expect(safe and s.disk == 0 and s.status == "denied")
  run wrong_approval_run = init.then(useBackend("file")).then(preview(1))
    .then(act("claim", 1, "wrong_approval")).then(stage(1)).then(replace(1))
    .expect(safe and s.disk == 0 and s.status == "denied")
  run file_race_run = init.then(useBackend("file")).then(preview(1)).then(preview(2))
    .then(claim(1)).then(claim(2)).then(stage(1)).then(replace(1)).then(sync(1))
    .then(publish(1)).then(claim(2)).then(stage(2)).then(replace(2))
    .expect(safe and s.disk == 42 and s.commits == 1 and s.published == 1 and s.status == "denied")
  run kv_race_run = init.then(useBackend("kv")).then(preview(2)).then(preview(1))
    .then(claim(2)).then(stage(2)).then(replace(2)).then(sync(2)).then(publish(2))
    .then(claim(1)).expect(safe and s.disk == 43 and s.commits == 1 and s.published == 2)
  run cancellation_run = init.then(useBackend("file")).then(preview(1)).then(claim(1))
    .then(stage(1)).then(act("cancel", 1, "")).then(replace(1)).then(claim(1))
    .expect(safe and s.disk == 0 and s.status == "cancelled")
  run owner_change_run = init.then(useBackend("kv")).then(preview(1)).then(claim(1))
    .then(stage(1)).then(act("owner_change", 0, "")).then(replace(1))
    .expect(safe and s.disk == 0 and s.status == "denied")
  run before_replace_run = init.then(useBackend("file")).then(preview(1)).then(claim(1))
    .then(stage(1)).then(act("cut", 1, "")).then(resume(1)).then(claim(1))
    .expect(safe and s.disk == 0 and s.status == "no_effect" and s.published == 0)
  run after_replace_run = init.then(useBackend("file")).then(preview(1)).then(claim(1))
    .then(stage(1)).then(replace(1)).then(act("cut", 1, "")).then(publish(1))
    .expect(safe and s.disk == 42 and s.published == 0 and s.status == "uncertain")
    .then(resume(1)).then(publish(1)).then(claim(1))
    .expect(safe and s.commits == 1 and s.published == 1)
  run old_image_after_replace_run = init.then(useBackend("file")).then(preview(1)).then(claim(1))
    .then(stage(1)).then(replace(1)).then(act("cut", 1, "old_image")).then(resume(1))
    .then(publish(1)).then(claim(1))
    .expect(safe and s.swaps == 1 and s.disk == 0 and s.status == "no_effect" and s.published == 0)
  run failed_sync_run = init.then(useBackend("kv")).then(preview(2)).then(claim(2))
    .then(stage(2)).then(replace(2)).then(act("sync", 2, "failure")).then(publish(2))
    .then(act("reopen", 2, "foreign")).expect(safe and s.status == "uncertain" and s.published == 0)
    .then(resume(2)).then(publish(2)).expect(safe and s.published == 2 and s.commits == 1)
  run lost_publication_run = init.then(useBackend("kv")).then(preview(1)).then(claim(1))
    .then(stage(1)).then(replace(1)).then(sync(1)).then(resume(1))
    .expect(safe and s.receipt == 1 and s.published == 0 and s.commits == 1)
}
