// One mesh task, its drone row and a server that can be killed between any two
// steps (docs/migration/noko-research-mesh.md, sections 6 and 10). Every change
// of `phase` carries the event that odin/meshserve.run_step must accept;
// `refused` carries one it must refuse. `mine` is the claim of the running
// server: the pass is single threaded, so it never reconciles between its own
// claim and the drone row.
module meshrun {
  type Step = { op: str, ev: str }

  var inp: Step
  var phase: str
  // "absent" until the row is written, then "live", then "settled". Never back.
  var drone: str
  var mine: bool
  var up: bool
  // The server saw a stop signal: it claims and hands over nothing more.
  var stopping: bool
  var launches: int
  var results: int
  // The first terminal cause and the latest one.
  var ended: str
  var cause: str
  var lastRefused: str

  pure val Events: Set[str] = Set("claim", "cancel", "notLaunched", "settle")

  pure def accepts(p: str, e: str): bool =
    (p == "pending" and (e == "claim" or e == "cancel")) or
    ((p == "running" or p == "cancelling") and (e == "cancel" or e == "notLaunched" or e == "settle"))

  action init = all {
    inp' = { op: "init", ev: "" },
    phase' = "none",
    drone' = "absent",
    mine' = false,
    up' = true,
    stopping' = false,
    launches' = 0,
    results' = 0,
    ended' = "",
    cause' = "",
    lastRefused' = "",
  }

  action keepRecords: bool = all {
    launches' = launches, results' = results, ended' = ended, cause' = cause, lastRefused' = lastRefused,
  }

  action admit = all {
    stopping' = stopping,
    up, phase == "none",
    inp' = { op: "admit", ev: "" },
    phase' = "pending",
    drone' = drone, mine' = mine, up' = up,
    keepRecords,
  }

  action claim = all {
    stopping' = stopping,
    up, not(stopping), phase == "pending",
    inp' = { op: "event", ev: "claim" },
    phase' = "running",
    mine' = true,
    drone' = drone, up' = up,
    keepRecords,
  }

  // The handoff: the server looks at the stop signal a last time and gives the
  // claimed task to the runner, which writes the drone row first.
  action handOff = all {
    stopping' = stopping,
    up, not(stopping), mine, phase == "running", drone == "absent",
    inp' = { op: "handoff", ev: "" },
    drone' = "live",
    phase' = phase, mine' = mine, up' = up,
    keepRecords,
  }

  // Completes work already handed off, so a later signal does not undo it.
  action launch = all {
    stopping' = stopping,
    up, mine, drone == "live", launches == 0,
    inp' = { op: "launch", ev: "" },
    launches' = launches + 1,
    phase' = phase, drone' = drone, mine' = mine, up' = up,
    results' = results, ended' = ended, cause' = cause, lastRefused' = lastRefused,
  }

  action finishDrone = all {
    stopping' = stopping,
    up, mine, drone == "live", launches == 1,
    inp' = { op: "finish", ev: "" },
    drone' = "settled",
    phase' = phase, mine' = mine, up' = up,
    keepRecords,
  }

  action cancelTask = all {
    stopping' = stopping,
    up, phase == "pending" or phase == "running" or phase == "cancelling",
    inp' = { op: "event", ev: "cancel" },
    phase' = if (phase == "pending") "terminal" else "cancelling",
    ended' = if (phase == "pending" and ended == "") "cancelled" else ended,
    cause' = if (phase == "pending") "cancelled" else cause,
    drone' = drone, mine' = mine, up' = up, launches' = launches, results' = results, lastRefused' = lastRefused,
  }

  action endTask(ev: str, why: str): bool = all {
    stopping' = stopping,
    inp' = { op: "event", ev: ev },
    phase' = "terminal",
    results' = results + 1,
    ended' = if (ended == "") why else ended,
    cause' = why,
    mine' = false,
    up' = up, launches' = launches, lastRefused' = lastRefused,
  }

  // The drone row decides what the task becomes.
  action reconcile = all {
    up, phase == "running" or phase == "cancelling",
    any {
      // Proven never launched: the row precedes the launch.
      all {
        drone == "absent", not(mine),
        if (phase == "running") all {
          inp' = { op: "event", ev: "notLaunched" },
          phase' = "pending",
          mine' = false, up' = up, drone' = drone, stopping' = stopping,
          keepRecords,
        } else all {
          drone' = drone,
          endTask("notLaunched", "cancelled"),
        },
      },
      // A drone whose server is gone is observed as lost, then the task ends.
      all {
        drone == "live", not(mine),
        drone' = "settled",
        endTask("settle", "unknown"),
      },
      all {
        drone == "live", mine,
        inp' = { op: "look", ev: "" },
        phase' = phase, drone' = drone, mine' = mine, up' = up, stopping' = stopping,
        keepRecords,
      },
      all {
        drone == "settled",
        drone' = drone,
        endTask("settle", if (phase == "cancelling") "cancelled" else "completed"),
      },
    },
  }

  action kill = all {
    stopping' = stopping,
    up,
    inp' = { op: "kill", ev: "" },
    up' = false, mine' = false,
    phase' = phase, drone' = drone,
    keepRecords,
  }

  action restart = all {
    stopping' = false,
    not(up),
    inp' = { op: "restart", ev: "" },
    up' = true,
    phase' = phase, drone' = drone, mine' = mine,
    keepRecords,
  }

  action refused(ev: str): bool = all {
    stopping' = stopping,
    phase != "none",
    not(accepts(phase, ev)),
    inp' = { op: "refused", ev: ev },
    lastRefused' = ev,
    phase' = phase, drone' = drone, mine' = mine, up' = up, launches' = launches, results' = results,
    ended' = ended, cause' = cause,
  }

  action signalStop = all {
    up, not(stopping),
    inp' = { op: "stop", ev: "" },
    stopping' = true,
    phase' = phase, drone' = drone, mine' = mine, up' = up,
    keepRecords,
  }

  // A pending task that a stopping server must not claim.
  action held = all {
    up, stopping, phase == "pending",
    inp' = { op: "held", ev: "" },
    stopping' = stopping,
    phase' = phase, drone' = drone, mine' = mine, up' = up,
    keepRecords,
  }

  // The signal overtook the start: the claim is given back or, when it was
  // cancelled meanwhile, ended.
  action releaseClaim = all {
    up, stopping, mine, drone == "absent", phase == "running" or phase == "cancelling",
    if (phase == "running") all {
      inp' = { op: "event", ev: "notLaunched" },
      phase' = "pending",
      mine' = false, up' = up, drone' = drone, stopping' = stopping,
      keepRecords,
    } else all {
      drone' = drone,
      endTask("notLaunched", "cancelled"),
    },
  }

  action step = any {
    admit, claim, handOff, launch, finishDrone, cancelTask, reconcile, kill, restart,
    signalStop, held, releaseClaim,
    { nondet e = Events.oneOf() refused(e) },
  }

  val atMostOneLaunch = launches <= 1
  val rowBeforeLaunch = launches == 1 implies drone != "absent"
  val oneResult = results <= 1 and (results == 1 implies phase == "terminal")
  val terminalStays = ended == cause and (ended != "" implies phase == "terminal")
  val launchedNeverPending = launches == 1 implies phase != "pending"
  val safe = atMostOneLaunch and rowBeforeLaunch and oneResult and terminalStays and launchedNeverPending

  run completedTest =
    init.then(admit).then(claim).then(handOff).then(launch).then(finishDrone).then(reconcile)
      .expect(phase == "terminal" and results == 1 and launches == 1 and ended == "completed")
      .then(refused("settle"))
      .expect(safe)

  run killedBeforeRowTest =
    init.then(admit).then(claim).then(kill).then(restart).then(reconcile)
      .expect(phase == "pending" and launches == 0)
      .then(claim).then(handOff).then(launch).then(finishDrone).then(reconcile)
      .expect(phase == "terminal" and launches == 1 and safe)

  run killedWhileLiveTest =
    init.then(admit).then(claim).then(handOff).then(launch).then(kill).then(restart).then(reconcile)
      .expect(phase == "terminal" and launches == 1 and results == 1 and ended == "unknown")
      .then(refused("claim"))
      .expect(safe)

  run killedAfterSettleTest =
    init.then(admit).then(claim).then(handOff).then(launch).then(finishDrone).then(kill).then(restart)
      .then(reconcile)
      .expect(phase == "terminal" and launches == 1 and results == 1 and ended == "completed" and safe)

  run stoppedTest =
    init.then(admit).then(claim).then(signalStop).then(releaseClaim)
      .expect(phase == "pending" and launches == 0)
      .then(held)
      .expect(phase == "pending" and launches == 0)
      .then(kill).then(restart).then(claim).then(handOff).then(launch).then(finishDrone).then(reconcile)
      .expect(phase == "terminal" and launches == 1 and results == 1 and safe)

  // Work handed off before the signal completes.
  run stoppedAfterHandoffTest =
    init.then(admit).then(claim).then(handOff).then(signalStop)
      .expect(phase == "running" and drone == "live" and stopping)
      .then(launch).then(finishDrone).then(reconcile)
      .expect(phase == "terminal" and launches == 1 and results == 1 and stopping and safe)

  // A recorded drone is never given back.
  run stoppedKeepsHandoffTest =
    init.then(admit).then(claim).then(handOff).then(signalStop).then(releaseClaim).fail()

  // Nothing is handed off after the signal.
  run stoppedBeforeHandoffTest =
    init.then(admit).then(claim).then(signalStop).then(handOff).fail()

  run cancelPendingTest =
    init.then(admit).then(cancelTask)
      .expect(phase == "terminal" and results == 0 and launches == 0)
      .then(refused("claim"))
      .expect(safe)

  run cancelRunningTest =
    init.then(admit).then(claim).then(handOff).then(launch).then(cancelTask).then(finishDrone).then(reconcile)
      .expect(phase == "terminal" and results == 1 and ended == "cancelled" and safe)
}
