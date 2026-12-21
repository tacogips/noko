module service_manifest {
  // Read-only service catalog: register, share, select, edit, revoke, discover and recheck.
  // The model is independent of production code. The world is fixed: a package parent
  // `p`, a local parent `l` and one shared child with the external action `fetch`.
  // Rows are numbered in stable ID order: 1 local/action/pull, 2 noko.document.convert,
  // 3 noko.document.detect and 4 shared/action/fetch. Rows 2 and 3 are shipped connectors
  // and the only executable ones. Rows 1 and 4 are external declarations. Every row needs
  // the read scope, so discovery alone sees nothing.
  //
  // `inp` records the operation and every input from init onward, so the production
  // replay can drive the real compile, discover, select and recheck from a trace alone.
  // The state holds the published catalog facts, the grants in force, the pinned
  // selection and the observation of the latest step. `pre`, `pgd` and `pgr` are the
  // publication signature and the grants before the step. A refusal or a read must leave
  // the signature unchanged and a step must never widen the grants.
  type State = {
    status: str,
    gd: bool, gr: bool,
    shared: bool, pulls: int, alias_fetch: bool, edits: int, rev: int,
    sel: int, sel_rev: int, sel_gd: bool, sel_gr: bool,
    vis: List[int], exe: List[int], reasons: List[str], contracts: List[str],
    pre: int, pgd: bool, pgr: bool
  }
  // alias: 0 none, 1 fetch, 2 detect, 3 tool. target and want: a row number or 0.
  // scope: 1 discover, 2 read. req: 0 omitted, 1 discover only, 2 discover and read.
  type Inp = { op: str, alias: int, target: int, scope: int, want: int, req: int, exec: bool }
  var s: State
  var inp: Inp

  pure val MAX_EDITS = 4

  pure def mk(o: str): Inp = { op: o, alias: 0, target: 0, scope: 0, want: 0, req: 0, exec: false }

  pure val ROWS = [1, 2, 3, 4]
  pure def builtin(r: int): bool = r == 2 or r == 3
  pure def present(x: State, r: int): bool =
    if (r == 4) x.shared else if (r == 1) x.pulls > 0 else r == 2 or r == 3
  pure def reason(r: int): str = if (builtin(r)) "" else "external_handler_missing"
  // Input type, output type and argument count of each row.
  pure def contract(r: int): str =
    if (r == 1) "pin>pout#1"
    else if (r == 2) "convert_request>markdown#7"
    else if (r == 3) "detect_request>classification#6"
    else "fin>fout#1"

  pure def b2i(b: bool): int = if (b) 1 else 0
  pure def pubsig(x: State): int =
    (((x.rev * 2 + b2i(x.alias_fetch)) * 2 + b2i(x.shared)) * 2 + x.pulls) * 10 + x.edits

  // A read or refusal changes only the observation.
  pure def keep(x: State, status: str): State =
    { ...x, status: status, vis: [], exe: [], reasons: [], contracts: [],
      pre: pubsig(x), pgd: x.gd, pgr: x.gr }

  action init = all {
    s' = { status: "init", gd: true, gr: true,
           shared: false, pulls: 0, alias_fetch: false, edits: 0, rev: 0,
           sel: 0, sel_rev: 0, sel_gd: false, sel_gr: false,
           vis: [], exe: [], reasons: [], contracts: [],
           pre: 0, pgd: true, pgr: true },
    inp' = mk("init")
  }

  // One local action named pull. A second one repeats the name. The alias fetch
  // collides with the shared child once it is offered, detect is a reserved verb.
  action register(alias: int): bool = {
    val st =
      if (s.pulls > 0) "duplicate"
      else if (alias == 2) "reserved"
      else if (alias == 1 and s.shared) "duplicate"
      else "ok"
    all {
      inp' = { ...mk("register"), alias: alias },
      if (st == "ok") s' = { ...keep(s, "ok"), pulls: 1, alias_fetch: alias == 1, rev: s.rev + 1 }
      else s' = keep(s, st)
    }
  }

  // Offer the shared child to both parents. A second offer repeats the key.
  action share = {
    val st = if (s.shared) "exists" else if (s.alias_fetch) "duplicate" else "ok"
    all {
      inp' = mk("share"),
      if (st == "ok") s' = { ...keep(s, "ok"), shared: true, rev: s.rev + 1 }
      else s' = keep(s, st)
    }
  }

  // Pin one published row under the grants in force.
  action select_row(target: int): bool = {
    val st =
      if (not(present(s, target))) "unknown"
      else if (not(s.gd and s.gr)) "denied"
      else "ok"
    all {
      inp' = { ...mk("select"), target: target },
      if (st == "ok") s' = { ...keep(s, "ok"), sel: target, sel_rev: s.rev, sel_gd: s.gd, sel_gr: s.gr }
      else s' = keep(s, st)
    }
  }

  // Same-size change of the shared child bytes. The revision moves only when the
  // child is part of the compiled graph.
  action edit = {
    val st = if (s.edits >= MAX_EDITS) "limit" else "ok"
    all {
      inp' = mk("edit"),
      if (st == "ok") s' = { ...keep(s, "ok"), edits: s.edits + 1, rev: s.rev + (if (s.shared) 1 else 0) }
      else s' = keep(s, st)
    }
  }

  // The ceiling only shrinks.
  action revoke(scope: int): bool = all {
    inp' = { ...mk("revoke"), scope: scope },
    s' = { ...keep(s, "ok"), gd: s.gd and scope != 1, gr: s.gr and scope != 2 }
  }

  // Rows whose whole required set is covered by the effective scopes, in ID order.
  action discover(want: int, req: int, exec: bool): bool = {
    val er = if (req == 0) s.gr else req == 2
    val st =
      if (not(s.gd)) "denied"
      else if (req == 2 and not(s.gr)) "ungranted"
      else if (want == 0) "ok"
      else if (not(present(s, want))) "unknown"
      else if (not(er)) "denied"
      else if (exec and not(builtin(want))) "unknown"
      else "ok"
    val listed =
      if (st != "ok" or not(er)) []
      else if (want != 0) [want]
      else ROWS.select(r => present(s, r) and (not(exec) or builtin(r)))
    all {
      inp' = { ...mk("discover"), want: want, req: req, exec: exec },
      s' = { ...keep(s, st), vis: listed, exe: listed.select(r => builtin(r)),
             reasons: listed.foldl([], (a, r) => a.append(reason(r))),
             contracts: listed.foldl([], (a, r) => a.append(contract(r))) }
    }
  }

  // Denied before stale, stale before external. Only a current shipped row qualifies.
  action recheck = {
    val st =
      if (s.sel == 0) "none"
      else if (not(s.gr)) "denied"
      else if (s.sel_rev != s.rev or s.sel_gd != s.gd or s.sel_gr != s.gr) "stale"
      else if (not(builtin(s.sel))) "external"
      else "eligible"
    all {
      inp' = mk("recheck"),
      s' = keep(s, st)
    }
  }

  action step = {
    nondet alias = oneOf(Set(0, 1, 2, 3))
    nondet target = oneOf(Set(0, 1, 2, 3, 4))
    nondet scope = oneOf(Set(1, 2))
    nondet want = oneOf(Set(0, 1, 2, 3, 4))
    nondet req = oneOf(Set(0, 1, 2))
    nondet exec = oneOf(Set(false, true))
    any {
      register(alias),
      share,
      select_row(target),
      edit,
      revoke(scope),
      discover(want, req, exec),
      recheck
    }
  }

  pure def publishes(op: str, status: str): bool =
    (op == "register" or op == "share" or op == "edit") and status == "ok"

  // A name is registered once.
  def unique_registration = s.pulls <= 1
  // A refusal or a read publishes nothing, and a publication moves the signature.
  def no_partial_publication = not(publishes(inp.op, s.status)) implies (pubsig(s) == s.pre)
  def publication_moves = publishes(inp.op, s.status) implies (pubsig(s) != s.pre)
  // No step widens the grants.
  def no_grant_escalation = (s.gd implies s.pgd) and (s.gr implies s.pgr)
  // Eligible means the same revision, the same grants, read still granted and a shipped row.
  def eligible_exact = (inp.op == "recheck" and s.status == "eligible") implies and {
    builtin(s.sel), s.sel_rev == s.rev, s.sel_gd == s.gd, s.sel_gr == s.gr, s.gr
  }
  // A declaration is never executable and never eligible.
  def external_never_executable = s.exe.foldl(true, (a, r) => a and builtin(r))
  def external_never_eligible = (inp.op == "recheck" and s.status == "eligible") implies not(s.sel == 1 or s.sel == 4)
  // Rows appear only with the read scope.
  def visible_granted = (s.vis.length() > 0) implies s.gr
  def selection_known = (s.sel != 0) implies and { present(s, s.sel), s.sel_rev <= s.rev }

  def safe = and {
    unique_registration, no_partial_publication, publication_moves, no_grant_escalation,
    eligible_exact, external_never_executable, external_never_eligible, visible_granted,
    selection_known
  }

  // Positive path: register, share, list every row, pin a shipped row, recheck it and
  // list only the executable rows. Declarations stay external_handler_missing.
  run positive_run = init
    .then(register(3))
    .then(share)
    .then(discover(0, 0, false))
    .then(select_row(3))
    .then(recheck)
    .then(discover(0, 0, true))
    .expect(s.status == "ok" and s.vis == [2, 3] and s.exe == [2, 3] and s.sel == 3 and s.rev == 2 and safe)

  // Editing the shared child moves the revision and stales the pin. A fresh pin qualifies.
  run edit_run = init
    .then(share)
    .then(select_row(3))
    .then(edit)
    .then(recheck)
    .then(select_row(3))
    .then(recheck)
    .expect(s.status == "eligible" and s.edits == 1 and s.rev == 2 and s.sel_rev == 2 and safe)

  // A second offer, a reserved verb and a duplicate alias or name publish nothing.
  run collision_run = init
    .then(share)
    .then(share)
    .then(register(2))
    .then(register(1))
    .then(register(3))
    .then(register(3))
    .then(discover(0, 0, false))
    .expect(s.status == "ok" and s.pulls == 1 and s.rev == 2 and s.vis == [1, 2, 3, 4] and safe)

  // Revoking read denies the pin, lists nothing and refuses a wider request.
  run revoke_run = init
    .then(share)
    .then(select_row(3))
    .then(revoke(2))
    .then(recheck)
    .then(discover(0, 0, false))
    .then(select_row(3))
    .then(discover(0, 2, false))
    .then(discover(3, 0, false))
    .expect(s.status == "denied" and not(s.gr) and s.gd and s.sel == 3 and s.vis == [] and safe)

  // An external declaration can be listed and pinned but never qualifies or runs.
  run external_run = init
    .then(share)
    .then(select_row(4))
    .then(recheck)
    .then(discover(4, 0, true))
    .then(discover(4, 0, false))
    .then(discover(0, 0, true))
    .expect(s.status == "ok" and s.vis == [2, 3] and s.exe == [2, 3] and s.sel == 4 and safe)
}
