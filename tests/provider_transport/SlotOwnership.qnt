// Ownership of the one trust slot, written apart from the Odin decisions
// (docs/migration/noko-integrated-admission-repairs.md, Repair 3). Each action
// is one critical section of the slot mutex. obs records the decision that the
// step took, so the witnesses replay through the production procedures.
module SlotOwnership {
  // Both stay false. The gate turns each on in a private copy and requires
  // the invariant to fail.
  pure val UNLOCKED_PID_COPY = false
  pure val RELEASE_ON_ABORT = false

  type Obs = {
    kind: str, pid: bool, reap: str, expired: bool,
    idle: bool, require: bool, retained: bool, done: bool,
    live: bool, jobRetained: bool, poisoned: bool, latched: bool, out: str
  }

  pure val NONE: Obs = {
    kind: "none", pid: false, reap: "none", expired: false,
    idle: false, require: false, retained: false, done: false,
    live: false, jobRetained: false, poisoned: false, latched: false, out: "none"
  }

  var busy: bool
  var live: bool
  var retained: bool
  var poisoned: bool
  var violation: bool // latched, never cleared
  var jobRetained: bool
  var job: str // idle, running or finished
  var aborted: bool
  var copied: bool // the stale PID copy, only with UNLOCKED_PID_COPY
  var stolen: bool // a supervisor claimed a job its owner had not given up
  var lostChild: bool
  var reaps: int
  var joins: int
  var detected: bool // a stop was detected, latched
  var detectWrites: int
  var obs: Obs

  action init = all {
    busy' = true, live' = true, retained' = false, poisoned' = false, violation' = false,
    jobRetained' = false, job' = "running", aborted' = false, copied' = false,
    stolen' = false, lostChild' = false, reaps' = 0, joins' = 0, obs' = NONE,
    detected' = false, detectWrites' = 0,
  }

  // The owner or the worker detects a stop. Only the first one writes.
  action drain_detect = {
    val out = if (detected) "Keep" else "Latch"
    all {
      detected' = true,
      detectWrites' = if (out == "Latch") detectWrites + 1 else detectWrites,
      obs' = { ...NONE, kind: "detect", latched: detected, out: out },
      violation' = violation, busy' = busy, live' = live, retained' = retained, poisoned' = poisoned,
      jobRetained' = jobRetained, job' = job, aborted' = aborted, copied' = copied,
      lostChild' = lostChild, reaps' = reaps, joins' = joins, stolen' = stolen,
    }
  }

  pure def drainOut(pid: bool, reap: str, expired: bool): str =
    if (not(pid)) "Idle"
    else if (reap == "Reaped") "Reaped"
    else if (reap == "Lost") "Poison"
    else if (expired) "Retain"
    else "Wait"

  // One locked drain, only after detection. seen is the PID the drainer
  // believes it owns.
  action drainWith(seen: bool, answer: str, expired: bool): bool = {
    val reap = if (live) answer else "Lost"
    val out = drainOut(seen, reap, expired)
    all {
      detected,
      seen implies (out != "Wait"),
      live' = if (seen and out != "Wait") false else live,
      retained' = (retained or out == "Retain"),
      poisoned' = (poisoned or out == "Poison"),
      violation' = (violation or out == "Retain" or out == "Poison"),
      reaps' = if (out == "Reaped") reaps + 1 else reaps,
      lostChild' = (lostChild or (live and out == "Poison")),
      obs' = { ...NONE, kind: "drain", pid: seen, reap: if (seen) reap else "none",
               expired: expired, out: out },
      busy' = busy, jobRetained' = jobRetained, job' = job, joins' = joins,
      stolen' = stolen, detected' = detected, detectWrites' = detectWrites,
    }
  }

  action drain_reaped = all { drainWith(live, "Reaped", false), aborted' = true, copied' = copied }
  action drain_lost = all { live, drainWith(live, "Lost", false), aborted' = true, copied' = copied }
  action drain_retained = all { live, drainWith(live, "Live", true), aborted' = true, copied' = copied }

  // The supervisor's wait on a retained PID. It never expires one.
  action superviseReap(answer: str): bool = {
    val out = drainOut(retained, answer, false)
    all {
      busy, retained, not(poisoned),
      retained' = (out == "Wait"),
      poisoned' = (poisoned or out == "Poison"),
      violation' = (violation or out == "Poison"),
      reaps' = if (out == "Reaped") reaps + 1 else reaps,
      lostChild' = (lostChild or out == "Poison"),
      obs' = { ...NONE, kind: "drain", pid: retained, reap: answer, expired: false, out: out },
      busy' = busy, live' = live, jobRetained' = jobRetained, job' = job, joins' = joins,
      aborted' = aborted, copied' = copied, stolen' = stolen,
      detected' = detected, detectWrites' = detectWrites,
    }
  }

  action supervise_reap_live = superviseReap("Live")
  action supervise_reap_reaped = superviseReap("Reaped")
  action supervise_reap_lost = superviseReap("Lost")

  // The defective drainer copies the PID, unlocks, and waits it later.
  action copy_pid = all {
    UNLOCKED_PID_COPY, live, not(copied), copied' = true,
    violation' = violation, busy' = busy, live' = live, retained' = retained, poisoned' = poisoned,
    jobRetained' = jobRetained, job' = job, aborted' = aborted, lostChild' = lostChild,
    reaps' = reaps, joins' = joins, stolen' = stolen, obs' = NONE,
    detected' = detected, detectWrites' = detectWrites,
  }
  action drain_copied = all { copied, drainWith(true, "Reaped", false), copied' = false, aborted' = true }

  action finish_worker = all {
    job == "running", not(live), job' = "finished",
    violation' = violation, busy' = busy, live' = live, retained' = retained, poisoned' = poisoned,
    jobRetained' = jobRetained, aborted' = aborted, copied' = copied, lostChild' = lostChild,
    reaps' = reaps, joins' = joins, stolen' = stolen, obs' = NONE,
    detected' = detected, detectWrites' = detectWrites,
  }

  pure def claimOut(idle: bool, bySupervisor: bool, kept: bool, done: bool): str =
    if (idle) "Idle"
    else if (bySupervisor and not(kept)) "Refuse"
    else if (done) "Claim"
    else "Refuse"

  // A release resets the job only on a claim.
  action claim(bySupervisor: bool, kept: bool): bool = {
    val out = claimOut(job == "idle", bySupervisor, kept, job == "finished")
    all {
      job' = if (out == "Claim") "idle" else job,
      joins' = if (out == "Claim") joins + 1 else joins,
      jobRetained' = if (out == "Claim") false else jobRetained,
      stolen' = (stolen or (out == "Claim" and bySupervisor and not(jobRetained))),
      obs' = { ...NONE, kind: "claim", idle: job == "idle", require: bySupervisor, retained: kept,
               done: job == "finished", out: out },
      violation' = violation, busy' = busy, live' = live, retained' = retained, poisoned' = poisoned,
      aborted' = aborted, copied' = copied, lostChild' = lostChild, reaps' = reaps,
      detected' = detected, detectWrites' = detectWrites,
    }
  }

  action owner_release = all { not(jobRetained), claim(false, jobRetained) }
  action supervise_release = claim(true, jobRetained or (RELEASE_ON_ABORT and aborted))
  // The owner that was about to join anyway, after a supervisor took the job
  // on abort alone. It joins the thread it still holds.
  action owner_late_join = all {
    RELEASE_ON_ABORT, stolen, job == "idle", joins' = joins + 1, stolen' = false,
    violation' = violation, busy' = busy, live' = live, retained' = retained, poisoned' = poisoned,
    jobRetained' = jobRetained, job' = job, aborted' = aborted, copied' = copied,
    lostChild' = lostChild, reaps' = reaps, obs' = NONE,
    detected' = detected, detectWrites' = detectWrites,
  }

  action owner_miss = all {
    job != "idle", not(jobRetained), jobRetained' = true, aborted' = true, violation' = true,
    busy' = busy, live' = live, retained' = retained, poisoned' = poisoned,
    job' = job, copied' = copied, lostChild' = lostChild, reaps' = reaps, joins' = joins,
    stolen' = stolen, obs' = NONE, detected' = detected, detectWrites' = detectWrites,
  }

  pure def freeOut(kept: bool, child: bool, jobKept: bool, bad: bool, idle: bool): str =
    if (not(kept) and not(child) and not(jobKept) and not(bad) and idle) "Free" else "Held"

  action try_free = {
    val out = freeOut(retained, live, jobRetained, poisoned, job == "idle")
    all {
      busy,
      busy' = (out != "Free"),
      obs' = { ...NONE, kind: "free", retained: retained, live: live, jobRetained: jobRetained,
               poisoned: poisoned, idle: job == "idle", out: out },
      violation' = violation, live' = live, retained' = retained, poisoned' = poisoned, jobRetained' = jobRetained,
      job' = job, aborted' = aborted, copied' = copied, lostChild' = lostChild,
      reaps' = reaps, joins' = joins, stolen' = stolen,
      detected' = detected, detectWrites' = detectWrites,
    }
  }

  action step = any {
    drain_detect, drain_reaped, drain_lost, drain_retained, copy_pid, drain_copied, finish_worker,
    owner_release, supervise_release, owner_late_join, owner_miss, try_free,
    supervise_reap_live, supervise_reap_reaped, supervise_reap_lost,
  }

  val safe = and {
    reaps <= 1,
    joins <= 1,
    detectWrites <= 1,
    (reaps > 0 or retained) implies detected,
    poisoned implies lostChild,
    retained implies violation,
    jobRetained implies violation,
    poisoned implies violation,
    not(busy) implies and {
      not(live), not(retained), not(jobRetained), not(poisoned), job == "idle",
    },
  }

  // Owner abort and guard expiry both detect and drain. The second keeps the
  // detection and sees no child.
  run dual_drain_run = init.then(drain_detect).then(drain_reaped).then(drain_detect)
    .then(drain_reaped).then(finish_worker).then(owner_release).then(try_free)
  // A supervisor during an active drain takes nothing.
  run active_supervise_run = init.then(supervise_release).then(drain_detect).then(drain_reaped)
    .then(finish_worker).then(supervise_release).then(owner_release).then(try_free)
  // The owner misses its bound and the supervisor recovers the job.
  run teardown_miss_run = init.then(drain_detect).then(drain_reaped).then(owner_release)
    .then(owner_miss).then(try_free).then(supervise_release).then(finish_worker)
    .then(supervise_release).then(try_free)
  // A genuine loss poisons and the slot never frees.
  run echild_run = init.then(drain_detect).then(drain_lost).then(finish_worker)
    .then(owner_release).then(try_free)
  // A missed drain bound retains the PID until the supervisor reaps it.
  run retained_pid_reap_run = init.then(drain_detect).then(drain_retained).then(try_free)
    .then(supervise_reap_live).then(supervise_reap_reaped).then(finish_worker)
    .then(owner_release).then(try_free)
  // The owner misses its bound, the retained PID is then lost, and the worker
  // finishes late: one supervisor claim releases the job and the slot stays held.
  run lost_job_claim_run = init.then(drain_detect).then(drain_retained).then(owner_miss)
    .then(supervise_reap_lost).then(supervise_release).then(finish_worker)
    .then(supervise_release).then(supervise_release).then(try_free)
  // A retained PID that is lost poisons the slot.
  run retained_pid_lost_run = init.then(drain_detect).then(drain_retained).then(supervise_reap_lost)
    .then(finish_worker).then(owner_release).then(try_free)
}
