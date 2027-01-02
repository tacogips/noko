// The stop order of `sandbox run`: end, time limit, cancel, kill, reap and the
// last probe of the process group. The machine is machine.odin; around it is a
// small world of processes. odin/sandbox/replay drives the production step
// through these traces. docs/migration/noko-sandbox.md, sections 7 and 10.
module machine {
  type Action = { name: str, act: str }

  var phase: str       // "running", "stopping", "killing", "confirming", "draining", "done" or "lost"
  var cause: str       // "none", "exited", "timeout" or "cancelled"
  var leader: str      // "running", "ended" or "reaped"
  var members: int     // other live processes of the group
  var ending: int      // other processes that are exiting and accept no signal
  var cancel: bool
  var deadline: bool
  var graceOver: bool
  var killOver: bool
  var drained: bool
  var drainOver: bool
  var strayed: bool    // a signal was sent after the reap
  var reaps: int
  var recaused: bool   // a set cause changed
  var lastAction: Action

  action init = all {
    phase' = "running", cause' = "none", leader' = "running", members' = 0, ending' = 0,
    cancel' = false, deadline' = false, graceOver' = false, killOver' = false,
    drained' = false, drainOver' = false, strayed' = false, reaps' = 0, recaused' = false,
    lastAction' = { name: "init", act: "" },
  }

  // kill(-pid, 0): success, EPERM or ESRCH.
  val group: str =
    if (leader == "running" or members > 0) "live"
    else if (leader == "ended" or ending > 0) "ending"
    else "gone"

  val exited: bool = leader != "running"

  action keepMachine = all {
    phase' = phase, cause' = cause, strayed' = strayed, reaps' = reaps, recaused' = recaused,
  }

  action keepLeader = leader' = leader
  action keepProcesses = all { members' = members, ending' = ending }

  action keepFlags = all {
    cancel' = cancel, deadline' = deadline, graceOver' = graceOver, killOver' = killOver,
    drained' = drained, drainOver' = drainOver,
  }

  action leaderEnds = all {
    leader == "running",
    leader' = "ended",
    keepMachine, keepProcesses, keepFlags,
    lastAction' = { name: "leaderEnds", act: "" },
  }

  action memberEnds = all {
    members > 0,
    members' = members - 1, ending' = ending + 1,
    keepMachine, keepLeader, keepFlags,
    lastAction' = { name: "memberEnds", act: "" },
  }

  action memberLeaves = all {
    ending > 0,
    ending' = ending - 1, members' = members,
    keepMachine, keepLeader, keepFlags,
    lastAction' = { name: "memberLeaves", act: "" },
  }

  action fork = all {
    leader == "running" or members > 0,
    members + ending < 2,
    members' = members + 1, ending' = ending,
    keepMachine, keepLeader, keepFlags,
    lastAction' = { name: "fork", act: "" },
  }

  action cancels = all {
    not(cancel),
    cancel' = true, deadline' = deadline, graceOver' = graceOver, killOver' = killOver,
    drained' = drained, drainOver' = drainOver,
    keepMachine, keepLeader, keepProcesses,
    lastAction' = { name: "cancels", act: "" },
  }

  action passesDeadline = all {
    not(deadline),
    cancel' = cancel, deadline' = true, graceOver' = graceOver, killOver' = killOver,
    drained' = drained, drainOver' = drainOver,
    keepMachine, keepLeader, keepProcesses,
    lastAction' = { name: "passesDeadline", act: "" },
  }

  action passesGrace = all {
    phase == "stopping",
    cancel' = cancel, deadline' = deadline, graceOver' = true, killOver' = killOver,
    drained' = drained, drainOver' = drainOver,
    keepMachine, keepLeader, keepProcesses,
    lastAction' = { name: "passesGrace", act: "" },
  }

  action passesKill = all {
    phase == "killing" or phase == "confirming",
    cancel' = cancel, deadline' = deadline, graceOver' = graceOver, killOver' = true,
    drained' = drained, drainOver' = drainOver,
    keepMachine, keepLeader, keepProcesses,
    lastAction' = { name: "passesKill", act: "" },
  }

  action drains = all {
    phase == "draining",
    cancel' = cancel, deadline' = deadline, graceOver' = graceOver, killOver' = killOver,
    drained' = true, drainOver' = drainOver,
    keepMachine, keepLeader, keepProcesses,
    lastAction' = { name: "drains", act: "" },
  }

  action passesDrain = all {
    phase == "draining",
    cancel' = cancel, deadline' = deadline, graceOver' = graceOver, killOver' = killOver,
    drained' = drained, drainOver' = true,
    keepMachine, keepLeader, keepProcesses,
    lastAction' = { name: "passesDrain", act: "" },
  }

  // The table of section 7: first true condition.
  val killDone: bool = exited and group != "live"
  val confirmed: bool = group == "gone"

  def choice(p: str, c: str, a: str): { phase: str, cause: str, act: str } = { phase: p, cause: c, act: a }

  val decision: { phase: str, cause: str, act: str } =
    if (phase == "running") {
      if (exited) choice("killing", "exited", "kill_group")
      else if (cancel) choice("stopping", "cancelled", "term_group")
      else if (deadline) choice("stopping", "timeout", "term_group")
      else choice(phase, cause, "wait")
    } else if (phase == "stopping") {
      if ((exited and group != "live") or graceOver) choice("killing", cause, "kill_group")
      else choice(phase, cause, "wait")
    } else if (phase == "killing") {
      if (killDone) choice("confirming", cause, "reap")
      else if (killOver) choice("lost", cause, "wait")
      else choice(phase, cause, "kill_group")
    } else if (phase == "confirming") {
      if (confirmed) choice("draining", cause, "wait")
      else if (killOver) choice("lost", cause, "wait")
      else choice(phase, cause, "wait")
    } else if (phase == "draining") {
      if (drained or drainOver) choice("done", cause, "wait")
      else choice(phase, cause, "wait")
    } else choice(phase, cause, "wait")

  // One turn of the loop and the effect of its act. TERM may end the leader
  // and any k members. KILL ends the leader and leaves `left` live members,
  // the one that was being forked.
  action turnWith(endsLeader: bool, k: int, left: int): bool = {
    val act = decision.act
    val alive = leader == "running" or members > 0
    val spared = if (act == "kill_group" and alive) left else members
    val killedEnding = ending + (if (members > spared) members - spared else 0)
    all {
      phase' = decision.phase,
      cause' = decision.cause,
      leader' =
        if (act == "term_group" and endsLeader and leader == "running") "ended"
        else if (act == "kill_group" and leader == "running") "ended"
        else if (act == "reap") "reaped"
        else leader,
      members' =
        if (act == "term_group") members - k
        else if (act == "kill_group") spared
        else members,
      ending' =
        if (act == "term_group") ending + k
        else if (act == "kill_group") (if (killedEnding > 2 - spared) 2 - spared else killedEnding)
        else ending,
      strayed' = (strayed or ((act == "term_group" or act == "kill_group") and leader == "reaped")),
      reaps' = if (act == "reap") reaps + 1 else reaps,
      recaused' = (recaused or (cause != "none" and decision.cause != cause)),
      keepFlags,
      lastAction' = { name: "turn", act: act },
    }
  }

  action turn = {
    nondet endsLeader = Set(true, false).oneOf()
    nondet k = 0.to(members).oneOf()
    nondet left = 0.to(if (leader == "running" or members > 0) 1 else 0).oneOf()
    turnWith(endsLeader, k, left)
  }

  action step = any {
    turn, turn, turn,
    leaderEnds, memberEnds, memberLeaves, fork, cancels, passesDeadline, passesGrace,
    passesKill, drains, passesDrain,
  }

  val noStraySignal: bool = not(strayed)
  val reapedOnce: bool = and {
    reaps <= 1,
    (phase == "confirming" or phase == "draining" or phase == "done") implies reaps == 1,
  }
  val reapedLast: bool = leader == "reaped" implies members == 0
  val cleanResult: bool =
    (phase == "draining" or phase == "done") implies and { members == 0, ending == 0, leader == "reaped" }
  val oneCause: bool = and { not(recaused), phase != "running" implies cause != "none" }
  val lostOnlyLate: bool = phase == "lost" implies killOver

  val safe: bool = and { noStraySignal, reapedOnce, reapedLast, cleanResult, oneCause, lostOnlyLate }

  // Keeps every variable for the closing assertions.
  action stay = all {
    keepMachine, keepLeader, keepProcesses, keepFlags,
    lastAction' = { name: "stay", act: "" },
  }

  // A turn that needs no choice.
  action plain = turnWith(false, 0, 0)

  run exit_run = init
    .then(leaderEnds).then(plain).then(plain).then(plain).then(drains).then(plain)
    .then(all { assert(safe), assert(phase == "done"), assert(cause == "exited"), stay })

  // The leader ends, one member lives, the first kill ends it.
  run background_run = init
    .then(fork).then(leaderEnds).then(plain).then(plain).then(plain)
    .then(memberLeaves).then(plain).then(drains).then(plain)
    .then(all { assert(safe), assert(phase == "done"), stay })

  run timeout_polite_run = init
    .then(fork).then(passesDeadline).then(turnWith(true, 1, 0)).then(plain).then(plain)
    .then(memberLeaves).then(plain).then(passesDrain).then(plain)
    .then(all { assert(safe), assert(phase == "done"), assert(cause == "timeout"), stay })

  run timeout_forced_run = init
    .then(passesDeadline).then(plain).then(passesGrace).then(plain).then(plain)
    .then(plain).then(drains).then(plain)
    .then(all { assert(safe), assert(phase == "done"), assert(cause == "timeout"), stay })

  run cancel_run = init
    .then(cancels).then(turnWith(true, 0, 0)).then(plain).then(plain)
    .then(plain).then(drains).then(plain)
    .then(all { assert(safe), assert(phase == "done"), assert(cause == "cancelled"), stay })

  // A member survives the first kill.
  run late_fork_run = init
    .then(fork).then(leaderEnds).then(turnWith(false, 0, 1)).then(turnWith(false, 0, 1))
    .then(plain).then(plain).then(memberLeaves).then(plain).then(drains).then(plain)
    .then(all { assert(safe), assert(phase == "done"), stay })

  // A member is still exiting for one turn after the reap, then leaves.
  run exiting_member_run = init
    .then(fork).then(memberEnds).then(leaderEnds).then(plain).then(plain).then(plain)
    .then(memberLeaves).then(plain).then(drains).then(plain)
    .then(all { assert(safe), assert(phase == "done"), stay })

  // A member survives every kill.
  run lost_run = init
    .then(fork).then(leaderEnds).then(turnWith(false, 0, 1)).then(turnWith(false, 0, 1))
    .then(passesKill).then(turnWith(false, 0, 1))
    .then(all { assert(safe), assert(phase == "lost"), stay })

  // A member stays exiting until the limit.
  run lost_exiting_run = init
    .then(fork).then(memberEnds).then(leaderEnds).then(plain).then(plain).then(plain)
    .then(passesKill).then(plain)
    .then(all { assert(safe), assert(phase == "lost"), stay })

  run drain_limit_run = init
    .then(leaderEnds).then(plain).then(plain).then(plain).then(passesDrain).then(plain)
    .then(all { assert(safe), assert(phase == "done"), stay })
}
