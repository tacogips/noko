module profile_authority {
  // Inspection and launch authority over sealed Claude profile records.
  // Independent of production code. A fixture is one durable run. It seals a
  // Claude model in its bytes, a model inside its launch fingerprint and a
  // default profile. Inspection shows the sealed bytes. Authorization needs the
  // current model in both places and the exact grant for every sealed slot.
  // Grant 0 is exact. Grant 1 drifts the agy slot, which no fixture uses.
  // Grant 2 drifts the Claude slot, used or not. `inp` carries the operation
  // and its inputs so the production replay needs nothing else.
  type State = {
    ok: bool, shown_default: str, claude: str, desired: str, dispatched: str,
    launch: str
  }
  type Inp = { op: str, fx: int, grant: int }
  var s: State
  var inp: Inp

  pure val old = "claude-sonnet-5-5"
  pure val cur = "claude-sonnet-5-6"
  pure val other = "gpt-6.3-astra"
  // 1 current, 2 earlier, 3 earlier bytes with a current fingerprint,
  // 4 current bytes with an earlier fingerprint, 5 earlier and unused,
  // 6 current and unused.
  pure val fixtures = Set(1, 2, 3, 4, 5, 6)

  pure def sealed(fx: int): str = if (Set(2, 3, 5).contains(fx)) old else cur
  pure def fingerprinted(fx: int): str = if (Set(2, 4, 5).contains(fx)) old else cur
  pure def claude_default(fx: int): bool = not(Set(5, 6).contains(fx))
  pure def shown(fx: int): str = if (claude_default(fx)) sealed(fx) else other

  pure val blank = { ok: false, shown_default: "", claude: "", desired: "", dispatched: "", launch: "" }

  pure def inspected(fx: int): State =
    { ...blank, ok: true, shown_default: shown(fx), claude: sealed(fx), desired: shown(fx), dispatched: shown(fx) }

  // Launch needs every sealed slot current and matching its grant.
  pure def allowed(fx: int, grant: int): bool =
    sealed(fx) == cur and fingerprinted(fx) == cur and grant == 0

  pure def authorized(fx: int, grant: int): State =
    if (allowed(fx, grant)) { ...blank, ok: true, launch: cur } else blank

  action init = all {
    s' = blank,
    inp' = { op: "init", fx: 0, grant: 0 }
  }

  action inspect(fx: int): bool = all {
    s' = inspected(fx),
    inp' = { op: "inspect", fx: fx, grant: 0 }
  }

  action authorize(fx: int, grant: int): bool = all {
    s' = authorized(fx, grant),
    inp' = { op: "authorize", fx: fx, grant: grant }
  }

  action step = {
    nondet fx = oneOf(fixtures)
    nondet grant = oneOf(Set(0, 1, 2))
    any { inspect(fx), authorize(fx, grant) }
  }

  def safe = and {
    // Authority only ever names the current model, for a current record.
    s.launch == "" or (s.launch == cur and inp.grant == 0 and sealed(inp.fx) == cur and fingerprinted(inp.fx) == cur),
    // Inspection grants nothing and shows the sealed model unchanged.
    inp.op != "inspect" or (s.launch == "" and s.claude == sealed(inp.fx))
  }

  // Replayed with every provider file absent.
  run inspection_run = init.then(inspect(1)).then(inspect(2)).then(inspect(2))
    .then(inspect(5)).then(inspect(5)).expect(s.claude == old and safe)
  run current_run =init.then(inspect(1)).then(authorize(1, 0))
    .expect(s.ok and s.launch == cur and safe)
  run earlier_run = init.then(inspect(2)).expect(s.claude == old and s.shown_default == old and safe)
    .then(authorize(2, 0)).expect(not(s.ok) and safe)
  run earlier_current_fingerprint_run = init.then(inspect(3)).then(authorize(3, 0))
    .expect(not(s.ok) and safe)
  run stale_fingerprint_run = init.then(inspect(4)).expect(s.claude == cur and safe)
    .then(authorize(4, 0)).expect(not(s.ok) and safe)
  run unused_earlier_run = init.then(inspect(5)).expect(s.claude == old and s.shown_default == other and safe)
    .then(authorize(5, 0)).expect(not(s.ok) and safe)
  run unused_drift_run = init.then(authorize(1, 1)).expect(not(s.ok) and safe)
    .then(authorize(6, 2)).expect(not(s.ok) and safe)
    .then(authorize(6, 0)).expect(s.ok and safe)
}
