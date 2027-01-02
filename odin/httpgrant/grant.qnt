// Issue ledger of odin/httpgrant for workflow HTTP Turn grants.
//
// This model restates the contract of docs/migration/noko-workflow-http-grants.md
// and odin/httpgrant/design.md independently of the Odin code. It is small and
// pure. Each action takes its full input as one record, so a replay can feed the
// recorded input to the production entry points and compare the projection that
// follows every step. tests/httpgrant/itf.md lists the input and projection keys.
//
// Scale. Two logical keys stand for the run ledger. The declared production
// limits are named below and the invariants check them. Ledger_Full and the
// 64 entry bound are checked natively, because a model of 64 keys adds nothing.
// Names of results, reasons and states are the lowercased Odin enum spellings.
module Grant {
  pure val PROVIDERS = Set("cursor-api", "openai", "anthropic", "gemini", "openrouter")
  pure val KEYS = Set(1, 2)

  // Declared production limits.
  pure val MAX_ATTEMPTS = 64
  pure val MAX_RESULT = 4096
  pure val MAX_STREAM = 1048576
  pure val MAX_DEADLINE = 300000
  pure val U64 = 18446744073709551616
  // The absolute run end of the ordinary witnesses.
  pure val RUN_END = 1000000

  pure val OKS = Set("ok", "settled", "crashed")

  pure val BRANCHES = Set(
    "success", "status_429", "lost_response", "redeem_fail", "invalid_usage", "malformed_result",
    "cancel_before_send", "cancel_mid_stream", "crash_before_send", "crash_after_send"
  )

  type Inp = {
    label: str,
    key: int,
    provider: str,
    serial: int,
    epoch: int,
    gen: int,
    lease_gen: int,
    now: int,
    lease_end: int,
    deadline: int,
    result_bytes: int,
    stream_bytes: int,
    policy: bool,
    launcher: bool,
    workspace: bool,
    permission: bool,
    broker: bool,
    probe: bool,
    clock: bool,
    handle_ok: bool,
    lease_ok: bool,
    model_ok: bool,
    endpoint_ok: bool,
    route_same: bool,
    revoked: bool,
    revoke_pre: bool,
    preflight_ok: bool,
    later: int,
    stop_post: bool,
    usage: bool,
    branch: str
  }

  type E = {
    st: str,
    provider: str,
    owner: int,
    gen: int,
    serial: int,
    issues: int,
    holds: int,
    charges: int,
    redeems: int,
    posts: int,
    results: int,
    usage: int,
    start: int,
    end_ms: int,
    lease_end: int,
    pending: str,
    cause: str,
    stopped_seen: bool,
    unresolved: bool,
    uncertain: bool,
    published: bool,
    adm_known: bool,
    sample: Inp
  }

  type Led = {
    epoch: int,
    last_ms: int,
    run_end: int,
    closed: bool,
    serials: Set[int],
    entries: int -> E
  }

  type Obs = {
    kind: str,
    label: str,
    inp: Inp,
    key: int,
    arg: int,
    res: str,
    why: str,
    deny: str,
    prev_ms: int,
    prev_state: str,
    prev_pending: str,
    prev_sum: int
  }

  type G = { res: str, why: str, deny: str, tick: bool }
  type D = { v: G, e: E, res: str }

  var led: Led
  var obs: Obs

  pure def base(label: str, k: int, p: str): Inp = {
    label: label, key: k, provider: p, serial: k, epoch: 1, gen: 3, lease_gen: 3,
    now: 10, lease_end: 50, deadline: 20, result_bytes: 4096, stream_bytes: 8192,
    policy: true, launcher: true, workspace: true, permission: true, broker: true,
    probe: true, clock: true, handle_ok: true, lease_ok: true, model_ok: true,
    endpoint_ok: true, route_same: true, revoked: false, revoke_pre: false,
    preflight_ok: true, later: 15, stop_post: false, usage: true, branch: "success"
  }

  pure val INP0: Inp = base("none", 0, "openai")

  // The same offer presented again at dispatch, a little later on the shared clock.
  pure def dsp(label: str, k: int, p: str): Inp = { ...base(label, k, p), now: 12 }

  pure val E0: E = {
    st: "empty", provider: "none", owner: 0, gen: 0, serial: 0, issues: 0, holds: 0, charges: 0,
    redeems: 0, posts: 0, results: 0, usage: 0, start: 0, end_ms: 0, lease_end: 0, pending: "none",
    cause: "none", stopped_seen: false, unresolved: false, uncertain: false, published: false,
    adm_known: false, sample: INP0
  }

  pure def imin(a: int, b: int): int = if (a < b) a else b

  pure def mkG(r: str, w: str, d: str, t: bool): G = { res: r, why: w, deny: d, tick: t }
  pure def mkD(v: G, e: E, r: str): D = { v: v, e: e, res: r }

  pure def ent(l: Led, k: int): E = if (l.entries.keys().contains(k)) l.entries.get(k) else E0
  pure def used(l: Led): Set[int] = KEYS.filter(k => ent(l, k).st != "empty")
  pure def sum_of(e: E): int = e.issues + e.holds + e.charges + e.redeems + e.posts + e.results + e.usage
  pure def live(e: E): bool = e.st == "issued" or e.st == "held" or e.st == "dispatched"

  // A revoked probe must not hide that the key was already used or fenced. Such a
  // key answers as existing; only an empty or merely issued key answers revoked.
  // This is the stated intent of check_authority.
  pure def revoked_gate(e: E): G =
    if (e.st != "empty" and e.st != "issued") mkG(if (e.st == "fenced" or e.unresolved) "fenced" else "duplicate", "none", "key", true)
    else mkG("revoked", "none", "revoked", true)

  // Checks that need the whole binding, in the order of check_authority. The first
  // failing check decides. A reading of the clock is kept once it is accepted.
  pure def gate(i: Inp, l: Led): G =
    if (i.serial <= 0 or i.gen <= 0 or i.epoch <= 0 or not(KEYS.contains(i.key))) mkG("invalid", "none", "identity", false)
    else if (not(PROVIDERS.contains(i.provider))) mkG("denied", "unsupported_transport", "transport", false)
    else if (not(i.probe)) mkG("missing_authority", "none", "probe", false)
    else if (not(i.broker)) mkG("missing_authority", "none", "broker", false)
    else if (not(i.clock)) mkG("missing_authority", "none", "clock", false)
    else if (not(i.handle_ok)) mkG("missing_authority", "none", "handle", false)
    else if (i.now < l.last_ms) mkG("expired", "none", "clock_back", false)
    else if (i.now >= l.run_end) mkG("expired", "none", "run_end", true)
    else if (i.revoked) revoked_gate(ent(l, i.key))
    else if (not(i.lease_ok)) mkG("stale", "none", "lease", true)
    else if (not(i.model_ok)) mkG("stale", "none", "model", true)
    else if (not(i.endpoint_ok)) mkG("stale", "none", "endpoint", true)
    else if (i.gen != i.lease_gen) mkG("stale", "none", "generation", true)
    else if (i.lease_end <= i.now) mkG("expired", "none", "lease_end", true)
    else mkG("ok", "none", "none", true)

  // The deadline is the earliest of the request, the run and the lease. Zero stays zero.
  pure def clamp(i: Inp, l: Led): int =
    if (i.deadline == 0) 0 else imin(i.deadline, imin(l.run_end - i.now, i.lease_end - i.now))

  pure def resolve_class(i: Inp, dl: int): str =
    if (not(i.policy)) "policy"
    else if (not(i.launcher)) "launcher"
    else if (not(i.workspace)) "workspace"
    else if (not(i.permission)) "permission"
    else if (dl <= 0 or dl > MAX_DEADLINE) "deadline"
    else if (i.result_bytes > MAX_RESULT) "result_cap"
    else if (2 * i.result_bytes > i.stream_bytes) "stream_ratio"
    else if (i.stream_bytes > MAX_STREAM) "stream_cap"
    else "none"

  pure def existing(e: E): str = if (e.st == "fenced" or e.unresolved) "fenced" else "duplicate"

  pure def issue_tail(i: Inp, l: Led): G = {
    val rc = resolve_class(i, clamp(i, l))
    val e = ent(l, i.key)
    if (rc != "none") mkG("denied", "denied", rc, true)
    else if (l.closed) mkG("closed", "none", "closed", true)
    else if (i.epoch != l.epoch) mkG("stale", "none", "epoch", true)
    else if (e.st != "empty") mkG(existing(e), "none", "key", true)
    else if (l.serials.contains(i.serial)) mkG("duplicate", "none", "serial", true)
    else if (used(l).size() >= MAX_ATTEMPTS) mkG("ledger_full", "none", "full", true)
    else mkG("ok", "none", "none", true)
  }

  pure def issue_verdict(i: Inp, l: Led): G = {
    val g = gate(i, l)
    if (g.res != "ok") g else issue_tail(i, l)
  }

  pure def issued_entry(i: Inp, l: Led): E = {
    ...E0, st: "issued", provider: i.provider, owner: i.epoch, gen: i.gen, serial: i.serial,
    issues: 1, start: i.now, end_ms: i.now + clamp(i, l), lease_end: i.lease_end,
    adm_known: true, sample: i
  }

  pure def tick(l: Led, v: G, i: Inp): Led = if (v.tick) { ...l, last_ms: i.now } else l

  pure def issue_next(i: Inp, l: Led): Led = {
    val v = issue_verdict(i, l)
    val l1 = tick(l, v, i)
    if (v.res == "ok") {
      ...l1, serials: l1.serials.union(Set(i.serial)),
      entries: l1.entries.set(i.key, issued_entry(i, l))
    } else l1
  }

  // The reservation checks, in the order of reserve. The actual request is resolved
  // again against the limits kept at issue.
  pure def dispatch_verdict(i: Inp, l: Led): G = {
    val g = gate(i, l)
    val e = ent(l, i.key)
    val rc = resolve_class({ ...i, result_bytes: e.sample.result_bytes, stream_bytes: e.sample.stream_bytes }, e.end_ms - e.start)
    if (g.res != "ok") g
    else if (l.closed) mkG("closed", "none", "closed", true)
    else if (i.epoch != l.epoch) mkG("stale", "none", "epoch", true)
    else if (e.st == "empty") mkG("invalid", "none", "missing", true)
    else if (e.st != "issued") mkG(existing(e), "none", "key", true)
    else if (i.serial != e.serial or i.gen != e.gen or i.epoch != e.owner) mkG("stale", "none", "identity", true)
    else if (i.now < e.start or i.now >= e.end_ms) mkG("expired", "none", "budget", true)
    else if (rc != "none") mkG("denied", "denied", rc, true)
    // The provider is part of the route, not of the identity, so a changed
    // provider is only noticed after the budget check, as in reserve.
    else if (not(i.route_same) or i.provider != e.provider) mkG("stale", "none", "route", true)
    else mkG("ok", "none", "none", true)
  }

  pure def fin(e: E, st: str, rd: int, po: int, re: int, us: int, un: bool, ce: bool, pub: bool, cause: str, seen: bool): E = {
    ...e, st: st, redeems: rd, posts: po, results: re, usage: us, unresolved: un,
    uncertain: ce, published: pub, cause: cause, stopped_seen: e.stopped_seen or seen
  }

  // What follows the charge. Every settled branch is a charged attempt. A stop
  // after the charge is unresolved. A late stop publishes nothing.
  pure def succeed(e: E, i: Inp): E =
    if (i.stop_post) fin(e, "settled", 1, 1, 0, 0, true, false, false, "revoked", true)
    else fin(e, "settled", 1, 1, 1, if (i.usage) 1 else 0, false, false, true, "none", false)

  pure def post_charge(e: E, i: Inp): E =
    if (i.branch == "success") succeed(e, i)
    else if (i.branch == "status_429") fin(e, "settled", 1, 1, 0, 0, true, false, false, "status", false)
    else if (i.branch == "lost_response") fin(e, "settled", 1, 1, 0, 0, true, true, false, "lost", false)
    else if (i.branch == "redeem_fail") fin(e, "settled", 1, 0, 0, 0, true, false, false, "redeem", false)
    else if (i.branch == "invalid_usage") fin(e, "settled", 1, 1, 0, 0, false, false, false, "invalid_usage", false)
    else if (i.branch == "malformed_result") fin(e, "settled", 1, 1, 0, 0, false, false, false, "invalid_result", false)
    else if (i.branch == "cancel_before_send") fin(e, "settled", 1, 0, 0, 0, true, false, false, "cancelled", true)
    else if (i.branch == "cancel_mid_stream") fin(e, "settled", 1, 1, 0, 0, true, true, false, "cancelled", true)
    else if (i.branch == "crash_before_send") fin(e, "dispatched", 0, 0, 0, 0, true, false, false, "none", false)
    else fin(e, "dispatched", 1, 1, 0, 0, true, true, false, "none", false)

  // A held attempt that never charged spends its grant. No external work was done.
  pure def settle_uncharged(h: E, pend: str, cause: str, seen: bool): E =
    { ...h, st: "settled", pending: pend, cause: cause, stopped_seen: seen }

  pure def charge(h: E): E = { ...h, st: "dispatched", charges: 1, unresolved: true }

  pure def dispatch_core(i: Inp, l: Led): D = {
    val v = dispatch_verdict(i, l)
    val e = ent(l, i.key)
    val h = { ...e, st: "held", holds: 1 }
    val pend = if (e.pending == "revoked" or i.revoke_pre) "revoked" else e.pending
    val timed = i.later >= e.end_ms
    val cause = if (pend != "none") pend else "timeout"
    val c = post_charge(charge(h), i)
    if (v.res != "ok") mkD(v, e, v.res)
    else if (pend != "none" or timed) mkD(v, settle_uncharged(h, pend, cause, true), "settled")
    else if (not(i.preflight_ok)) mkD(v, settle_uncharged(h, "none", "permission_denied", false), "settled")
    else mkD(v, c, if (c.st == "dispatched") "crashed" else "settled")
  }

  pure def dispatch_next(i: Inp, l: Led): Led = {
    val d = dispatch_core(i, l)
    val l1 = tick(l, d.v, i)
    if (d.v.res == "ok") { ...l1, entries: l1.entries.set(i.key, d.e) } else l1
  }

  pure def mk_obs(kind: str, label: str, i: Inp, k: int, arg: int, res: str, why: str, deny: str, l: Led): Obs = {
    kind: kind, label: label, inp: i, key: k, arg: arg, res: res, why: why, deny: deny,
    prev_ms: l.last_ms, prev_state: ent(l, k).st, prev_pending: ent(l, k).pending, prev_sum: sum_of(ent(l, k))
  }

  action init_with(run_end: int): bool = all {
    led' = { epoch: 1, last_ms: 0, run_end: run_end, closed: false, serials: Set(), entries: KEYS.mapBy(k => E0) },
    obs' = mk_obs("init", "init", INP0, 0, run_end, "ok", "none", "none", { epoch: 1, last_ms: 0, run_end: run_end, closed: false, serials: Set(), entries: KEYS.mapBy(k => E0) })
  }

  action init = init_with(RUN_END)

  action issue_act(i: Inp): bool = {
    val v = issue_verdict(i, led)
    all {
      led' = issue_next(i, led),
      obs' = mk_obs("issue", i.label, i, i.key, i.serial, v.res, v.why, v.deny, led)
    }
  }

  action dispatch_act(i: Inp): bool = {
    val d = dispatch_core(i, led)
    all {
      led' = dispatch_next(i, led),
      obs' = mk_obs("dispatch", i.label, i, i.key, i.serial, d.res, d.v.why, d.v.deny, led)
    }
  }

  // Latches revocation or cancellation of one live attempt. Both flags are sticky
  // and sampled in the fixed priority of agentpolicy.control_sample_flags: revoked
  // outranks cancelled whatever the order in which they were latched.
  action stop_act(kind: str, label: str, k: int): bool = {
    val e = ent(led, k)
    val ok = live(e)
    val cause = if (kind == "revoke") "revoked" else "cancelled"
    val pend = if (e.pending == "revoked") "revoked" else cause
    all {
      led' = if (ok) { ...led, entries: led.entries.set(k, { ...e, pending: pend }) } else led,
      obs' = mk_obs(kind, label, INP0, k, 0, if (ok) "ok" else "false", "none", "none", led)
    }
  }

  action revoke_act(label: str, k: int): bool = stop_act("revoke", label, k)
  action cancel_act(label: str, k: int): bool = stop_act("cancel", label, k)

  // Ends the run. No further issue or begin is accepted and every live attempt is revoked.
  action terminate_act(label: str): bool = {
    val n = used(led).filter(k => live(ent(led, k))).size()
    all {
      led' = {
        ...led, closed: true,
        entries: led.entries.keys().mapBy(k => if (live(ent(led, k))) { ...ent(led, k), pending: "revoked" } else ent(led, k))
      },
      obs' = mk_obs("terminate", label, INP0, 0, n, "ok", "none", "none", led)
    }
  }

  // A new owner. The epoch only grows and a closed run refuses it.
  action adopt_act(label: str, epoch: int): bool = {
    val ok = not(led.closed) and epoch > led.epoch
    all {
      led' = if (ok) { ...led, epoch: epoch } else led,
      obs' = mk_obs("adopt", label, INP0, 0, epoch, if (ok) "ok" else "false", "none", "none", led)
    }
  }

  // A durable Dispatch without a conclusive settlement is recovered. The key is
  // fenced as charged, unresolved and uncertain. An existing key is a duplicate.
  action fence_act(label: str, k: int, serial: int): bool = {
    val e = ent(led, k)
    val bad = serial <= 0 or not(KEYS.contains(k))
    val res = if (bad) "invalid" else if (e.st != "empty" or led.serials.contains(serial)) "duplicate" else "ok"
    val f = { ...E0, st: "fenced", serial: serial, issues: 1, holds: 1, charges: 1, unresolved: true, uncertain: true }
    all {
      led' = if (res == "ok") { ...led, serials: led.serials.union(Set(serial)), entries: led.entries.set(k, f) } else led,
      obs' = mk_obs("fence", label, INP0, k, serial, res, "none", "none", led)
    }
  }

  pure def refence(e: E): E =
    if (e.st == "empty") e
    else { ...e, st: "fenced", pending: "none", unresolved: true, uncertain: true, published: false }

  // Restart. A new owner opens a fresh ledger. Every key that was not empty is
  // fenced and no result or usage is rebuilt. Counts stay cumulative on the harness side.
  action reopen_act(label: str): bool = all {
    led' = {
      epoch: led.epoch + 1, last_ms: 0, run_end: led.run_end, closed: false, serials: led.serials,
      entries: led.entries.keys().mapBy(k => refence(ent(led, k)))
    },
    obs' = mk_obs("reopen", label, INP0, 0, led.epoch + 1, "ok", "none", "none", led)
  }

  // One named fault changes one field of an otherwise admissible input.
  pure def apply_fault(i: Inp, f: str, l: Led): Inp =
    if (f == "workspace") { ...i, workspace: false }
    else if (f == "policy") { ...i, policy: false }
    else if (f == "launcher") { ...i, launcher: false }
    else if (f == "permission") { ...i, permission: false }
    else if (f == "broker") { ...i, broker: false }
    else if (f == "probe") { ...i, probe: false }
    else if (f == "clock") { ...i, clock: false }
    else if (f == "handle") { ...i, handle_ok: false }
    else if (f == "lease") { ...i, lease_ok: false }
    else if (f == "model") { ...i, model_ok: false }
    else if (f == "endpoint") { ...i, endpoint_ok: false }
    else if (f == "generation") { ...i, lease_gen: i.gen + 1 }
    else if (f == "revoked") { ...i, revoked: true }
    else if (f == "lease_end_eq") { ...i, lease_end: i.now }
    else if (f == "run_end_eq") { ...i, now: l.run_end }
    else if (f == "clock_back") { ...i, now: if (l.last_ms > 0) l.last_ms - 1 else 0 }
    else if (f == "clock_max") { ...i, now: U64 - 1 }
    else if (f == "result_cap") { ...i, result_bytes: MAX_RESULT + 1, stream_bytes: 2 * (MAX_RESULT + 1) }
    else if (f == "result_raw") { ...i, result_bytes: 65536, stream_bytes: 65536 }
    else if (f == "stream_ratio") { ...i, stream_bytes: 2 * i.result_bytes - 1 }
    else if (f == "stream_cap") { ...i, stream_bytes: MAX_STREAM + 1 }
    else if (f == "deadline_zero") { ...i, deadline: 0 }
    else if (f == "deadline_cap") { ...i, deadline: MAX_DEADLINE + 1, lease_end: sat_u64(i.now + 2 * MAX_DEADLINE) }
    else if (f == "local_provider") { ...i, provider: "claude-code" }
    else if (f == "bad_serial") { ...i, serial: 0 }
    else if (f == "bad_generation") { ...i, gen: 0 }
    else if (f == "old_owner") { ...i, epoch: if (l.epoch > 1) l.epoch - 1 else 0 }
    else if (f == "route_changed") { ...i, route_same: false }
    else if (f == "revoke_pre") { ...i, revoke_pre: true }
    else if (f == "preflight") { ...i, preflight_ok: false }
    else if (f == "expire_later") { ...i, later: sat_u64(i.now + 100) }
    else if (f == "stop_post") { ...i, stop_post: true }
    else i

  // Derived synthetic clock samples saturate at the largest u64 value instead of
  // leaving the fixed width the decoder accepts.
  pure def sat_u64(x: int): int = if (x < U64) x else U64 - 1

  pure val FAULTS = Set(
    "workspace", "policy", "launcher", "permission", "broker", "probe", "clock", "handle", "lease", "model",
    "endpoint", "generation", "revoked", "lease_end_eq", "run_end_eq", "clock_back", "clock_max", "result_cap",
    "result_raw", "stream_ratio", "stream_cap", "deadline_zero", "deadline_cap", "local_provider", "bad_serial",
    "bad_generation", "old_owner", "route_changed", "revoke_pre", "preflight", "expire_later", "stop_post"
  )

  // Seeded random step. Faults are applied about four times in ten.
  action step = {
    nondet pick = 0.to(19).oneOf()
    nondet k = KEYS.oneOf()
    nondet p = PROVIDERS.oneOf()
    nondet ser = 1.to(4).oneOf()
    nondet dn = 0.to(3).oneOf()
    nondet fpick = 0.to(9).oneOf()
    nondet fault = FAULTS.oneOf()
    nondet br = BRANCHES.oneOf()
    nondet u = Set(false, true).oneOf()
    nondet bump = 1.to(2).oneOf()
    val f = if (fpick < 6) "none" else fault
    // A clock reading and its derived lease end and second reading stay below the
    // fixed width. After a maximal reading later steps are refused as clock_back
    // instead of leaving the u64 range that inv_width and the decoder declare.
    val next_ms = led.last_ms + dn + 1
    val now = if (next_ms < U64 - 60) next_ms else U64 - 60
    val b0 = { ...base("step", k, p), serial: if (fpick < 6) k else ser, epoch: led.epoch, now: now, lease_end: sat_u64(now + 40), later: sat_u64(now + 5), branch: br, usage: u }
    val i = apply_fault(b0, f, led)
    any {
      all { pick < 7, issue_act(i) },
      all { pick >= 7 and pick < 14, dispatch_act(i) },
      all { pick == 14, revoke_act("step", k) },
      all { pick == 15, cancel_act("step", k) },
      all { pick == 16, fence_act("step", k, ser) },
      all { pick == 17, reopen_act("step") },
      all { pick == 18, adopt_act("step", led.epoch + bump) },
      all { pick == 19, terminate_act("step") }
    }
  }

  // Invariants. Each is named and part of safe.
  pure def e_counts(e: E): bool =
    e.posts <= e.charges and e.charges <= e.holds and e.holds <= e.issues and e.issues <= 1 and
    e.redeems <= e.charges and e.posts <= e.redeems and e.results <= e.posts and
    e.usage <= e.results and e.results <= 1 and e.posts <= 1 and e.redeems <= 1

  // One issue, at most one hold, charge and POST per key. Nothing is ever lowered by a step.
  val inv_counts = KEYS.forall(k => e_counts(ent(led, k)))

  // An unissued key has no effect at all.
  val inv_unissued = KEYS.forall(k => ent(led, k).issues == 0 implies (ent(led, k).st == "empty" and sum_of(ent(led, k)) == 0))

  pure def spec_ok(s: Inp): bool =
    s.policy and s.launcher and s.workspace and s.permission and s.broker and s.probe and s.clock and
    s.handle_ok and s.lease_ok and s.model_ok and s.endpoint_ok and s.gen == s.lease_gen and not(s.revoked) and
    s.gen > 0 and s.serial > 0 and s.epoch > 0 and PROVIDERS.contains(s.provider) and s.deadline > 0 and
    s.now < s.lease_end and s.result_bytes <= MAX_RESULT and 2 * s.result_bytes <= s.stream_bytes and
    s.stream_bytes <= MAX_STREAM

  // An issued key holds an admitted sample, so every authority and the live binding held at issue.
  val inv_admitted = KEYS.forall(k => (ent(led, k).adm_known and ent(led, k).issues == 1) implies spec_ok(ent(led, k).sample))

  pure def budget_ok(e: E, run_end: int): bool =
    e.start == e.sample.now and e.start < e.end_ms and e.end_ms <= run_end and e.end_ms <= e.lease_end and
    e.end_ms < U64 and e.end_ms - e.start <= MAX_DEADLINE and e.end_ms - e.start <= e.sample.deadline and
    e.start < run_end

  // One absolute end, never later than the run, the lease or the granted duration.
  val inv_budget = KEYS.forall(k => (ent(led, k).adm_known and ent(led, k).issues == 1) implies budget_ok(ent(led, k), led.run_end))

  pure def e_unresolved(e: E): bool =
    (e.st == "dispatched" implies (e.unresolved and e.charges == 1)) and
    (e.st == "fenced" implies (e.unresolved and e.uncertain)) and
    ((e.charges == 1 and e.st != "settled") implies e.unresolved) and
    (e.uncertain implies e.unresolved) and
    (e.unresolved implies not(e.published)) and
    ((e.st == "issued" or e.st == "held") implies (e.charges == 0 and not(e.unresolved) and not(e.uncertain)))

  // A charged attempt without conclusive settlement stays unresolved, and so does a fenced one.
  val inv_unresolved = KEYS.forall(k => e_unresolved(ent(led, k)))

  pure def e_publish(e: E): bool =
    (e.published implies (e.st == "settled" and e.results == 1 and e.charges == 1 and not(e.unresolved) and not(e.stopped_seen))) and
    (e.usage == 1 implies e.results == 1)

  // Nothing is published after a stop and usage needs a result.
  val inv_publish = KEYS.forall(k => e_publish(ent(led, k)))

  // Every serial names one key.
  val inv_serials = led.serials == used(led).map(k => ent(led, k).serial) and used(led).size() <= MAX_ATTEMPTS and
    KEYS.forall(a => KEYS.forall(b => (a != b and used(led).contains(a) and used(led).contains(b)) implies ent(led, a).serial != ent(led, b).serial))

  pure def e_width(e: E): bool = e.end_ms < U64 and e.lease_end < U64 and e.owner >= 0

  val inv_width = led.run_end < U64 and led.last_ms < U64 and KEYS.forall(k => e_width(ent(led, k)))

  val inv_owner = KEYS.forall(k => ent(led, k).st != "empty" implies (ent(led, k).owner <= led.epoch))

  // A step that did not succeed leaves the key as it was.
  val inv_denied_unchanged = ((obs.kind == "issue" or obs.kind == "dispatch") and not(OKS.contains(obs.res))) implies
    (ent(led, obs.key).st == obs.prev_state and sum_of(ent(led, obs.key)) == obs.prev_sum and ent(led, obs.key).pending == obs.prev_pending)

  // Issue needs a fresh key and the current owner. Dispatch needs the current owner and a live budget.
  val inv_step_authority = ((obs.kind == "issue" or obs.kind == "dispatch") and OKS.contains(obs.res)) implies
    (obs.inp.epoch == led.epoch and obs.inp.now < led.run_end and obs.inp.now < obs.inp.lease_end and obs.inp.now >= obs.prev_ms and
     obs.inp.now < U64 and (obs.kind == "issue" implies obs.prev_state == "empty"))

  // A dispatch that sees a stop before the charge spends the grant uncharged and never POSTs.
  val inv_stop_before_charge = (obs.kind == "dispatch" and OKS.contains(obs.res) and obs.prev_pending != "none") implies
    (ent(led, obs.key).charges == 0 and ent(led, obs.key).posts == 0 and not(ent(led, obs.key).published))

  // The ledger clock never runs backwards, except in a fresh ledger after reopen.
  val inv_clock = obs.kind == "reopen" or led.last_ms >= obs.prev_ms

  val safe = inv_counts and inv_unissued and inv_admitted and inv_budget and inv_unresolved and inv_publish and
    inv_serials and inv_width and inv_owner and inv_denied_unchanged and inv_step_authority and
    inv_stop_before_charge and inv_clock

  // Directed runs. Each is replayed through the production entry points.

  // One success per provider, through issue and dispatch.
  run success_cursor_api_run = init.then(issue_act(base("i", 1, "cursor-api"))).then(dispatch_act(dsp("d", 1, "cursor-api")))
  run success_openai_run = init.then(issue_act(base("i", 1, "openai"))).then(dispatch_act(dsp("d", 1, "openai")))
  run success_anthropic_run = init.then(issue_act(base("i", 1, "anthropic"))).then(dispatch_act(dsp("d", 1, "anthropic")))
  run success_gemini_run = init.then(issue_act(base("i", 1, "gemini"))).then(dispatch_act(dsp("d", 1, "gemini")))
  run success_openrouter_run = init.then(issue_act(base("i", 1, "openrouter"))).then(dispatch_act(dsp("d", 1, "openrouter")))
  // A success without usage, as Cursor may report, and a success that is retried after.
  run success_no_usage_run = init.then(issue_act(base("i", 1, "cursor-api"))).then(dispatch_act({ ...dsp("d", 1, "cursor-api"), usage: false })).then(issue_act({ ...base("retry", 1, "cursor-api"), serial: 9 })).then(dispatch_act(dsp("again", 1, "cursor-api")))
  // Two keys are independent.
  run two_keys_run = init.then(issue_act(base("i1", 1, "openai"))).then(issue_act(base("i2", 2, "gemini"))).then(dispatch_act(dsp("d2", 2, "gemini"))).then(dispatch_act(dsp("d1", 1, "openai")))
  // Competing issue. A second serial, slot or owner never reopens the key.
  run competing_issue_run = init.then(issue_act(base("first", 1, "openai"))).then(issue_act({ ...base("second", 1, "openai"), serial: 9, gen: 4, lease_gen: 4 })).then(adopt_act("owner", 2)).then(issue_act({ ...base("old", 1, "openai"), serial: 10 })).then(issue_act({ ...base("new", 1, "openai"), serial: 11, epoch: 2 })).then(dispatch_act({ ...dsp("dsp", 1, "openai"), epoch: 2, serial: 11 }))
  run serial_reuse_run = init.then(issue_act(base("first", 1, "openai"))).then(issue_act({ ...base("reuse", 2, "gemini"), serial: 1 })).then(issue_act(base("fresh", 2, "gemini")))
  run competing_after_charge_run = init.then(issue_act(base("first", 1, "anthropic"))).then(dispatch_act({ ...dsp("crash", 1, "anthropic"), branch: "crash_after_send" })).then(issue_act({ ...base("second", 1, "anthropic"), serial: 9 })).then(dispatch_act(dsp("again", 1, "anthropic")))
  // Uncertain restart. Reopen fences the key, nothing is rebuilt, nothing is retried.
  run uncertain_restart_run = init.then(issue_act(base("first", 1, "openrouter"))).then(dispatch_act({ ...dsp("crash", 1, "openrouter"), branch: "crash_after_send" })).then(reopen_act("restart")).then(issue_act({ ...base("retry", 1, "openrouter"), serial: 9, epoch: 2 })).then(dispatch_act({ ...dsp("again", 1, "openrouter"), serial: 9, epoch: 2 })).then(reopen_act("twice")).then(issue_act({ ...base("retry2", 1, "openrouter"), serial: 10, epoch: 3 }))
  run restart_before_send_run = init.then(issue_act(base("first", 1, "gemini"))).then(dispatch_act({ ...dsp("crash", 1, "gemini"), branch: "crash_before_send" })).then(reopen_act("restart")).then(issue_act({ ...base("retry", 1, "gemini"), serial: 9, epoch: 2 }))
  run restart_after_issue_run = init.then(issue_act(base("first", 1, "cursor-api"))).then(reopen_act("restart")).then(issue_act({ ...base("retry", 1, "cursor-api"), serial: 9, epoch: 2 })).then(issue_act({ ...base("other", 2, "cursor-api"), serial: 10, epoch: 2 }))
  run restart_after_settle_run = init.then(issue_act(base("first", 1, "openai"))).then(dispatch_act(dsp("done", 1, "openai"))).then(reopen_act("restart")).then(issue_act({ ...base("retry", 1, "openai"), serial: 9, epoch: 2 }))
  run commit_loss_run = init.then(fence_act("lost", 1, 1)).then(issue_act({ ...base("retry", 1, "openai"), serial: 2 })).then(fence_act("again", 1, 3)).then(fence_act("bad", 2, 0)).then(issue_act({ ...base("other", 2, "openai"), serial: 4 }))
  // Failures. Each failed attempt settles once, and a retry is refused.
  run failure_status_run = init.then(issue_act(base("i", 1, "openai"))).then(dispatch_act({ ...dsp("d", 1, "openai"), branch: "status_429" })).then(issue_act({ ...base("retry", 1, "openai"), serial: 9 }))
  run failure_lost_response_run = init.then(issue_act(base("i", 1, "anthropic"))).then(dispatch_act({ ...dsp("d", 1, "anthropic"), branch: "lost_response" })).then(issue_act({ ...base("retry", 1, "anthropic"), serial: 9 }))
  run failure_redeem_run = init.then(issue_act(base("i", 1, "gemini"))).then(dispatch_act({ ...dsp("d", 1, "gemini"), branch: "redeem_fail" })).then(dispatch_act(dsp("again", 1, "gemini")))
  run failure_invalid_usage_run = init.then(issue_act(base("i", 1, "openrouter"))).then(dispatch_act({ ...dsp("d", 1, "openrouter"), branch: "invalid_usage" })).then(issue_act({ ...base("retry", 1, "openrouter"), serial: 9 }))
  run failure_malformed_result_run = init.then(issue_act(base("i", 1, "cursor-api"))).then(dispatch_act({ ...dsp("d", 1, "cursor-api"), branch: "malformed_result" })).then(issue_act({ ...base("retry", 1, "cursor-api"), serial: 9 }))
  run failure_cancel_before_send_run = init.then(issue_act(base("i", 1, "openai"))).then(dispatch_act({ ...dsp("d", 1, "openai"), branch: "cancel_before_send" })).then(issue_act({ ...base("retry", 1, "openai"), serial: 9 }))
  run failure_cancel_mid_stream_run = init.then(issue_act(base("i", 1, "anthropic"))).then(dispatch_act({ ...dsp("d", 1, "anthropic"), branch: "cancel_mid_stream" })).then(issue_act({ ...base("retry", 1, "anthropic"), serial: 9 }))
  run failure_stop_after_result_run = init.then(issue_act(base("i", 1, "gemini"))).then(dispatch_act({ ...dsp("d", 1, "gemini"), stop_post: true })).then(issue_act({ ...base("retry", 1, "gemini"), serial: 9 }))
  // Stops. Revoke, cancel, close, equality of time and a failed binding spend the grant uncharged.
  run revoke_before_dispatch_run = init.then(issue_act(base("i", 1, "openai"))).then(revoke_act("stop", 1)).then(dispatch_act(dsp("d", 1, "openai"))).then(issue_act({ ...base("retry", 1, "openai"), serial: 9 }))
  run cancel_before_dispatch_run = init.then(issue_act(base("i", 1, "gemini"))).then(cancel_act("stop", 1)).then(dispatch_act(dsp("d", 1, "gemini")))
  run terminate_run = init.then(issue_act(base("i", 1, "openrouter"))).then(terminate_act("end")).then(dispatch_act(dsp("d", 1, "openrouter"))).then(issue_act(base("late", 2, "openrouter")))
  run revoke_probe_run = init.then(issue_act(base("i", 1, "anthropic"))).then(dispatch_act({ ...dsp("d", 1, "anthropic"), revoke_pre: true }))
  run expire_equal_run = init.then(issue_act(base("i", 1, "cursor-api"))).then(dispatch_act({ ...dsp("d", 1, "cursor-api"), later: 30 }))
  run expire_before_run = init.then(issue_act(base("i", 1, "cursor-api"))).then(dispatch_act({ ...dsp("d", 1, "cursor-api"), later: 29 }))
  run preflight_refused_run = init.then(issue_act(base("i", 1, "openai"))).then(dispatch_act({ ...dsp("d", 1, "openai"), preflight_ok: false }))
  run stop_no_effect_run = init.then(issue_act(base("i", 1, "openai"))).then(revoke_act("late", 2)).then(cancel_act("late", 2))
  run adopt_run = init.then(adopt_act("same", 1)).then(adopt_act("next", 2)).then(adopt_act("back", 1)).then(issue_act(base("old", 1, "openai"))).then(issue_act({ ...base("new", 1, "openai"), epoch: 2 }))
  // Replay divergences found by seeds 12345, 20260101 and 7, kept as minimal witnesses.
  // Revoked outranks cancelled whatever the latching order (seed-12345-7, -10, -12).
  run cancel_then_revoke_run = init.then(issue_act(base("i", 1, "openai"))).then(cancel_act("first", 1)).then(revoke_act("second", 1)).then(dispatch_act(dsp("d", 1, "openai")))
  run cancel_then_terminate_run = init.then(issue_act(base("i", 2, "gemini"))).then(cancel_act("first", 2)).then(terminate_act("end")).then(dispatch_act(dsp("d", 2, "gemini")))
  // A pre-charge revoke probe outranks a latched cancel (production live_ok latches control_revoke first).
  run cancel_then_revoke_pre_run = init.then(issue_act(base("i", 1, "openai"))).then(cancel_act("first", 1)).then(dispatch_act({ ...dsp("d", 1, "openai"), revoke_pre: true }))
  // A revoked probe on a used key answers as the existing key (seed-12345-13, -2).
  run revoked_probe_used_key_run = init.then(issue_act(base("i", 1, "openai"))).then(dispatch_act(dsp("d", 1, "openai"))).then(dispatch_act({ ...dsp("again", 1, "openai"), revoked: true })).then(issue_act({ ...base("dup", 1, "openai"), serial: 9, revoked: true }))
  run revoked_probe_fenced_key_run = init.then(fence_act("durable", 1, 1)).then(issue_act({ ...base("late", 1, "openai"), serial: 9, revoked: true }))
  run revoked_probe_issued_key_run = init.then(issue_act(base("i", 1, "openai"))).then(dispatch_act({ ...dsp("d", 1, "openai"), revoked: true }))
  // The provider belongs to the route, so the budget is checked first (seed-12345-17).
  run provider_changed_run = init.then(issue_act(base("i", 1, "openai"))).then(dispatch_act({ ...dsp("route", 1, "anthropic") })).then(dispatch_act({ ...dsp("budget", 1, "anthropic"), now: 30 }))
  // Budget. The deadline is clamped to the lease and an end near the fixed width limit is exact.
  run clamp_run = init.then(issue_act({ ...base("i", 1, "openai"), deadline: 30, lease_end: 15 })).then(dispatch_act({ ...dsp("d", 1, "openai"), lease_end: 15, later: 14 }))
  run clamp_cap_run = init.then(issue_act({ ...base("i", 1, "openai"), deadline: 300001, lease_end: 400000 })).then(issue_act({ ...base("ok", 2, "openai"), deadline: 300000, lease_end: 400000 }))
  run wide_run = init_with(U64 - 1).then(issue_act({ ...base("i", 1, "openai"), now: U64 - 2, lease_end: U64 - 1, later: U64 - 2 })).then(issue_act({ ...base("end", 2, "openai"), now: U64 - 1, lease_end: U64 - 1 }))

  // A denial leaves the key empty, so the same key then issues with the passing control.
  action deny_issue(f: str): bool = init.then(issue_act(apply_fault(base("deny", 1, "openai"), f, led))).then(issue_act(base("control", 1, "openai")))
  // A denied dispatch leaves the issued key untouched, so the passing control then dispatches.
  action deny_dispatch(f: str): bool = init.then(issue_act(base("i", 1, "openai"))).then(dispatch_act(apply_fault(dsp("deny", 1, "openai"), f, led))).then(dispatch_act(dsp("control", 1, "openai")))

  run deny_issue_workspace_run = deny_issue("workspace")
  run deny_issue_policy_run = deny_issue("policy")
  run deny_issue_launcher_run = deny_issue("launcher")
  run deny_issue_permission_run = deny_issue("permission")
  run deny_issue_broker_run = deny_issue("broker")
  run deny_issue_probe_run = deny_issue("probe")
  run deny_issue_clock_run = deny_issue("clock")
  run deny_issue_handle_run = deny_issue("handle")
  run deny_issue_lease_run = deny_issue("lease")
  run deny_issue_model_run = deny_issue("model")
  run deny_issue_endpoint_run = deny_issue("endpoint")
  run deny_issue_generation_run = deny_issue("generation")
  run deny_issue_revoked_run = deny_issue("revoked")
  run deny_issue_lease_end_equal_run = deny_issue("lease_end_eq")
  // Time at or past the run end moves the clock mark, so the control comes first.
  run deny_issue_run_end_equal_run = init.then(issue_act({ ...base("control", 2, "openai"), now: RUN_END - 1, lease_end: RUN_END + 10 })).then(issue_act({ ...base("deny", 1, "openai"), now: RUN_END, lease_end: RUN_END + 10 }))
  run deny_issue_clock_max_run = init.then(issue_act({ ...base("control", 2, "openai"), now: RUN_END - 1, lease_end: RUN_END + 10 })).then(issue_act({ ...base("deny", 1, "openai"), now: U64 - 1, lease_end: U64 - 1 }))
  run deny_issue_result_cap_run = deny_issue("result_cap")
  run deny_issue_result_raw_run = deny_issue("result_raw")
  run deny_issue_stream_ratio_run = deny_issue("stream_ratio")
  run deny_issue_stream_cap_run = deny_issue("stream_cap")
  run deny_issue_deadline_zero_run = deny_issue("deadline_zero")
  run deny_issue_deadline_cap_run = deny_issue("deadline_cap")
  run deny_issue_local_provider_run = deny_issue("local_provider")
  run deny_issue_bad_serial_run = deny_issue("bad_serial")
  run deny_issue_bad_generation_run = deny_issue("bad_generation")
  run deny_issue_clock_back_run = init.then(issue_act(base("first", 2, "openai"))).then(issue_act({ ...base("back", 1, "openai"), now: 9 })).then(issue_act({ ...base("control", 1, "openai"), now: 11 }))

  run deny_dispatch_workspace_run = deny_dispatch("workspace")
  run deny_dispatch_policy_run = deny_dispatch("policy")
  run deny_dispatch_launcher_run = deny_dispatch("launcher")
  run deny_dispatch_permission_run = deny_dispatch("permission")
  run deny_dispatch_broker_run = deny_dispatch("broker")
  run deny_dispatch_probe_run = deny_dispatch("probe")
  run deny_dispatch_clock_run = deny_dispatch("clock")
  run deny_dispatch_handle_run = deny_dispatch("handle")
  run deny_dispatch_lease_run = deny_dispatch("lease")
  run deny_dispatch_model_run = deny_dispatch("model")
  run deny_dispatch_endpoint_run = deny_dispatch("endpoint")
  run deny_dispatch_generation_run = deny_dispatch("generation")
  run deny_dispatch_revoked_run = deny_dispatch("revoked")
  run deny_dispatch_lease_end_equal_run = deny_dispatch("lease_end_eq")
  run deny_dispatch_route_changed_run = deny_dispatch("route_changed")
  run deny_dispatch_local_provider_run = deny_dispatch("local_provider")
  run deny_dispatch_bad_serial_run = deny_dispatch("bad_serial")
  run deny_dispatch_clock_back_run = init.then(issue_act(base("i", 1, "openai"))).then(dispatch_act({ ...dsp("back", 1, "openai"), now: 9 })).then(dispatch_act(dsp("control", 1, "openai")))
  run deny_dispatch_old_owner_run = init.then(issue_act(base("i", 1, "openai"))).then(adopt_act("owner", 2)).then(dispatch_act(dsp("old", 1, "openai"))).then(issue_act({ ...base("j", 2, "openai"), epoch: 2, now: 13, later: 16 })).then(dispatch_act({ ...dsp("control", 2, "openai"), epoch: 2, now: 14, later: 16 }))
  run deny_dispatch_missing_run = init.then(dispatch_act(dsp("none", 1, "openai"))).then(issue_act({ ...base("i", 1, "openai"), now: 12 })).then(dispatch_act(dsp("control", 1, "openai")))
  // The equality denial moves the clock mark, so it is the last step and uses its own key.
  run deny_dispatch_budget_run = init.then(issue_act(base("i1", 1, "openai"))).then(issue_act(base("i2", 2, "openai"))).then(dispatch_act({ ...dsp("early", 1, "openai"), now: 9 })).then(dispatch_act(dsp("control", 1, "openai"))).then(dispatch_act({ ...dsp("equal", 2, "openai"), now: 30, lease_end: 60 }))
}
