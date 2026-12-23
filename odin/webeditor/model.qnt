// Guarded edits and owned jobs of the local workflow editor. Context 0 holds a
// write grant, context 1 does not. Expected outcomes are stated here without
// reference to production. tests/web_editor/replay feeds only `inp` to the
// public decisions of odin/webeditor and compares every field of `s`.
module editor {
  type Job = { state: str, live: bool, steps: List[str], outcomes: List[str] }

  type Context = { present: bool, counter: int, choice: int, owner: bool, jobs: List[Job] }

  type State = { ctxs: List[Context], status: str, shown: str }

  type Input = {
    op: str,
    ctx: int,
    profile: str,
    revision: int,
    asset: int,
    change: int,
    job: int,
    step: int,
    ok: bool,
    last: bool,
    from: int,
    stage: str,
  }

  var s: State
  var prior: State
  var inp: Input

  pure val CAPACITY = 2
  pure val noInput: Input = {
    op: "init", ctx: 0, profile: "main", revision: 0, asset: 0, change: -1, job: 0,
    step: 0, ok: true, last: false, from: 0, stage: "durable",
  }
  pure val empty: Context = { present: false, counter: 0, choice: 0, owner: true, jobs: [] }
  pure val start: State = { ctxs: [empty, empty], status: "ok", shown: "" }

  pure def writable(ctx: int): bool = ctx == 0
  pure def over(job: Job): bool =
    job.state == "succeeded" or job.state == "failed" or job.state == "cancelled"

  // Profile first, then owner, then write right.
  pure def admit(c: Context, input: Input, writes: bool): str =
    if (input.profile != "main") "conflict"
    else if (not(c.owner)) "unavailable"
    else if (writes and not(writable(input.ctx))) "write_denied"
    else "ok"

  action record(input: Input, context: Context, status: str, shown: str): bool = all {
    inp' = input,
    prior' = s,
    s' = { ctxs: s.ctxs.replaceAt(input.ctx, context), status: status, shown: shown },
  }

  action init: bool = all {
    s' = start,
    prior' = start,
    inp' = noInput,
  }

  action createCopy(ctx: int, profile: str, revision: int, stage: str): bool = {
    val input = noInput.with("op", "create").with("ctx", ctx).with("profile", profile)
      .with("revision", revision).with("stage", stage)
    val c = s.ctxs[ctx]
    val gate = admit(c, input, true)
    val status =
      if (gate != "ok") gate
      else if (revision != 0) "conflict"
      else if (c.present) "conflict"
      else if (stage == "staging") "unavailable"
      else if (stage == "unsynced") "publication_uncertain"
      else "ok"
    val after = if (status == "ok" or status == "publication_uncertain") c.with("present", true) else c
    record(input, after, status, "")
  }

  // revision is the counter the client read, asset the choice it read.
  // change -1 reads, 0 and 1 choose, 2 restores.
  action changeSetting(ctx: int, profile: str, revision: int, asset: int, change: int, stage: str): bool = {
    val input = noInput.with("op", "change").with("ctx", ctx).with("profile", profile)
      .with("revision", revision).with("asset", asset).with("change", change).with("stage", stage)
    val c = s.ctxs[ctx]
    val gate = admit(c, input, change >= 0)
    val target = if (change == 2) 0 else if (change < 0) c.choice else change
    val status =
      if (gate != "ok") gate
      else if (not(c.present)) "not_found"
      else if (revision != c.counter or asset != c.choice) "conflict"
      else if (change >= 0 and target == c.choice) "invalid_request"
      else if (change >= 0 and stage == "staging") "unavailable"
      else if (change >= 0 and stage == "unsynced") "publication_uncertain"
      else "ok"
    val published = change >= 0 and (status == "ok" or status == "publication_uncertain")
    val after = if (published) c.with("choice", target).with("counter", c.counter + 1) else c
    record(input, after, status, "")
  }

  action startLaunch(ctx: int, profile: str, revision: int): bool = {
    val input = noInput.with("op", "launch").with("ctx", ctx).with("profile", profile).with("revision", revision)
    val c = s.ctxs[ctx]
    val gate = admit(c, input, true)
    val status =
      if (gate != "ok") gate
      else if (not(c.present)) "not_found"
      else if (revision != c.counter) "conflict"
      else if (c.jobs.length() >= CAPACITY) "unavailable"
      else "accepted"
    val job = { state: "accepted", live: false, steps: [], outcomes: [] }
    val after = if (status == "accepted") c.with("jobs", c.jobs.append(job)) else c
    record(input, after, status, "")
  }

  action issueStep(ctx: int, job: int, which: int): bool = all {
    job < s.ctxs[ctx].jobs.length(),
    s.ctxs[ctx].jobs[job].steps.length() < 3,
    {
      val input = noInput.with("op", "issue").with("ctx", ctx).with("job", job).with("step", which)
      val c = s.ctxs[ctx]
      val j = c.jobs[job]
      val allowed = not(over(j)) and not(j.live)
      val started = j.with("state", "running").with("live", true)
        .with("steps", j.steps.append(if (which == 0) "s0" else "s1"))
        .with("outcomes", j.outcomes.append("pending"))
      val after = if (allowed) c.with("jobs", c.jobs.replaceAt(job, started)) else c
      record(input, after, if (allowed) "ok" else "conflict", "")
    },
  }

  // serial is the issued execution count carried by the ticket. from is the
  // context whose process generation the ticket claims.
  action settleStep(ctx: int, from: int, job: int, serial: int, ok: bool, last: bool): bool = all {
    job < s.ctxs[ctx].jobs.length(),
    {
      val input = noInput.with("op", "settle").with("ctx", ctx).with("from", from).with("job", job)
        .with("step", serial).with("ok", ok).with("last", last)
      val c = s.ctxs[ctx]
      val j = c.jobs[job]
      val allowed = from == ctx and j.state == "running" and j.live and serial == j.steps.length()
      val done = if (not(allowed)) j else
        j.with("live", false)
          .with("state", if (not(ok)) "failed" else if (last) "succeeded" else "running")
          .with("outcomes", j.outcomes.replaceAt(j.outcomes.length() - 1, if (ok) "succeeded" else "failed"))
      record(input, c.with("jobs", c.jobs.replaceAt(job, done)), if (allowed) "ok" else "conflict", "")
    },
  }

  action cancelJob(ctx: int, from: int, job: int): bool = all {
    job < s.ctxs[ctx].jobs.length(),
    {
      val input = noInput.with("op", "cancel").with("ctx", ctx).with("from", from).with("job", job)
      val c = s.ctxs[ctx]
      val j = c.jobs[job]
      val allowed = from == ctx and not(over(j))
      val outcomes =
        if (j.live) j.outcomes.replaceAt(j.outcomes.length() - 1, "cancelled") else j.outcomes
      val stopped = if (not(allowed)) j else
        j.with("state", "cancelled").with("live", false).with("outcomes", outcomes)
      record(input, c.with("jobs", c.jobs.replaceAt(job, stopped)), if (allowed) "ok" else "conflict", "")
    },
  }

  // A viewer in ctx asks for the job that context `from` owns.
  action readStatus(ctx: int, from: int, job: int, profile: str): bool = all {
    job < s.ctxs[from].jobs.length(),
    {
      val input = noInput.with("op", "status").with("ctx", ctx).with("from", from).with("job", job)
        .with("profile", profile)
      val c = s.ctxs[ctx]
      val gate = admit(c, input, false)
      val status = if (gate != "ok") gate else if (from != ctx) "not_found" else "ok"
      record(input, c, status, if (status == "ok") s.ctxs[from].jobs[job].state else "")
    },
  }

  // position is the index of the execution asked for.
  action readStep(ctx: int, job: int, position: int): bool = all {
    job < s.ctxs[ctx].jobs.length(),
    {
      val input = noInput.with("op", "step").with("ctx", ctx).with("job", job).with("step", position)
      val c = s.ctxs[ctx]
      val gate = admit(c, input, false)
      val status =
        if (gate != "ok") gate else if (position >= c.jobs[job].steps.length()) "not_found" else "ok"
      record(input, c, status, if (status == "ok") c.jobs[job].steps[position] else "")
    },
  }

  action setOwner(ctx: int, ok: bool): bool = {
    val input = noInput.with("op", "owner").with("ctx", ctx).with("ok", ok)
    record(input, s.ctxs[ctx].with("owner", ok), "ok", "")
  }

  action step: bool = {
    nondet ctx = oneOf(Set(0, 1))
    nondet from = oneOf(Set(0, 1))
    nondet job = oneOf(Set(0, 1))
    nondet index = oneOf(Set(0, 1, 2, 3))
    nondet revision = oneOf(Set(0, 1, 2, s.ctxs[ctx].counter))
    nondet asset = oneOf(Set(0, 1))
    nondet change = oneOf(Set(-1, 0, 1, 2))
    nondet profile = oneOf(Set("main", "main", "main", "other"))
    nondet stage = oneOf(Set("durable", "durable", "staging", "unsynced"))
    nondet ok = oneOf(Set(true, true, false))
    nondet last = oneOf(Set(true, false))
    any {
      createCopy(ctx, profile, revision, stage),
      changeSetting(ctx, profile, revision, asset, change, stage),
      startLaunch(ctx, profile, revision),
      issueStep(ctx, job, asset),
      settleStep(ctx, from, job, index, ok, last),
      cancelJob(ctx, from, job),
      readStatus(ctx, from, job, profile),
      readStep(ctx, job, index),
      setOwner(ctx, ok),
    }
  }

  val refused = s.status != "ok" and s.status != "accepted" and s.status != "publication_uncertain"

  // Refusals have no effect, the unwritable context never changes its copy or
  // jobs, capacity holds, terminal jobs are frozen and only owners see state.
  val safe = and {
    refused implies s.ctxs == prior.ctxs,
    not(s.ctxs[1].present),
    s.ctxs[1].jobs.length() == 0,
    s.ctxs[0].counter >= 0,
    Set(0, 1).forall(i => s.ctxs[i].jobs.length() <= CAPACITY),
    Set(0, 1).forall(i => prior.ctxs[i].jobs.indices().forall(k =>
      over(prior.ctxs[i].jobs[k]) implies s.ctxs[i].jobs[k] == prior.ctxs[i].jobs[k])),
    (inp.op == "status" and inp.from != inp.ctx) implies s.shown == "",
  }

  run create_run = init.then(createCopy(0, "main", 0, "durable")).then(createCopy(0, "main", 0, "durable"))

  run change_run = init.then(createCopy(0, "main", 0, "durable"))
    .then(changeSetting(0, "main", 0, 0, -1, "durable"))
    .then(changeSetting(0, "main", 0, 0, 1, "durable"))
    .then(changeSetting(0, "main", 1, 1, 1, "durable"))
    .then(changeSetting(0, "main", 1, 1, 2, "durable"))

  run stale_run = init.then(createCopy(0, "main", 1, "durable"))
    .then(createCopy(0, "main", 0, "durable"))
    .then(changeSetting(0, "main", 0, 0, 1, "durable"))
    .then(changeSetting(0, "main", 0, 1, 2, "durable"))
    .then(startLaunch(0, "main", 0))

  run staleAsset_run = init.then(createCopy(0, "main", 0, "durable"))
    .then(changeSetting(0, "main", 0, 1, 1, "durable"))

  run profile_run = init.then(createCopy(0, "other", 0, "durable"))
    .then(createCopy(0, "main", 0, "durable"))
    .then(changeSetting(0, "other", 0, 0, 1, "durable"))

  run denied_run = init.then(createCopy(1, "main", 0, "durable"))
    .then(startLaunch(1, "main", 0))
    .then(changeSetting(1, "main", 0, 0, -1, "durable"))

  run interrupt_run = init.then(createCopy(0, "main", 0, "staging"))
    .then(createCopy(0, "main", 0, "unsynced"))
    .then(changeSetting(0, "main", 0, 0, 1, "staging"))
    .then(changeSetting(0, "main", 0, 0, 1, "unsynced"))
    .then(changeSetting(0, "main", 1, 1, -1, "durable"))

  run capacity_run = init.then(createCopy(0, "main", 0, "durable"))
    .then(startLaunch(0, "main", 0))
    .then(startLaunch(0, "main", 0))
    .then(startLaunch(0, "main", 0))

  run evidence_run = init.then(createCopy(0, "main", 0, "durable"))
    .then(startLaunch(0, "main", 0))
    .then(issueStep(0, 0, 0))
    .then(issueStep(0, 0, 1))
    .then(settleStep(0, 0, 0, 1, true, false))
    .then(issueStep(0, 0, 1))
    .then(settleStep(0, 0, 0, 2, true, true))
    .then(readStatus(0, 0, 0, "main"))
    .then(readStep(0, 0, 1))
    .then(readStep(0, 0, 3))

  run failure_run = init.then(createCopy(0, "main", 0, "durable"))
    .then(startLaunch(0, "main", 0))
    .then(issueStep(0, 0, 0))
    .then(settleStep(0, 0, 0, 1, false, false))
    .then(issueStep(0, 0, 1))

  run cancel_run = init.then(createCopy(0, "main", 0, "durable"))
    .then(startLaunch(0, "main", 0))
    .then(startLaunch(0, "main", 0))
    .then(issueStep(0, 0, 0))
    .then(issueStep(0, 1, 1))
    .then(cancelJob(0, 1, 1))
    .then(cancelJob(0, 0, 1))
    .then(settleStep(0, 0, 1, 1, true, true))
    .then(settleStep(0, 1, 0, 1, true, true))
    .then(settleStep(0, 0, 0, 1, true, true))
    .then(cancelJob(0, 0, 0))

  run isolation_run = init.then(createCopy(0, "main", 0, "durable"))
    .then(startLaunch(0, "main", 0))
    .then(readStatus(1, 0, 0, "main"))
    .then(readStatus(0, 0, 0, "other"))

  run owner_run = init.then(createCopy(0, "main", 0, "durable"))
    .then(startLaunch(0, "main", 0))
    .then(setOwner(0, false))
    .then(changeSetting(0, "main", 0, 0, 1, "durable"))
    .then(readStatus(0, 0, 0, "main"))
    .then(setOwner(0, true))
    .then(readStatus(0, 0, 0, "main"))
}
