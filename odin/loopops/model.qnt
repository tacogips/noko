// Decisions of `noko loop diff|promote|recover|start`
// (docs/migration/noko-legacy-loop-ops.md). Every step is one independent
// decision from its recorded inputs. odin/loopops is replayed from those
// inputs alone by tests/loop_ops/replay.
//
// inTable: 0 empty gate policy, 1 holds the requested gate, 2 holds another.
// inMutation: 0 absent, 1 complete, 2 without push, 3 empty object.
// inStorePos: 0 no --store, 1 leading, 2 later.
// target: recovery 1 is the --from-step step and 2 the gate step. Baseline 7
// is the explicit ID and 9 the stored one. 0 names nothing.
module loop_ops {
  var op: str
  var inStep: bool
  var inGate: bool
  var inTable: int
  var inExplicit: bool
  var inStored: bool
  var inPresent: bool
  var inEvidence: bool
  var inGates: bool
  var inMutation: int
  var inWarnings: int
  var inEndpoint: bool
  var inReview: bool
  var inStorePos: int
  var decision: str
  var target: int
  var ready: bool
  var issues: int
  var warnings: int
  var exitCode: int

  action init = all {
    op' = "init", inStep' = false, inGate' = false, inTable' = 0, inExplicit' = false, inStored' = false,
    inPresent' = false, inEvidence' = false, inGates' = false, inMutation' = 0, inWarnings' = 0,
    inEndpoint' = false, inReview' = false, inStorePos' = 0,
    decision' = "none", target' = 0, ready' = false, issues' = 0, warnings' = 0, exitCode' = 0,
  }

  action answer(d: str, t: int, r: bool, i: int, w: int, code: int): bool = all {
    decision' = d, target' = t, ready' = r, issues' = i, warnings' = w, exitCode' = code,
  }

  action recoverPick(fromStep: bool, fromGate: bool, table: int): bool = {
    val d = if (fromStep and fromGate) "conflicting"
      else if (not(fromStep) and not(fromGate)) "missing"
      else if (fromStep) "selected"
      else if (table == 0) "noGates"
      else if (table == 2) "gateNotFound"
      else "selected"
    val t = if (d != "selected") 0 else if (fromStep) 1 else 2
    all {
      op' = "recover", inStep' = fromStep, inGate' = fromGate, inTable' = table,
      inExplicit' = false, inStored' = false, inPresent' = false, inEvidence' = false, inGates' = false,
      inMutation' = 0, inWarnings' = 0, inEndpoint' = false, inReview' = false, inStorePos' = 0,
      answer(d, t, false, 0, 0, if (d == "selected") 0 else 1),
    }
  }

  action baselinePick(explicit: bool, stored: bool): bool = {
    val t = if (explicit) 7 else if (stored) 9 else 0
    all {
      op' = "baseline", inStep' = false, inGate' = false, inTable' = 0,
      inExplicit' = explicit, inStored' = stored, inPresent' = false, inEvidence' = false, inGates' = false,
      inMutation' = 0, inWarnings' = 0, inEndpoint' = false, inReview' = false, inStorePos' = 0,
      answer(if (t == 0) "missingBaseline" else "selected", t, false, 0, 0, if (t == 0) 1 else 0),
    }
  }

  // Plan and process policy are complete here. A missing evidence object fails
  // both evidence checks.
  action judgeReadiness(present: bool, evidence: bool, gates: bool, mutation: int, commands: int): bool = {
    val mutationIssues = if (mutation == 1) 0 else if (mutation == 3) 4 else 1
    val count = (if (evidence) 0 else 2) + (if (gates) 0 else 1) + mutationIssues
    val good = present and count == 0
    all {
      op' = "readiness", inStep' = false, inGate' = false, inTable' = 0, inExplicit' = false, inStored' = false,
      inPresent' = present, inEvidence' = evidence, inGates' = gates, inMutation' = mutation,
      inWarnings' = commands, inEndpoint' = false, inReview' = false, inStorePos' = 0,
      answer(if (present) "evaluated" else "noLoop", 0, good,
        if (present) count else 0, if (present) commands else 0, if (good) 0 else 1),
    }
  }

  action routeStart(endpoint: bool, review: bool, storePos: int): bool = {
    val d = if (endpoint) "remote"
      else if (review) "review"
      else if (storePos == 1) "durable"
      else if (storePos == 2) "misplaced"
      else "standalone"
    all {
      op' = "route", inStep' = false, inGate' = false, inTable' = 0, inExplicit' = false, inStored' = false,
      inPresent' = false, inEvidence' = false, inGates' = false, inMutation' = 0, inWarnings' = 0,
      inEndpoint' = endpoint, inReview' = review, inStorePos' = storePos,
      answer(d, 0, false, 0, 0, if (d == "remote" or d == "misplaced") 2 else 0),
    }
  }

  action step = any {
    nondet s = Set(true, false).oneOf()
    nondet g = Set(true, false).oneOf()
    nondet t = 0.to(2).oneOf()
    recoverPick(s, g, t),
    nondet e = Set(true, false).oneOf()
    nondet s = Set(true, false).oneOf()
    baselinePick(e, s),
    nondet p = Set(true, false).oneOf()
    nondet e = Set(true, false).oneOf()
    nondet g = Set(true, false).oneOf()
    nondet m = 0.to(3).oneOf()
    nondet w = 0.to(2).oneOf()
    judgeReadiness(p, e, g, m, w),
    nondet p = Set(true, false).oneOf()
    nondet r = Set(true, false).oneOf()
    nondet s = 0.to(2).oneOf()
    routeStart(p, r, s),
  }

  val safe = and {
    op == "recover" and inStep and inGate implies decision == "conflicting" and target == 0,
    op == "baseline" and not(inExplicit) and not(inStored) implies exitCode == 1,
    op == "readiness" and not(inPresent) implies not(ready) and exitCode == 1,
    op == "readiness" and inPresent implies ready == (issues == 0),
    op == "route" and inEndpoint implies exitCode == 2,
  }

  run conflict_run = init.then(recoverPick(true, true, 1))
  run missing_selector_run = init.then(recoverPick(false, false, 1))
  run gate_resolution_run = init.then(recoverPick(false, true, 1))
    .then(recoverPick(true, false, 0))
    .then(recoverPick(false, true, 0))
    .then(recoverPick(false, true, 2))
  run missing_baseline_run = init.then(baselinePick(false, false))
  run baseline_sources_run = init.then(baselinePick(true, false))
    .then(baselinePick(true, true))
    .then(baselinePick(false, true))
  run absent_loop_run = init.then(judgeReadiness(false, true, true, 1, 0))
  run advisory_warning_run = init.then(judgeReadiness(true, true, true, 1, 2))
  run incomplete_loop_run = init.then(judgeReadiness(true, false, false, 3, 0))
    .then(judgeReadiness(true, true, true, 0, 1))
    .then(judgeReadiness(true, true, true, 2, 0))
  run endpoint_run = init.then(routeStart(true, false, 1))
  run local_routes_run = init.then(routeStart(false, true, 1))
    .then(routeStart(false, false, 1))
    .then(routeStart(false, false, 0))
    .then(routeStart(false, false, 2))
}
