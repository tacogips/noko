// The one grant value of a run with steps under run, crash, resume, reconcile
// and child calls (docs/migration/noko-step-union.md section 10). The verdicts
// here are written from section 4; replay/ compares them and the live authority
// with production admit_run, admit_resume, narrow and seal.
//
// need: what the plan asks for. A "version" of an authority is which of two
// values the permission names; alt holds the authorities of version 1. The push
// permission has no value of its own, so it has no version.
// phase: "new", "running", "crashed", "settled", "refused"
// verdict: of the last operation: "", "granted", "stop_only", "push_refused",
//          "refused"
module step_grants {
  type State = {
    need: Set[str], sealedGiven: Set[str], sealedAlt: Set[str], live: Set[str], child: Set[str],
    phase: str, started: str, writes: int, lastWrites: int, verdict: str
  }
  type Input = { op: str, auth: str, given: Set[str], alt: Set[str], safety: bool }

  var cur: State
  var inp: Input

  pure val NAMES = Set("agent", "command", "records", "plugin", "container", "git", "push")
  pure def valid(s: Set[str]): bool = s.contains("push") implies s.contains("git")
  pure val VALID = NAMES.powerset().filter(s => valid(s))

  pure def input(op: str): Input = { op: op, auth: "", given: Set(), alt: Set(), safety: false }

  pure def fresh(need: Set[str]): State = {
    need: need, sealedGiven: Set(), sealedAlt: Set(), live: Set(), child: Set(),
    phase: "new", started: "", writes: 0, lastWrites: 0, verdict: ""
  }

  pure def mismatch(need: Set[str], given: Set[str]): str =
    if (need.exclude(given) == Set("push") and given.subseteq(need)) "push_refused" else "refused"

  pure def runVerdict(need: Set[str], given: Set[str]): str =
    if (given == need) "granted" else mismatch(need, given)

  pure def resumeVerdict(need: Set[str], given: Set[str], same: bool, safety: bool): str =
    if (given == Set()) {
      if (need == Set()) "granted" else if (safety) "stop_only" else "refused"
    } else if (given != need) mismatch(need, given)
    else if (not(same)) "refused"
    else "granted"

  pure def refusal(v: str): bool = v == "refused" or v == "push_refused"

  action init_with(need: Set[str]): bool = all {
    cur' = fresh(need),
    inp' = input("init")
  }
  action init = {
    nondet need = oneOf(VALID)
    init_with(need)
  }

  action restart(need: Set[str]): bool = all {
    cur.phase == "settled" or cur.phase == "refused",
    cur' = fresh(need),
    inp' = input("restart")
  }

  action begin_plan(given: Set[str], alt: Set[str]): bool = all {
    cur.phase == "new",
    val v = runVerdict(cur.need, given)
    cur' = if (v == "granted")
        { ...cur, sealedGiven: given, sealedAlt: alt, live: given, phase: "running",
          writes: cur.writes + 1, lastWrites: cur.writes, verdict: v }
      else
        { ...cur, phase: "refused", lastWrites: cur.writes, verdict: v },
    inp' = { ...input("run"), given: given, alt: alt }
  }

  action do_start(a: str): bool = all {
    cur.phase == "running",
    cur.live.contains(a),
    cur' = { ...cur, started: a, writes: cur.writes + 1, lastWrites: cur.writes, verdict: "" },
    inp' = { ...input("start"), auth: a }
  }

  // The owner dies. What was stored stays; no authority survives the process.
  action crash = all {
    cur.phase == "running",
    cur' = { ...cur, phase: "crashed", live: Set(), child: Set(), started: "", verdict: "" },
    inp' = input("crash")
  }

  action reopen(op: str, given: Set[str], alt: Set[str], safety: bool): bool = all {
    cur.phase == "crashed",
    val same = given == cur.sealedGiven and alt == cur.sealedAlt
    val v = resumeVerdict(cur.need, given, same, safety)
    cur' = if (refusal(v))
        { ...cur, lastWrites: cur.writes, verdict: v }
      else
        { ...cur, live: if (safety) Set() else cur.need,
          phase: if (safety) "settled" else "running",
          writes: cur.writes + 1, lastWrites: cur.writes, verdict: v },
    inp' = { ...input(op), given: given, alt: alt, safety: safety }
  }
  action do_resume(given: Set[str], alt: Set[str], safety: bool): bool = reopen("resume", given, alt, safety)
  action do_reconcile(given: Set[str], alt: Set[str]): bool = reopen("reconcile", given, alt, false)

  action do_call(childNeed: Set[str]): bool = all {
    cur.phase == "running",
    val v = if (childNeed.subseteq(cur.live)) "granted" else "refused"
    cur' = if (v == "granted")
        { ...cur, child: childNeed, writes: cur.writes + 1, lastWrites: cur.writes, verdict: v }
      else
        { ...cur, lastWrites: cur.writes, verdict: v },
    inp' = { ...input("call"), given: childNeed }
  }

  action do_childStart(a: str): bool = all {
    cur.phase == "running",
    cur.child.contains(a),
    cur' = { ...cur, started: a, writes: cur.writes + 1, lastWrites: cur.writes, verdict: "" },
    inp' = { ...input("childStart"), auth: a }
  }

  action finish = all {
    cur.phase == "running",
    cur' = { ...cur, phase: "settled", live: Set(), child: Set(), started: "", verdict: "" },
    inp' = input("finish")
  }

  // The given set is mostly the needed one, so that runs get past the gate, and
  // the version of at most one permission differs from the sealed one.
  action step = {
    nondet pick = oneOf(0.to(3))
    nondet other = oneOf(VALID)
    nondet flip = oneOf(NAMES.union(Set("", "none", "same")))
    nondet safety = oneOf(Set(false, true))
    nondet a = oneOf(NAMES)
    val given = if (pick < 3) cur.need else other
    val base = cur.sealedAlt.intersect(given)
    val alt =
      if (flip != "push" and given.contains(flip))
        (if (base.contains(flip)) base.exclude(Set(flip)) else base.union(Set(flip)))
      else base
    any {
      begin_plan(given, alt.intersect(given)),
      do_start(a),
      crash,
      do_resume(given, alt, safety),
      do_reconcile(given, alt),
      do_call(other),
      do_call(cur.live.intersect(other)),
      do_childStart(a),
      finish,
      restart(other)
    }
  }

  // A step started under an authority the run holds now and asked for.
  val startedIsLive = (inp.op == "start") implies
    (cur.live.contains(cur.started) and cur.live.subseteq(cur.need))
  val childStartIsNarrow = (inp.op == "childStart") implies
    (cur.child.contains(cur.started) and cur.child.subseteq(cur.live))
  val childWithinParent = cur.child.subseteq(cur.live) and cur.live.subseteq(cur.need)
  val exactToRun = (inp.op == "run" and cur.verdict == "granted") implies inp.given == cur.need
  val exactToResume = ((inp.op == "resume" or inp.op == "reconcile") and cur.live != Set()) implies
    (inp.given == cur.need and inp.given == cur.sealedGiven and inp.alt == cur.sealedAlt)
  val refusedWritesNothing = refusal(cur.verdict) implies cur.writes == cur.lastWrites
  val stoppedHoldsNothing = (cur.phase != "running") implies (cur.live == Set() and cur.child == Set())
  val safe = startedIsLive and childStartIsNarrow and childWithinParent and exactToRun and exactToResume
    and refusedWritesNothing and stoppedHoldsNothing

  action done = all { cur' = cur, inp' = inp }

  // One set per unordered pair of authorities; push brings git with it.
  pure val PAIRS = [
    Set("agent", "command"), Set("agent", "records"), Set("agent", "plugin"), Set("agent", "container"),
    Set("agent", "git"), Set("agent", "git", "push"), Set("command", "records"), Set("command", "plugin"),
    Set("command", "container"), Set("command", "git"), Set("command", "git", "push"), Set("records", "plugin"),
    Set("records", "container"), Set("records", "git"), Set("records", "git", "push"), Set("plugin", "container"),
    Set("plugin", "git"), Set("plugin", "git", "push"), Set("container", "git"), Set("container", "git", "push"),
    Set("git", "push")
  ]

  action pair_runs(i: int): bool = {
    val need = PAIRS[i]
    restart(need)
      .then(begin_plan(need, Set()))
      .then(crash)
      .then(do_resume(need, Set(), false))
      .then(all { assert(cur.verdict == "granted" and cur.live == need and safe), done })
      .then(finish)
  }

  run pairs_run = init_with(Set()).then(begin_plan(Set(), Set())).then(finish)
    .then(PAIRS.length().reps(i => pair_runs(i)))

  run less_run = init_with(Set("agent", "records")).then(begin_plan(Set("agent", "records"), Set())).then(crash)
    .then(do_resume(Set("records"), Set(), false))
    .then(all { assert(cur.verdict == "refused" and cur.writes == 1 and cur.phase == "crashed" and safe), done })
  run more_run = init_with(Set("records")).then(begin_plan(Set("records"), Set())).then(crash)
    .then(do_resume(Set("records", "plugin"), Set(), false))
    .then(all { assert(cur.verdict == "refused" and cur.writes == 1 and cur.phase == "crashed" and safe), done })
  run different_run = init_with(Set("command", "git")).then(begin_plan(Set("command", "git"), Set())).then(crash)
    .then(do_resume(Set("command", "git"), Set("git"), false))
    .then(all { assert(cur.verdict == "refused" and cur.writes == 1 and cur.live == Set() and safe), done })
  run push_run = init_with(Set("git", "push")).then(begin_plan(Set("git"), Set()))
    .then(all { assert(cur.verdict == "push_refused" and cur.writes == 0 and safe), done })
  run stop_run = init_with(Set("plugin")).then(begin_plan(Set("plugin"), Set())).then(crash)
    .then(do_resume(Set(), Set(), true))
    .then(all { assert(cur.verdict == "stop_only" and cur.live == Set() and cur.phase == "settled" and safe), done })
  run wrong_stop_run = init_with(Set("plugin")).then(begin_plan(Set("plugin"), Set())).then(crash)
    .then(do_resume(Set("plugin"), Set("plugin"), true))
    .then(all { assert(cur.verdict == "refused" and cur.writes == 1 and cur.phase == "crashed" and safe), done })
  run twice_run = init_with(Set("agent", "container")).then(begin_plan(Set("agent", "container"), Set()))
    .then(crash).then(do_resume(Set("agent", "container"), Set(), false))
    .then(crash).then(do_reconcile(Set("agent", "container"), Set()))
    .then(all { assert(cur.verdict == "granted" and cur.live == cur.need and cur.writes == 3 and safe), done })
  run child_run = init_with(Set("agent", "records")).then(begin_plan(Set("agent", "records"), Set()))
    .then(do_call(Set("records"))).then(do_childStart("records"))
    .then(all { assert(cur.verdict == "" and cur.child == Set("records") and safe), done })
  run greedy_child_run = init_with(Set("records")).then(begin_plan(Set("records"), Set()))
    .then(do_call(Set("records", "agent")))
    .then(all { assert(cur.verdict == "refused" and cur.child == Set() and cur.writes == 1 and safe), done })
}
