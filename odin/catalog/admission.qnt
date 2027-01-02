module admission {
  // Catalog admission: register, reopen, validate, update, run and review.
  // The model is independent of production code. A plan has a kind `pk`:
  // 0 compute only, 1 assistant agent, 2 reviewer agent, 3 gate with an
  // assistant judge, 4 gate with a reviewer judge. `dep` says the workflow
  // requires permission 1 (db). `par` says it declares the text parameter p.
  // `vl` is the supplied value of p: 0 none, 1 and 2 two texts. `deps` is
  // the set of permissions the request supplies, a subset of {1, 2}.
  //
  // `inp` records the operation and every input from init onward, so the
  // production replay can drive the real decisions from a trace alone. The
  // state holds no grant, so no grant can carry over from an earlier step.
  // `pre` is the signature of the state before the step. A refusal or a read
  // must leave the signature unchanged.
  type State = {
    seq: int, writes: int, issues: int, status: str, issued: bool,
    pk: int, dep: bool, par: bool, hv: int, rev: int, inst: int, pre: int
  }
  type Inp = { op: str, pk: int, dep: bool, par: bool, vl: int, deps: Set[int], grant: bool }
  var s: State
  var inp: Inp

  pure def mk(o: str): Inp = { op: o, pk: 0, dep: false, par: false, vl: 0, deps: Set(), grant: false }

  pure def agent_of(pk: int): bool = pk >= 1
  pure def reviewer_of(pk: int): bool = pk == 2 or pk == 4
  pure def gate_of(pk: int): bool = pk >= 3
  pure def required(dep: bool): Set[int] = if (dep) Set(1) else Set()
  pure def rid(pk: int, dep: bool, par: bool): int =
    1 + pk * 4 + (if (dep) 2 else 0) + (if (par) 1 else 0)

  // Admission in production order: bindings, roles, requirements, the agent
  // bit and last a surplus permission. `role_ok` says Reviewer is allowed and
  // `agent_ok` says agent steps are allowed by the profile.
  pure def admit(pk: int, dep: bool, par: bool, vl: int, deps: Set[int], role_ok: bool, agent_ok: bool): str =
    if (par != (vl != 0)) "binding"
    else if (reviewer_of(pk) and not(role_ok)) "role"
    else if (not(required(dep).subseteq(deps))) "dependency"
    else if (agent_of(pk) and not(agent_ok)) "agent"
    else if (not(deps.subseteq(required(dep)))) "surplus"
    else "ok"

  pure def sig(x: State): int =
    (((x.seq * 100 + x.writes) * 100 + x.issues) * 100 + x.rev) * 1000 + x.inst

  // A read or refusal changes only the status and the issue flag.
  pure def keep(x: State, status: str): State =
    { ...x, status: status, issued: false, pre: sig(x) }

  pure def commit(x: State, pk: int, dep: bool, par: bool, vl: int): State =
    { ...x, seq: x.seq + 1, writes: x.writes + 1, status: "ok", issued: false,
      pk: pk, dep: dep, par: par, hv: vl,
      rev: rid(pk, dep, par), inst: rid(pk, dep, par) * 3 + vl, pre: sig(x) }

  action init = all {
    s' = { seq: 0, writes: 0, issues: 0, status: "init", issued: false,
           pk: 0, dep: false, par: false, hv: 0, rev: 0, inst: 0, pre: 0 },
    inp' = mk("init")
  }

  // Registration takes the definition profile: every role and agent syntax,
  // with no grant. A second registration is refused.
  action register(pk: int, dep: bool, par: bool, vl: int, deps: Set[int], grant: bool): bool = {
    val st = admit(pk, dep, par, vl, deps, true, true)
    all {
      inp' = { op: "register", pk: pk, dep: dep, par: par, vl: vl, deps: deps, grant: grant },
      if (s.seq > 0) s' = keep(s, "exists")
      else if (st != "ok") s' = keep(s, st)
      else s' = commit(s, pk, dep, par, vl)
    }
  }

  action update(pk: int, dep: bool, par: bool, vl: int, deps: Set[int], grant: bool): bool = {
    val st = admit(pk, dep, par, vl, deps, true, true)
    all {
      inp' = { op: "update", pk: pk, dep: dep, par: par, vl: vl, deps: deps, grant: grant },
      if (s.seq == 0) s' = keep(s, "missing")
      else if (st != "ok") s' = keep(s, st)
      else s' = commit(s, pk, dep, par, vl)
    }
  }

  // Reads resupply values and permissions and never write.
  action validate(vl: int, deps: Set[int], grant: bool): bool = {
    val st = admit(s.pk, s.dep, s.par, vl, deps, true, true)
    all {
      inp' = { ...mk("validate"), vl: vl, deps: deps, grant: grant },
      if (s.seq == 0) s' = keep(s, "missing") else s' = keep(s, st)
    }
  }

  action reopen(vl: int, deps: Set[int], grant: bool): bool = {
    val st = admit(s.pk, s.dep, s.par, vl, deps, true, true)
    all {
      inp' = { ...mk("reopen"), vl: vl, deps: deps, grant: grant },
      if (s.seq == 0) s' = keep(s, "missing") else s' = keep(s, st)
    }
  }

  // Run checks the definition, then the resolved instance, then re-admits under
  // the runtime profile: no Reviewer and the agent bit is the grant.
  action launch(vl: int, deps: Set[int], grant: bool): bool = {
    val d = admit(s.pk, s.dep, s.par, vl, deps, true, true)
    val same = rid(s.pk, s.dep, s.par) * 3 + vl == s.inst
    val r = admit(s.pk, s.dep, s.par, vl, deps, false, grant)
    val st = if (s.seq == 0) "missing" else if (d != "ok") d else if (not(same)) "conflict" else r
    val issue = st == "ok" and agent_of(s.pk)
    all {
      inp' = { ...mk("run"), vl: vl, deps: deps, grant: grant },
      s' = { ...s, status: st, issued: issue, issues: s.issues + (if (issue) 1 else 0), pre: sig(s) }
    }
  }

  // Review adds Reviewer. It needs the grant, admission and then the gate shape.
  action review(vl: int, deps: Set[int], grant: bool): bool = {
    val a = admit(s.pk, s.dep, s.par, vl, deps, true, true)
    val st = if (s.seq == 0) "missing" else if (not(grant)) "grant" else if (a != "ok") a else if (not(gate_of(s.pk))) "shape" else "ok"
    val issue = st == "ok" and agent_of(s.pk)
    all {
      inp' = { ...mk("review"), vl: vl, deps: deps, grant: grant },
      s' = { ...s, status: st, issued: issue, issues: s.issues + (if (issue) 1 else 0), pre: sig(s) }
    }
  }

  action step = {
    nondet pk = oneOf(Set(0, 1, 2, 3, 4))
    nondet dep = oneOf(Set(false, true))
    nondet par = oneOf(Set(false, true))
    nondet vl = oneOf(Set(0, 1, 2))
    nondet deps = oneOf(Set(Set(), Set(1), Set(2), Set(1, 2)))
    nondet grant = oneOf(Set(false, true))
    any {
      register(pk, dep, par, vl, deps, grant),
      update(pk, dep, par, vl, deps, grant),
      validate(vl, deps, grant),
      reopen(vl, deps, grant),
      launch(vl, deps, grant),
      review(vl, deps, grant)
    }
  }

  pure def is_def(op: str): bool = op == "register" or op == "update" or op == "validate" or op == "reopen"
  pure def commits(op: str): bool = op == "register" or op == "update"

  // Definition actions never issue, even when a grant is supplied.
  def definition_no_issue = is_def(inp.op) implies not(s.issued)
  // An issue needs an execution route, success and a grant in this very request.
  def issue_guarded = s.issued implies and {
    inp.op == "run" or inp.op == "review", inp.grant, s.status == "ok", s.seq > 0, agent_of(s.pk)
  }
  // Reviewer execution only through the gate shaped review route.
  def reviewer_guarded = (s.issued and reviewer_of(s.pk)) implies (inp.op == "review" and gate_of(s.pk))
  def run_denies_reviewer = (inp.op == "run" and reviewer_of(s.pk)) implies s.status != "ok"
  // A refusal or a read leaves heads, identity, writes and issues untouched.
  def refusal_stable = not(s.issued or (commits(inp.op) and s.status == "ok")) implies (sig(s) == s.pre)
  // Success means exactly the effective permissions and matching bindings.
  def inputs_exact = (s.status == "ok" and inp.op != "init") implies
    (inp.deps == required(s.dep) and s.par == (inp.vl != 0))
  def instance_checked = (s.status == "ok" and inp.op == "run") implies
    (s.inst == rid(s.pk, s.dep, s.par) * 3 + inp.vl)
  def identity_ok =
    if (s.seq == 0) (s.rev == 0 and s.inst == 0 and s.writes == 0)
    else (s.rev == rid(s.pk, s.dep, s.par) and s.inst == s.rev * 3 + s.hv and s.writes == s.seq)

  def safe = and {
    definition_no_issue, issue_guarded, reviewer_guarded, run_denies_reviewer,
    refusal_stable, inputs_exact, instance_checked, identity_ok
  }

  // Positive admission of a reviewer gate with a bound text and one permission,
  // reopen and validate that never issue, an ordinary run denied for the
  // Reviewer and an accepted review that issues once.
  run admission_run = init
    .then(register(4, true, true, 1, Set(1), false))
    .then(reopen(1, Set(1), true))
    .then(validate(1, Set(1), true))
    .then(launch(1, Set(1), true))
    .then(review(1, Set(1), true))
    .expect(s.status == "ok" and s.issued and s.issues == 1 and s.seq == 1 and s.writes == 1 and safe)

  // Same revision, other value: a changed instance. A run still carrying the
  // old value conflicts and issues nothing.
  run instance_run = init
    .then(register(1, false, true, 1, Set(), false))
    .then(update(1, false, true, 2, Set(), false))
    .then(launch(1, Set(), true))
    .expect(s.status == "conflict" and s.seq == 2 and s.writes == 2 and s.issues == 0
      and s.rev == rid(1, false, true) and s.inst == s.rev * 3 + 2 and safe)

  // A missing requirement and a surplus permission are denied. Nothing is
  // inferred from the plan, so a read without the permission still fails.
  run dependency_run = init
    .then(register(0, true, false, 0, Set(), false))
    .then(register(0, true, false, 0, Set(1, 2), false))
    .then(register(0, true, false, 0, Set(1), false))
    .then(validate(0, Set(), false))
    .expect(s.status == "dependency" and s.seq == 1 and s.writes == 1 and not(s.issued) and safe)

  // Registration with a grant issues nothing. Run is denied without a grant,
  // issues once with one and the grant never carries to the next run.
  run launch_run = init
    .then(register(1, false, false, 0, Set(), true))
    .then(launch(0, Set(), false))
    .then(launch(0, Set(), true))
    .then(validate(0, Set(), true))
    .then(launch(0, Set(), false))
    .expect(s.status == "agent" and s.issues == 1 and not(s.issued) and s.seq == 1 and safe)

  // Review needs a grant and the gate shape. A flat plan is refused by shape.
  run review_run = init
    .then(register(3, false, false, 0, Set(), false))
    .then(review(0, Set(), false))
    .then(review(0, Set(), true))
    .then(update(1, false, false, 0, Set(), false))
    .then(review(0, Set(), true))
    .expect(s.status == "shape" and s.issues == 1 and s.seq == 2 and not(s.issued) and safe)

  // A missing binding is refused with no state change and a read without a
  // head is missing.
  run refusal_run = init
    .then(validate(0, Set(), false))
    .then(register(1, false, true, 0, Set(), false))
    .expect(s.status == "binding" and s.seq == 0 and s.writes == 0 and s.issues == 0 and safe)
}
