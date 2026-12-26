// Independent finite model of one connector slot: lifecycle changes, publication
// ambiguity, resolution and one invocation. It never reads the implementation.
// tests/connectorhost/replay drives production apply, publish_result, reopen, admit and
// decide_invoke from the initial slot with each trace input and compares the state, the
// previous state, the refusal, the handler call count and the confirmation field by
// field. Releases are 1 and 2. A pin is modelled by the release it belongs to and by a
// flag saying whether the request supplied it correctly.
module model {
  type Sl = { state: str, gen: int, release: int, floor: int, grant: bool, issued: int, expiry: int }
  type St = { cur: Sl, pend: Sl, mode: str, dispatches: int, receipts: int, reason: str, calls: int, confirmed: bool }
  type Inp = {
    kind: str, rel: int, gen: int, pinok: bool, newpinok: bool, capok: bool, now: int, expiry: int,
    ownerok: bool, storeok: bool, targetok: bool, sizeok: bool, done: int,
    cancel: str, handler: str, publish: str, observed: str
  }

  var st: St
  var prev: St
  var inp: Inp
  var eff: str

  pure def mx(a: int, b: int): int = if (a > b) a else b

  pure val base: Inp = {
    kind: "init", rel: 1, gen: 0, pinok: true, newpinok: true, capok: true, now: 100, expiry: 200,
    ownerok: true, storeok: true, targetok: true, sizeok: true, done: 100,
    cancel: "none", handler: "ok", publish: "done", observed: "old"
  }

  pure def sl0(gen: int, floor: int): Sl =
    { state: "Absent", gen: gen, release: 0, floor: floor, grant: false, issued: 0, expiry: 0 }

  pure def isChange(k: str): bool =
    k == "install" or k == "activate" or k == "revoke" or k == "upgrade" or k == "remove"

  // The pure change decision. Order follows the production apply.
  pure def applyM(s: Sl, i: Inp): { sl: Sl, why: str } =
    if (i.gen != s.gen) { sl: s, why: "Stale" }
    else if (not(i.pinok)) { sl: s, why: "Substituted" }
    else if (i.kind == "install") {
      if (s.state != "Absent") { sl: s, why: "Bad_State" }
      else if (i.rel == 0 or i.rel < s.floor) { sl: s, why: "Downgrade" }
      else if (not(i.newpinok)) { sl: s, why: "Substituted" }
      else { sl: { state: "Inactive", gen: s.gen + 1, release: i.rel, floor: mx(s.floor, i.rel), grant: false, issued: 0, expiry: 0 }, why: "None" }
    } else if (i.kind == "activate") {
      if (s.state != "Inactive" and s.state != "Revoked") { sl: s, why: "Bad_State" }
      else if (not(i.capok)) { sl: s, why: "Limit" }
      else if (i.now >= i.expiry) { sl: s, why: "Expired" }
      else { sl: { ...s, state: "Active", gen: s.gen + 1, grant: true, issued: i.now, expiry: i.expiry }, why: "None" }
    } else if (i.kind == "revoke") {
      if (s.state != "Active") { sl: s, why: "Bad_State" }
      else { sl: { ...s, state: "Revoked", gen: s.gen + 1, grant: false, issued: 0, expiry: 0 }, why: "None" }
    } else if (i.kind == "upgrade") {
      if (s.state == "Absent") { sl: s, why: "Bad_State" }
      else if (i.rel <= s.release) { sl: s, why: "Downgrade" }
      else if (not(i.newpinok)) { sl: s, why: "Substituted" }
      else { sl: { state: "Inactive", gen: s.gen + 1, release: i.rel, floor: mx(s.floor, i.rel), grant: false, issued: 0, expiry: 0 }, why: "None" }
    } else {
      if (s.state == "Absent") { sl: s, why: "Bad_State" }
      else { sl: { state: "Absent", gen: s.gen + 1, release: 0, floor: mx(s.floor, s.release), grant: false, issued: 0, expiry: 0 }, why: "None" }
    }

  // The first failing admission check, in production order.
  pure def preAdmit(s: Sl, i: Inp): str =
    if (s.state != "Active") "Not_Active"
    else if (not(i.ownerok)) "Wrong_Owner"
    else if (not(i.storeok)) "Wrong_Store"
    else if (i.gen != s.gen) "Stale"
    else if (not(i.pinok)) "Substituted"
    else if (not(i.targetok)) "Target_Changed"
    else if (i.now < s.issued) "Clock"
    else if (i.now >= s.expiry) "Expired"
    else if (not(i.sizeok)) "Limit"
    else "None"

  pure def invokeM(s: Sl, mode: str, i: Inp): { why: str, calls: int, conf: bool } =
    if (mode != "Ready") { why: "Unknown_Write", calls: 0, conf: false }
    else if (i.cancel == "before") { why: "Cancelled", calls: 0, conf: false }
    else if (preAdmit(s, i) != "None") { why: preAdmit(s, i), calls: 0, conf: false }
    else if (i.cancel == "edge") { why: "Cancelled", calls: 0, conf: false }
    else if (i.handler == "fail") { why: "Handler", calls: 1, conf: false }
    else if (i.handler == "limit") { why: "Limit", calls: 1, conf: false }
    else if (i.handler == "alloc") { why: "Allocation", calls: 1, conf: false }
    else if (i.cancel == "during") { why: "Cancelled", calls: 1, conf: false }
    else if (i.done >= s.expiry) { why: "Expired", calls: 1, conf: false }
    else { why: "None", calls: 1, conf: true }

  pure def resolveM(s: Sl, mode: str, i: Inp): str =
    if (mode != "Ready") "Unknown_Write"
    else if (i.cancel == "before") "Cancelled"
    else preAdmit(s, i)

  pure def stepM(s: St, i: Inp): { s: St, e: str } =
    if (isChange(i.kind)) {
      if (s.mode != "Ready") { s: { ...s, reason: "Unknown_Write", calls: 0, confirmed: false }, e: "Refused" }
      else {
        val r = applyM(s.cur, i)
        if (r.why != "None") { s: { ...s, reason: r.why, calls: 0, confirmed: false }, e: "Refused" }
        else if (i.publish == "done") { s: { ...s, cur: r.sl, reason: "None", calls: 0, confirmed: true }, e: "Confirmed" }
        else if (i.publish == "failed") { s: { ...s, reason: "IO", calls: 0, confirmed: false }, e: "Refused" }
        else { s: { ...s, mode: "Unknown", pend: r.sl, reason: "Unknown_Write", calls: 0, confirmed: false }, e: "Unknown" }
      }
    } else if (i.kind == "invoke") {
      val o = invokeM(s.cur, s.mode, i)
      { s: { ...s, reason: o.why, calls: o.calls, confirmed: o.conf, dispatches: s.dispatches + o.calls,
             receipts: s.receipts + (if (o.conf) 1 else 0) },
        e: if (o.conf) "Confirmed" else "Refused" }
    } else if (i.kind == "resolve") {
      val w = resolveM(s.cur, s.mode, i)
      { s: { ...s, reason: w, calls: 0, confirmed: false }, e: if (w == "None") "Resolved" else "Refused" }
    } else if (i.kind == "reopen") {
      if (s.mode != "Unknown") { s: { ...s, reason: "Bad_State", calls: 0, confirmed: false }, e: "Refused" }
      else if (i.observed == "old") { s: { ...s, mode: "Ready", reason: "None", calls: 0, confirmed: false }, e: "Reopened" }
      else if (i.observed == "new") { s: { ...s, mode: "Ready", cur: s.pend, reason: "None", calls: 0, confirmed: false }, e: "Reopened" }
      else { s: { ...s, reason: "Corrupt", calls: 0, confirmed: false }, e: "Refused" }
    } else { s: s, e: "None" }

  action initWith(gen: int, floor: int): bool = all {
    st' = { cur: sl0(gen, floor), pend: sl0(gen, floor), mode: "Ready", dispatches: 0, receipts: 0, reason: "None", calls: 0, confirmed: false },
    prev' = { cur: sl0(gen, floor), pend: sl0(gen, floor), mode: "Ready", dispatches: 0, receipts: 0, reason: "None", calls: 0, confirmed: false },
    inp' = base,
    eff' = "None"
  }

  action init: bool = {
    nondet g = Set(0, 3).oneOf()
    nondet f = Set(0, 2).oneOf()
    initWith(g, f)
  }

  action act(i: Inp): bool = {
    val r = stepM(st, i)
    all {
      prev' = st,
      st' = r.s,
      eff' = r.e,
      inp' = i
    }
  }

  action step: bool = {
    nondet kind = Set("install", "activate", "revoke", "upgrade", "remove", "resolve", "invoke", "reopen").oneOf()
    nondet rel = Set(1, 2).oneOf()
    nondet gen = Set(st.cur.gen, st.cur.gen, st.cur.gen + 1, 0).oneOf()
    nondet pinok = Set(true, true, false).oneOf()
    nondet newpinok = Set(true, true, false).oneOf()
    nondet capok = Set(true, true, false).oneOf()
    nondet now = Set(100, 150, 199, 200, 300).oneOf()
    nondet expiry = Set(100, 200, 400).oneOf()
    nondet ownerok = Set(true, true, false).oneOf()
    nondet storeok = Set(true, true, false).oneOf()
    nondet targetok = Set(true, true, false).oneOf()
    nondet sizeok = Set(true, true, false).oneOf()
    nondet gap = Set(0, 0, 60, 500).oneOf()
    nondet cancel = Set("none", "none", "before", "edge", "during").oneOf()
    nondet handler = Set("ok", "ok", "fail", "limit", "alloc").oneOf()
    nondet publish = Set("done", "done", "failed", "ambiguous").oneOf()
    nondet observed = Set("old", "new", "other").oneOf()
    act({ kind: kind, rel: rel, gen: gen, pinok: pinok, newpinok: newpinok, capok: capok, now: now, expiry: expiry,
          ownerok: ownerok, storeok: storeok, targetok: targetok, sizeok: sizeok, done: now + gap,
          cancel: cancel, handler: handler, publish: publish, observed: observed })
  }

  // ---- invariants -------------------------------------------------------------

  // A grant exists exactly while the slot is active.
  val grantIffActive = st.cur.grant == (st.cur.state == "Active") and st.pend.grant == (st.pend.state == "Active")
  val grantFinite = st.cur.grant implies st.cur.issued < st.cur.expiry
  // Generations never decrease and advance by one per confirmed change.
  val genMonotone = st.cur.gen >= prev.cur.gen
  val genStep = (isChange(inp.kind) and st.confirmed) implies (st.cur.gen == prev.cur.gen + 1)
  val genStillWhenNotConfirmed = (not(st.confirmed) and inp.kind != "reopen") implies (st.cur.gen == prev.cur.gen)
  val floorHolds = st.cur.floor >= prev.cur.floor and st.cur.floor >= st.cur.release
  // At most one dispatch per step, and one only from an invoke that passed admission.
  val atMostOnce = st.calls <= 1 and st.dispatches == prev.dispatches + st.calls
  val callsOnlyInvoke = (st.calls == 1) implies (inp.kind == "invoke")
  val noDispatchOnRefusal =
    (inp.kind == "invoke" and (prev.mode != "Ready" or inp.cancel == "before" or preAdmit(prev.cur, inp) != "None" or inp.cancel == "edge")) implies (st.calls == 0)
  // Confirmation only after a matching completion. Never for a cancelled, failed, expired or uncertain attempt.
  val confirmedMatches =
    (inp.kind == "invoke" and st.confirmed) implies
      (prev.mode == "Ready" and preAdmit(prev.cur, inp) == "None" and inp.cancel == "none" and inp.handler == "ok" and inp.done < prev.cur.expiry and st.calls == 1)
  val receiptsAreConfirmations = (st.receipts == prev.receipts + (if (inp.kind == "invoke" and st.confirmed) 1 else 0)) and st.receipts <= st.dispatches
  val unknownNeverConfirms = (st.mode == "Unknown") implies not(st.confirmed)
  // While publication is unresolved only a reopen may change anything.
  val unknownFreezes = (prev.mode == "Unknown" and inp.kind != "reopen") implies (st.cur == prev.cur and st.mode == "Unknown")
  val unknownKeepsPending = (st.mode == "Unknown" and prev.mode == "Ready") implies (st.cur == prev.cur)
  val safe = grantIffActive and grantFinite and genMonotone and genStep and genStillWhenNotConfirmed and floorHolds and
    atMostOnce and callsOnlyInvoke and noDispatchOnRefusal and confirmedMatches and receiptsAreConfirmations and
    unknownNeverConfirms and unknownFreezes and unknownKeepsPending

  // The choices of `step` that no guard refuses at the current generation. Most
  // samples of `step` never pass the ten guards of an invocation, so the search
  // for a confirmed or dispatched one follows this part of it.
  action admitted: bool = {
    nondet kind = Set("install", "activate", "invoke").oneOf()
    nondet now = Set(100, 150, 199).oneOf()
    act({ ...base, kind: kind, gen: st.cur.gen, now: now, done: now })
  }

  // Deliberately false: Quint must find real counterexamples to these.
  val neverConfirmed = st.receipts == 0
  val neverUnknown = st.mode == "Ready"
  val neverStale = st.reason != "Stale"
  val neverDispatched = st.dispatches == 0

  // ---- reachable scenarios ----------------------------------------------------------

  run happy_run = initWith(0, 0).then(act({ ...base, kind: "install", rel: 1, gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160 }))
    .expect(safe and st.confirmed and st.reason == "None" and st.receipts == 1 and st.dispatches == 1 and eff == "Confirmed" and st.cur.gen == 2 and st.cur.state == "Active")
  run resolve_never_dispatches_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "resolve", gen: 2, now: 150 }))
    .expect(safe and st.reason == "None" and st.calls == 0 and st.dispatches == 0 and eff == "Resolved")
  run resolve_expired_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "resolve", gen: 2, now: 200 }))
    .expect(safe and st.reason == "Expired" and st.dispatches == 0)
  run resolve_cancelled_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "resolve", gen: 2, now: 150, cancel: "before" }))
    .expect(safe and st.reason == "Cancelled" and st.dispatches == 0)
  run stale_install_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 5 }))
    .expect(safe and st.reason == "Stale" and st.cur.state == "Absent" and st.cur.gen == 0)
  run stale_race_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "revoke", gen: 2 }))
    .then(act({ ...base, kind: "revoke", gen: 2 }))
    .expect(safe and st.reason == "Stale" and st.cur.gen == 3 and st.cur.state == "Revoked")
  run wrong_pin_change_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "revoke", gen: 2, pinok: false }))
    .expect(safe and st.reason == "Substituted" and st.cur.state == "Active" and st.cur.grant)
  run install_pin_mismatch_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0, newpinok: false }))
    .expect(safe and st.reason == "Substituted" and st.cur.state == "Absent")
  run install_over_installed_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "install", gen: 1 }))
    .expect(safe and st.reason == "Bad_State" and st.cur.gen == 1)
  run activate_twice_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "activate", gen: 2 }))
    .expect(safe and st.reason == "Bad_State")
  run revoke_inactive_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "revoke", gen: 1 }))
    .expect(safe and st.reason == "Bad_State")
  run remove_absent_run = initWith(0, 0).then(act({ ...base, kind: "remove", gen: 0 }))
    .expect(safe and st.reason == "Bad_State")
  run downgrade_after_remove_run = initWith(0, 0).then(act({ ...base, kind: "install", rel: 2, gen: 0 }))
    .then(act({ ...base, kind: "remove", gen: 1 }))
    .then(act({ ...base, kind: "install", rel: 1, gen: 2 }))
    .then(act({ ...base, kind: "install", rel: 2, gen: 2 }))
    .expect(safe and st.confirmed and st.cur.gen == 3 and st.cur.release == 2 and st.cur.floor == 2)
  run downgrade_refused_run = initWith(0, 0).then(act({ ...base, kind: "install", rel: 2, gen: 0 }))
    .then(act({ ...base, kind: "remove", gen: 1 }))
    .then(act({ ...base, kind: "install", rel: 1, gen: 2 }))
    .expect(safe and st.reason == "Downgrade" and st.cur.state == "Absent")
  run tombstone_floor_run = initWith(3, 2).then(act({ ...base, kind: "install", rel: 1, gen: 3 }))
    .expect(safe and st.reason == "Downgrade" and st.cur.gen == 3)
  run upgrade_not_newer_run = initWith(0, 0).then(act({ ...base, kind: "install", rel: 2, gen: 0 }))
    .then(act({ ...base, kind: "upgrade", rel: 2, gen: 1 }))
    .then(act({ ...base, kind: "upgrade", rel: 1, gen: 1 }))
    .expect(safe and st.reason == "Downgrade" and st.cur.release == 2)
  run upgrade_clears_grant_run = initWith(0, 0).then(act({ ...base, kind: "install", rel: 1, gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "upgrade", rel: 2, gen: 2 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160 }))
    .expect(safe and st.reason == "Not_Active" and st.cur.release == 2 and not(st.cur.grant) and st.dispatches == 0)
  run upgrade_pin_mismatch_run = initWith(0, 0).then(act({ ...base, kind: "install", rel: 1, gen: 0 }))
    .then(act({ ...base, kind: "upgrade", rel: 2, gen: 1, newpinok: false }))
    .expect(safe and st.reason == "Substituted" and st.cur.release == 1)
  run old_approval_cannot_follow_upgrade_run = initWith(0, 0).then(act({ ...base, kind: "install", rel: 1, gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "upgrade", rel: 2, gen: 2 }))
    .then(act({ ...base, kind: "activate", gen: 3 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160 }))
    .expect(safe and st.reason == "Stale" and st.dispatches == 0 and st.cur.gen == 4)
  run revoke_clears_grant_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "revoke", gen: 2 }))
    .then(act({ ...base, kind: "invoke", gen: 3, now: 150, done: 160 }))
    .expect(safe and st.reason == "Not_Active" and not(st.cur.grant) and st.dispatches == 0)
  run remove_clears_grant_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "remove", gen: 2 }))
    .then(act({ ...base, kind: "install", gen: 3 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160 }))
    .expect(safe and st.reason == "Not_Active" and st.cur.gen == 4 and not(st.cur.grant))
  run reactivate_after_revoke_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "revoke", gen: 2 }))
    .then(act({ ...base, kind: "activate", gen: 3, now: 300, expiry: 400 }))
    .then(act({ ...base, kind: "invoke", gen: 4, now: 350, done: 360 }))
    .expect(safe and st.confirmed and st.cur.gen == 4 and st.receipts == 1)
  run activate_expired_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1, now: 200, expiry: 200 }))
    .expect(safe and st.reason == "Expired" and st.cur.state == "Inactive")
  run activate_limit_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1, capok: false }))
    .expect(safe and st.reason == "Limit" and st.cur.state == "Inactive")
  run invoke_equal_expiry_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 200, done: 200 }))
    .expect(safe and st.reason == "Expired" and st.calls == 0 and st.dispatches == 0)
  run invoke_last_second_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 199, done: 199 }))
    .expect(safe and st.confirmed and st.reason == "None")
  run invoke_expiry_on_return_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 200 }))
    .expect(safe and st.reason == "Expired" and st.calls == 1 and not(st.confirmed) and st.receipts == 0 and eff == "Refused")
  run invoke_before_issue_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 99, done: 99 }))
    .expect(safe and st.reason == "Clock" and st.calls == 0)
  run invoke_wrong_owner_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, ownerok: false }))
    .expect(safe and st.reason == "Wrong_Owner" and st.dispatches == 0)
  run invoke_wrong_store_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, storeok: false }))
    .expect(safe and st.reason == "Wrong_Store" and st.dispatches == 0)
  run invoke_wrong_pin_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, pinok: false }))
    .expect(safe and st.reason == "Substituted" and st.dispatches == 0)
  run invoke_wrong_target_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, targetok: false }))
    .expect(safe and st.reason == "Target_Changed" and st.dispatches == 0)
  run invoke_stale_generation_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 1, now: 150, done: 160 }))
    .expect(safe and st.reason == "Stale" and st.dispatches == 0)
  run invoke_oversize_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, sizeok: false }))
    .expect(safe and st.reason == "Limit" and st.dispatches == 0)
  run invoke_inactive_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "invoke", gen: 1, now: 150, done: 160 }))
    .expect(safe and st.reason == "Not_Active" and st.dispatches == 0)
  run cancel_before_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, cancel: "before" }))
    .expect(safe and st.reason == "Cancelled" and st.dispatches == 0 and st.receipts == 0)
  run cancel_edge_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, cancel: "edge" }))
    .expect(safe and st.reason == "Cancelled" and st.dispatches == 0 and st.receipts == 0)
  run cancel_during_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, cancel: "during" }))
    .expect(safe and st.reason == "Cancelled" and st.calls == 1 and not(st.confirmed) and st.receipts == 0)
  run handler_fail_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, handler: "fail" }))
    .expect(safe and st.reason == "Handler" and st.calls == 1 and st.receipts == 0)
  run handler_limit_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, handler: "limit" }))
    .expect(safe and st.reason == "Limit" and st.calls == 1 and st.receipts == 0)
  run handler_alloc_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160, handler: "alloc" }))
    .expect(safe and st.reason == "Allocation" and st.calls == 1 and st.receipts == 0)
  run failed_publication_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0, publish: "failed" }))
    .expect(safe and st.reason == "IO" and st.cur.state == "Absent" and st.mode == "Ready" and not(st.confirmed))
  run unknown_publication_new_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0, publish: "ambiguous" }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "invoke", gen: 1, now: 150, done: 160 }))
    .then(act({ ...base, kind: "reopen", observed: "new" }))
    .expect(safe and st.mode == "Ready" and st.cur.state == "Inactive" and st.cur.gen == 1 and st.dispatches == 0 and eff == "Reopened")
  run unknown_publication_old_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0, publish: "ambiguous" }))
    .then(act({ ...base, kind: "reopen", observed: "old" }))
    .expect(safe and st.mode == "Ready" and st.cur.state == "Absent" and st.cur.gen == 0)
  run unknown_publication_other_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0, publish: "ambiguous" }))
    .then(act({ ...base, kind: "reopen", observed: "other" }))
    .expect(safe and st.mode == "Unknown" and st.reason == "Corrupt" and st.cur.state == "Absent")
  run unknown_blocks_invoke_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0 }))
    .then(act({ ...base, kind: "activate", gen: 1 }))
    .then(act({ ...base, kind: "revoke", gen: 2, publish: "ambiguous" }))
    .then(act({ ...base, kind: "invoke", gen: 2, now: 150, done: 160 }))
    .expect(safe and st.reason == "Unknown_Write" and st.mode == "Unknown" and st.cur.state == "Active" and st.dispatches == 0)
  run unknown_blocks_resolve_run = initWith(0, 0).then(act({ ...base, kind: "install", gen: 0, publish: "ambiguous" }))
    .then(act({ ...base, kind: "resolve", gen: 0, now: 150 }))
    .expect(safe and st.reason == "Unknown_Write")
  run reopen_when_ready_run = initWith(0, 0).then(act({ ...base, kind: "reopen", observed: "new" }))
    .expect(safe and st.reason == "Bad_State" and st.mode == "Ready")
  run noop_kind_run = initWith(0, 0).then(act({ ...base, kind: "noop" }))
    .expect(safe and eff == "None" and st.reason == "None")
}
