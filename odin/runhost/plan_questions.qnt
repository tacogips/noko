// Typed boolean question on pinned plans (docs/migration/noko-plan-questions.md).
// `inp` records the operation and every input so a separate consumer replays
// each step from decoded inputs alone. `st`, `acc` and `reason` are compared
// after every step.
//
// Forms: typed (closed noko-plan-1 question), weak (required false), old (the
// exact older local question), lookalike (older form with an id), plain (no
// question). `writes` counts committed records, `launches` questioned starts.
// Out of scope: hashing, filesystem behavior and memory.
module plan_questions {
  type Inp = { op: str, form: str, agent: bool, which: str, value: str }

  type St = {
    created: bool, opened: bool, ver: str, form: str, revOk: bool, instOk: bool,
    phase: str, input: str, writes: int, launches: int, consumes: int
  }

  type Res = { s: St, why: str }

  var inp: Inp
  var st: St
  var acc: bool
  var reason: str

  pure val noInp: Inp = { op: "init", form: "", agent: true, which: "", value: "" }

  pure val empty: St = {
    created: false, opened: false, ver: "none", form: "", revOk: true, instOk: true,
    phase: "none", input: "", writes: 0, launches: 0, consumes: 0
  }

  pure def asks(f: str): bool = f == "typed" or f == "old"

  // One admission decision for a captured source. The empty string accepts.
  pure def admission(form: str, agent: bool, ver: str): str =
    if (form == "weak" or form == "lookalike") "invalid_plan"
    else if (form == "old") {
      if (ver == "plan1") "invalid_plan" else if (agent) "" else "denied"
    } else if (form == "typed") {
      if (not(agent)) "denied" else if (ver == "legacy") "invalid_plan" else ""
    } else ""

  pure def no(s: St, why: str): Res = { s: s, why: why }

  pure def yes(s: St): Res = { s: s, why: "" }

  pure def doCreate(s: St, form: str, agent: bool): Res = {
    val why = if (s.created) "exists" else admission(form, agent, "create")
    if (why != "") no(s, why)
    else yes({ ...s, created: true, opened: true, ver: if (form == "old") "legacy" else "plan1",
               form: form, phase: if (asks(form)) "ready" else "none", writes: s.writes + 1 })
  }

  pure def doReopen(s: St): Res = {
    val admitted = if (not(s.created)) "missing" else admission(s.form, true, s.ver)
    val why =
      if (admitted != "") admitted
      else if (s.ver == "plan1" and not(s.revOk and s.instOk)) "pin_mismatch"
      else ""
    { s: { ...s, opened: why == "" }, why: why }
  }

  pure def doRestart(s: St): Res = yes({ ...s, opened: false })

  pure def doSubstitute(s: St, which: str): Res =
    if (not(s.created)) no(s, "missing")
    else if (which == "rev") yes({ ...s, revOk: false, opened: false })
    else yes({ ...s, instOk: false, opened: false })

  pure def doRestore(s: St): Res = yes({ ...s, revOk: true, instOk: true })

  // The binding is rewritten as an older one with a valid outer checksum.
  pure def doRelabel(s: St): Res =
    if (s.form != "typed") no(s, "missing")
    else yes({ ...s, ver: "legacy", opened: false })

  pure def doPark(s: St): Res =
    if (s.opened and s.phase == "ready") yes({ ...s, phase: "pending", writes: s.writes + 1 })
    else no(s, "stale")

  pure def doAnswer(s: St, value: str, which: str): Res =
    if (s.opened and s.phase == "pending" and which == "current")
      yes({ ...s, phase: "answered", input: value, consumes: s.consumes + 1, writes: s.writes + 1 })
    else no(s, "stale_question")

  pure def doDispatch(s: St): Res =
    if (s.opened and s.phase == "answered")
      yes({ ...s, phase: "dispatched", launches: s.launches + 1, writes: s.writes + 1 })
    else no(s, "stale")

  action commit(i: Inp, r: Res): bool = all {
    inp' = i,
    st' = r.s,
    reason' = r.why,
    acc' = r.why == "",
  }

  action init = all {
    inp' = noInp,
    st' = empty,
    reason' = "",
    acc' = true,
  }

  action create(f: str, g: bool): bool = commit({ ...noInp, op: "create", form: f, agent: g }, doCreate(st, f, g))
  action reopen = commit({ ...noInp, op: "reopen" }, doReopen(st))
  action restart = commit({ ...noInp, op: "restart" }, doRestart(st))
  action substitute(w: str): bool = commit({ ...noInp, op: "substitute", which: w }, doSubstitute(st, w))
  action restore = commit({ ...noInp, op: "restore" }, doRestore(st))
  action relabel = commit({ ...noInp, op: "relabel" }, doRelabel(st))
  action park = commit({ ...noInp, op: "park" }, doPark(st))
  action answer(v: str, w: str): bool = commit({ ...noInp, op: "answer", value: v, which: w }, doAnswer(st, v, w))
  action dispatch = commit({ ...noInp, op: "dispatch" }, doDispatch(st))

  action step = {
    nondet f = Set("typed", "typed", "weak", "old", "lookalike", "plain").oneOf()
    nondet g = Set(true, false).oneOf()
    nondet w = Set("rev", "inst").oneOf()
    nondet v = Set("true", "false").oneOf()
    nondet b = Set("current", "stale_id", "stale_rev").oneOf()
    any {
      create(f, g), reopen, restart, substitute(w), restore, relabel,
      park, answer(v, b), dispatch,
    }
  }

  val safe = and {
    st.consumes <= 1,
    st.launches <= st.consumes,
    st.ver == "legacy" and st.opened implies st.form != "typed",
  }

  run answered_run = init
    .then(create("typed", true)).then(park).then(restart).then(reopen)
    .then(answer("true", "stale_id")).then(answer("true", "stale_rev"))
    .then(answer("true", "current")).then(answer("true", "current")).then(answer("false", "current"))
    .then(restart).then(reopen).then(dispatch).then(dispatch).expect(safe and st.launches == 1)

  run denied_run = init.then(create("typed", false)).then(reopen).expect(st.writes == 0)

  run weak_run = init.then(create("weak", true)).expect(st.writes == 0)

  run lookalike_run = init.then(create("lookalike", true)).expect(st.writes == 0)

  run old_run = init
    .then(create("old", true)).then(park).then(restart).then(reopen)
    .then(answer("false", "current")).then(dispatch).expect(st.launches == 1)

  run plain_run = init.then(create("plain", false)).then(restart).then(reopen).then(park).expect(safe)

  run revision_run = init
    .then(create("typed", true)).then(park).then(substitute("rev")).then(reopen)
    .then(answer("true", "current")).then(restore).then(reopen).then(answer("true", "current"))
    .expect(st.consumes == 1)

  run instance_run = init
    .then(create("typed", true)).then(park).then(substitute("inst")).then(reopen)
    .then(answer("true", "current")).expect(st.consumes == 0)

  run relabel_run = init
    .then(create("typed", true)).then(park).then(relabel).then(reopen)
    .then(answer("true", "current")).expect(st.consumes == 0)
}
