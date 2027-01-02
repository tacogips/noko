module UsageRoute {
  type Input = { route: str, opted: bool, verified: bool, cancelled: bool, presence: str, value: int, commit: bool, formatted: bool, partial: bool, stderrOk: bool, stdout: str }
  type State = { phase: str, stop: str, launches: int, row: bool, presence: str, value: int, seals: int, effects: List[str], exit: int }
  var op: str
  var input: Input
  var state: State
  pure val defaultInput: Input = { route: "claude", opted: false, verified: true, cancelled: false, presence: "unknown", value: 0, commit: true, formatted: true, partial: false, stderrOk: true, stdout: "full" }
  pure val entry: State = { phase: "ready", stop: "none", launches: 0, row: false, presence: "unknown", value: 0, seals: 0, effects: [], exit: 0 }
  action init = all { op' = "init", input' = defaultInput, state' = entry }
  action dispatch(i: Input): bool = all {
    state.phase == "ready", op' = "dispatch", input' = i,
    state' = { ...state, phase: "running", launches: 1 }
  }
  action outcome(i: Input): bool = {
    val accepted = i.verified and not(i.cancelled) and i.commit
    val report = accepted and (not(i.opted) or i.formatted)
    val effects = if (report and i.opted) (if (i.partial) ["usage-prefix", "usage"] else ["usage"]) else []
    all {
      state.phase == "running", op' = "outcome", input' = i,
      state' = { ...state, phase: if (report) "report" else "done", stop: if (i.cancelled and i.verified) "cancelled" else if (report) "completed" else "unverified", row: accepted, presence: if (accepted) i.presence else "unknown", value: if (accepted and i.presence == "present") i.value else 0, seals: if (accepted) 1 else 0, effects: effects, exit: if (report) 0 else if (i.cancelled and i.verified) 130 else 1 }
    }
  }
  action write(i: Input): bool = all {
    state.phase == "report", op' = "write", input' = i,
    state' = { ...state, phase: "done", stop: if (i.stdout == "full") "completed" else "output_failed", effects: state.effects.append("answer"), exit: if (i.stdout == "full") 0 else 1 }
  }
  action redeliver(i: Input): bool = all { state.phase != "ready" and state.phase != "running", op' = "redeliver", input' = i, state' = state }
  action step = {
    nondet route = Set("claude", "codex").oneOf()
    nondet opted = Set(true, false).oneOf()
    nondet verified = Set(true, false).oneOf()
    nondet cancelled = Set(true, false).oneOf()
    nondet presence = Set("unknown", "present").oneOf()
    nondet value = Set(0, 7).oneOf()
    nondet commit = Set(true, false).oneOf()
    nondet formatted = Set(true, false).oneOf()
    nondet partial = Set(true, false).oneOf()
    nondet stderrOk = Set(true, false).oneOf()
    nondet stdout = Set("full", "partial", "failed").oneOf()
    val i = { route: route, opted: opted, verified: verified, cancelled: cancelled, presence: presence, value: value, commit: commit, formatted: formatted, partial: partial, stderrOk: stderrOk, stdout: stdout }
    any { dispatch(i), outcome(i), write(i), redeliver(i) }
  }
  val invariant = state.launches <= 1 and state.seals <= 1 and (state.row == (state.seals == 1)) and (op == "write" implies state.row) and (state.stop == "cancelled" implies not(state.row)) and (state.presence == "unknown" implies state.value == 0)
  run unknown_run = init.then(dispatch(defaultInput)).then(outcome(defaultInput)).expect(state.row and state.presence == "unknown").then(write(defaultInput)).expect(state.effects == ["answer"])
  run unknown_nonzero_run = init.then(dispatch(defaultInput)).then(outcome({ ...defaultInput, presence: "unknown", value: 7 })).expect(state.row and state.presence == "unknown" and state.value == 0)
  run codex_present_run = init.then(dispatch({ ...defaultInput, route: "codex" })).then(outcome({ ...defaultInput, route: "codex", presence: "present", value: 7 })).then(write({ ...defaultInput, route: "codex" })).expect(state.row and state.presence == "present" and state.value == 7)
  run zero_run = init.then(dispatch(defaultInput)).then(outcome({ ...defaultInput, opted: true, presence: "present", value: 0 })).expect(state.row and state.value == 0 and state.effects == ["usage"])
  run partial_run = init.then(dispatch(defaultInput)).then(outcome({ ...defaultInput, opted: true, partial: true, stderrOk: false })).then(write({ ...defaultInput, stdout: "partial" })).expect(state.effects == ["usage-prefix", "usage", "answer"] and state.exit == 1)
  run rejection_run = init.then(dispatch(defaultInput)).then(outcome({ ...defaultInput, commit: false })).expect(not(state.row) and state.stop == "unverified")
  run redelivery_run = init.then(dispatch(defaultInput)).then(outcome(defaultInput)).then(redeliver(defaultInput)).then(write(defaultInput)).then(redeliver(defaultInput)).expect(state.seals == 1 and state.effects == ["answer"])
  run opted_redelivery_run = init.then(dispatch(defaultInput)).then(outcome({ ...defaultInput, opted: true })).then(redeliver({ ...defaultInput, opted: true })).then(write(defaultInput)).then(redeliver({ ...defaultInput, opted: true })).expect(state.seals == 1 and state.effects == ["usage", "answer"])
  run cancel_run = init.then(dispatch(defaultInput)).then(outcome({ ...defaultInput, cancelled: true })).expect(state.stop == "cancelled" and not(state.row))
  run format_run = init.then(dispatch(defaultInput)).then(outcome({ ...defaultInput, opted: true, formatted: false })).expect(state.row and state.effects == [] and state.exit == 1)
}
