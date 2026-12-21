module RootResult {
  // The explicit root result export. A run pins the store, confirms the head,
  // replays the journal, stages the root bytes, may see a late invalidation,
  // finishes with one decision and only then emits. The store is never written.
  // The in_* variables record every operation input so an ITF trace can be
  // replayed against the production decision from the inputs alone.
  var op: str
  var phase: str
  var confirmed: bool
  var succeeded: bool
  var present: bool
  var declared: int
  var held: int
  var digest_ok: bool
  var final_ok: bool
  var authorized: bool
  var emitted: int
  var calls: int
  var writes: int
  var in_a: bool
  var in_b: bool
  var in_c: bool
  var in_n: int

  pure val MAX_BYTES = 196633

  pure def release(c: bool, s: bool, p: bool, h: int, d: int, dok: bool, f: bool): bool =
    c and s and p and h <= MAX_BYTES and h == d and dok and f

  action init = all {
    op' = "init", phase' = "init", confirmed' = false, succeeded' = false, present' = false,
    declared' = 0, held' = 0, digest_ok' = false, final_ok' = false, authorized' = false,
    emitted' = 0, calls' = 0, writes' = 0,
    in_a' = false, in_b' = false, in_c' = false, in_n' = 0
  }

  action pin: bool = all {
    phase == "init",
    op' = "pin", phase' = "pinned", confirmed' = confirmed, succeeded' = succeeded, present' = present,
    declared' = declared, held' = held, digest_ok' = digest_ok, final_ok' = final_ok, authorized' = authorized,
    emitted' = emitted, calls' = calls, writes' = writes,
    in_a' = false, in_b' = false, in_c' = false, in_n' = 0
  }

  // ok is false for a wrong identity, a stale head or a foreign binding.
  action confirm(ok: bool): bool = all {
    phase == "pinned",
    op' = "confirm", phase' = "confirmed", confirmed' = ok, succeeded' = succeeded, present' = present,
    declared' = declared, held' = held, digest_ok' = digest_ok, final_ok' = final_ok, authorized' = authorized,
    emitted' = emitted, calls' = calls, writes' = writes,
    in_a' = ok, in_b' = false, in_c' = false, in_n' = 0
  }

  // succ is the terminal cause, has says whether the selected root value was
  // replayed, nBytes is the receipt sink length, dok says its digest matches.
  action replay(succ: bool, has: bool, nBytes: int, dok: bool): bool = all {
    phase == "confirmed",
    op' = "replay", phase' = "replayed", confirmed' = confirmed, succeeded' = succ, present' = has,
    declared' = nBytes, held' = held, digest_ok' = dok, final_ok' = final_ok, authorized' = authorized,
    emitted' = emitted, calls' = calls, writes' = writes,
    in_a' = succ, in_b' = has, in_c' = dok, in_n' = nBytes
  }

  action stage(count: int): bool = all {
    phase == "replayed",
    op' = "stage", phase' = "staged", confirmed' = confirmed, succeeded' = succeeded, present' = present,
    declared' = declared, held' = count, digest_ok' = digest_ok, final_ok' = true, authorized' = authorized,
    emitted' = emitted, calls' = calls, writes' = writes,
    in_a' = false, in_b' = false, in_c' = false, in_n' = count
  }

  // A pinned file was replaced after staging.
  action invalidate: bool = all {
    phase == "staged",
    op' = "invalidate", phase' = "staged", confirmed' = confirmed, succeeded' = succeeded, present' = present,
    declared' = declared, held' = held, digest_ok' = digest_ok, final_ok' = false, authorized' = authorized,
    emitted' = emitted, calls' = calls, writes' = writes,
    in_a' = false, in_b' = false, in_c' = false, in_n' = 0
  }

  action finish: bool = all {
    phase == "staged",
    op' = "finish", phase' = "finished", confirmed' = confirmed, succeeded' = succeeded, present' = present,
    declared' = declared, held' = held, digest_ok' = digest_ok, final_ok' = final_ok,
    authorized' = release(confirmed, succeeded, present, held, declared, digest_ok, final_ok),
    emitted' = emitted, calls' = calls, writes' = writes,
    in_a' = false, in_b' = false, in_c' = false, in_n' = 0
  }

  action emit: bool = all {
    phase == "finished",
    op' = "emit", phase' = "emitted", confirmed' = confirmed, succeeded' = succeeded, present' = present,
    declared' = declared, held' = held, digest_ok' = digest_ok, final_ok' = final_ok, authorized' = authorized,
    emitted' = if (authorized) held else 0,
    calls' = if (authorized and held > 0) 1 else 0,
    writes' = writes,
    in_a' = false, in_b' = false, in_c' = false, in_n' = 0
  }

  action step = {
    nondet ok = Set(true, false).oneOf()
    nondet succ = Set(true, false).oneOf()
    nondet has = Set(true, false).oneOf()
    nondet dok = Set(true, false).oneOf()
    nondet nBytes = Set(0, 5, 4096, 196633, 196634).oneOf()
    nondet count = Set(0, 5, 4096, 196633, 196634).oneOf()
    any { pin, confirm(ok), replay(succ, has, nBytes, dok), stage(count), invalidate, finish, emit }
  }

  val invariant = and {
    writes == 0,
    calls <= 1,
    (phase != "emitted") implies (emitted == 0 and calls == 0),
    (phase == "finished" or phase == "emitted") implies (authorized == release(confirmed, succeeded, present, held, declared, digest_ok, final_ok)),
    (emitted > 0) implies (phase == "emitted" and authorized and confirmed and succeeded and present and held == declared and digest_ok and final_ok),
    (phase != "finished" and phase != "emitted") implies not(authorized)
  }

  // Deterministic witnesses. Each is replayed through the production decision.
  run literal_run = init.then(pin).then(confirm(true)).then(replay(true, true, 5, true)).then(stage(5)).then(finish).then(emit)
    .expect(authorized and emitted == 5 and calls == 1 and writes == 0)
  run agent_run = init.then(pin).then(confirm(true)).then(replay(true, true, 4096, true)).then(stage(4096)).then(finish).then(emit)
    .expect(authorized and emitted == 4096 and calls == 1 and writes == 0)
  run maximum_run = init.then(pin).then(confirm(true)).then(replay(true, true, 196633, true)).then(stage(196633)).then(finish).then(emit)
    .expect(authorized and emitted == 196633 and calls == 1)
  run empty_run = init.then(pin).then(confirm(true)).then(replay(true, true, 0, true)).then(stage(0)).then(finish).then(emit)
    .expect(authorized and emitted == 0 and calls == 0)
  run stale_head_run = init.then(pin).then(confirm(false)).then(replay(true, true, 5, true)).then(stage(5)).then(finish).then(emit)
    .expect(not(authorized) and emitted == 0 and calls == 0)
  run failed_run = init.then(pin).then(confirm(true)).then(replay(false, true, 5, true)).then(stage(5)).then(finish).then(emit)
    .expect(not(authorized) and emitted == 0 and calls == 0)
  run child_substitution_run = init.then(pin).then(confirm(true)).then(replay(true, false, 5, true)).then(stage(5)).then(finish).then(emit)
    .expect(not(authorized) and calls == 0)
  run digest_mismatch_run = init.then(pin).then(confirm(true)).then(replay(true, true, 5, false)).then(stage(5)).then(finish).then(emit)
    .expect(not(authorized) and calls == 0)
  run length_mismatch_run = init.then(pin).then(confirm(true)).then(replay(true, true, 5, true)).then(stage(4)).then(finish).then(emit)
    .expect(not(authorized) and calls == 0)
  run oversized_run = init.then(pin).then(confirm(true)).then(replay(true, true, 196634, true)).then(stage(196634)).then(finish).then(emit)
    .expect(not(authorized) and calls == 0)
  run late_denial_run = init.then(pin).then(confirm(true)).then(replay(true, true, 5, true)).then(stage(5)).then(invalidate).then(finish).then(emit)
    .expect(not(authorized) and emitted == 0 and calls == 0)
  run no_early_emit_run = init.then(pin).then(confirm(true)).then(replay(true, true, 5, true)).then(stage(5)).then(emit.fail())
}
