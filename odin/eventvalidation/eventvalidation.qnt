// Quint model of the `noko events validate` decisions
// (docs/migration/noko-event-rule-validation.md, "Decision and evidence").
// Filesystem, decoder and SQLite behavior are native obligations and stay out
// of the model. Every state records the operation and its inputs.
// odin/eventvalidation/replay rebuilds each state through the public
// production decisions and compares every field.
//
// A diagnostic is encoded as ordinal * 10 + kind, with kind 1 unknown
// workflow, 2 deactivated and 3 not admitted.
module eventvalidation {
  type Inp = { op: str, flag: bool, status: str, rules: int, ordinal: int, res: str }
  type St = { phase: str, verdict: str, rules: int, consumed: int, misses: int }

  var inp: Inp
  var st: St
  var diags: List[int]
  var reads: int
  var exitCode: int
  var writes: int
  var launches: int

  pure val noInp: Inp = { op: "init", flag: false, status: "failed", rules: 0, ordinal: 0, res: "unresolved" }
  pure val startSt: St = { phase: "start", verdict: "pending", rules: 0, consumed: 0, misses: 0 }

  pure def failSt(s: St): St = { ...s, phase: "settled", verdict: "failure" }
  pure def settleSt(s: St, v: str): St = { ...s, phase: "settled", verdict: v }

  pure def parseSt(s: St, ok: bool): St =
    if (s.phase != "start") failSt(s)
    else if (ok) { ...s, phase: "parsed" }
    else settleSt(s, "usage")

  pure def loadSt(s: St, status: str, n: int): St =
    if (s.phase != "parsed" or status == "failed" or n < 0) failSt(s)
    else if (status == "rejected") settleSt(s, "diagnostics")
    else if (n == 0) settleSt(s, "success")
    else { ...s, phase: "scoped", rules: n }

  pure def authorizeSt(s: St, ok: bool): St =
    if (s.phase != "scoped" or not(ok)) failSt(s) else { ...s, phase: "authorized" }

  pure def openSt(s: St, ok: bool): St =
    if (s.phase != "authorized" or not(ok)) failSt(s) else { ...s, phase: "reading" }

  pure def accepts(s: St, ordinal: int, res: str): bool =
    s.phase == "reading" and ordinal == s.consumed and ordinal < s.rules and res != "unresolved"

  pure def missKind(res: str): int =
    if (res == "absent") 1 else if (res == "deactivated") 2 else if (res == "refused") 3 else 0

  pure def resolveSt(s: St, ordinal: int, res: str): St =
    if (not(accepts(s, ordinal, res))) failSt(s)
    else { ...s, consumed: s.consumed + 1, misses: s.misses + (if (missKind(res) == 0) 0 else 1) }

  pure def closeSt(s: St, ok: bool): St =
    if (s.phase != "reading" or not(ok) or s.consumed != s.rules) failSt(s)
    else settleSt(s, if (s.misses == 0) "success" else "diagnostics")

  pure def reportable(v: str): bool = v == "success" or v == "diagnostics"

  pure def publishSt(s: St, written: bool): St =
    if (s.phase != "settled") failSt(s)
    else { ...s, phase: "published", verdict: if (not(written) and reportable(s.verdict)) "failure" else s.verdict }

  pure def exitOf(v: str): int = if (v == "success") 0 else if (v == "usage") 2 else 1

  action init = all {
    inp' = noInp,
    st' = startSt,
    diags' = List(),
    reads' = 0,
    exitCode' = -1,
    writes' = 0,
    launches' = 0
  }

  action move(input: Inp, following: St): bool = all {
    inp' = input,
    st' = following,
    diags' = diags,
    reads' = reads,
    exitCode' = exitCode,
    writes' = writes,
    launches' = launches
  }

  action parseArgs(ok: bool): bool =
    move({ ...noInp, op: "parse", flag: ok }, parseSt(st, ok))

  action loadConfig(status: str, n: int): bool =
    move({ ...noInp, op: "load", status: status, rules: n }, loadSt(st, status, n))

  action authorizeScope(ok: bool): bool = all {
    inp' = { ...noInp, op: "authorize", flag: ok },
    st' = authorizeSt(st, ok),
    diags' = diags,
    reads' = if (authorizeSt(st, ok).phase == "authorized") reads + 1 else reads,
    exitCode' = exitCode,
    writes' = writes,
    launches' = launches
  }

  action openCatalog(ok: bool): bool =
    move({ ...noInp, op: "open", flag: ok }, openSt(st, ok))

  action resolveRule(ordinal: int, res: str): bool = all {
    inp' = { ...noInp, op: "resolve", ordinal: ordinal, res: res },
    st' = resolveSt(st, ordinal, res),
    diags' = if (accepts(st, ordinal, res) and missKind(res) != 0) diags.append(ordinal * 10 + missKind(res)) else diags,
    reads' = reads,
    exitCode' = exitCode,
    writes' = writes,
    launches' = launches
  }

  action closeCatalog(ok: bool): bool =
    move({ ...noInp, op: "close", flag: ok }, closeSt(st, ok))

  action publishReport(written: bool): bool = all {
    inp' = { ...noInp, op: "publish", flag: written },
    st' = publishSt(st, written),
    diags' = diags,
    reads' = reads,
    exitCode' = exitOf(publishSt(st, written).verdict),
    writes' = writes,
    launches' = launches
  }

  action resetRun = all {
    inp' = { ...noInp, op: "reset" },
    st' = startSt,
    diags' = List(),
    reads' = 0,
    exitCode' = -1,
    writes' = 0,
    launches' = 0
  }

  action step = {
    nondet ok = Set(true, false).oneOf()
    nondet status = Set("failed", "rejected", "clean").oneOf()
    nondet n = 0.to(3).oneOf()
    nondet ordinal = 0.to(3).oneOf()
    nondet res = Set("unresolved", "live", "absent", "deactivated", "refused").oneOf()
    any {
      parseArgs(ok),
      loadConfig(status, n),
      authorizeScope(ok),
      openCatalog(ok),
      resolveRule(ordinal, res),
      closeCatalog(ok),
      publishReport(ok),
      resetRun
    }
  }

  val safe = and {
    writes == 0,
    launches == 0,
    reads <= 1,
    st.consumed <= st.rules,
    diags.length() == st.misses,
    st.verdict == "success" implies and { st.misses == 0, st.consumed == st.rules },
    st.phase == "reading" implies reads == 1
  }

  run success_run =
    init.then(parseArgs(true)).then(loadConfig("clean", 2)).then(authorizeScope(true)).then(openCatalog(true))
      .then(resolveRule(0, "live")).then(resolveRule(1, "live")).then(closeCatalog(true)).then(publishReport(true))
      .expect(and { st.verdict == "success", exitCode == 0, reads == 1 })

  run empty_run =
    init.then(parseArgs(true)).then(loadConfig("clean", 0)).then(publishReport(true))
      .expect(and { st.verdict == "success", reads == 0 })

  run mixed_misses_run =
    init.then(parseArgs(true)).then(loadConfig("clean", 3)).then(authorizeScope(true)).then(openCatalog(true))
      .then(resolveRule(0, "absent")).then(resolveRule(1, "live")).then(resolveRule(2, "deactivated"))
      .then(closeCatalog(true)).then(publishReport(true))
      .expect(and { diags == List(1, 22), exitCode == 1 })

  run denied_scope_run =
    init.then(parseArgs(true)).then(loadConfig("clean", 1)).then(authorizeScope(false)).then(publishReport(true))
      .expect(and { st.verdict == "failure", reads == 0, exitCode == 1 })

  run bad_config_run =
    init.then(parseArgs(true)).then(loadConfig("rejected", 0)).then(publishReport(true))
      .expect(and { st.verdict == "diagnostics", reads == 0 })

  run failed_config_run =
    init.then(parseArgs(true)).then(loadConfig("failed", 0)).then(publishReport(true))
      .expect(and { st.verdict == "failure", reads == 0 })

  run late_failure_run =
    init.then(parseArgs(true)).then(loadConfig("clean", 2)).then(authorizeScope(true)).then(openCatalog(true))
      .then(resolveRule(0, "absent")).then(resolveRule(1, "live")).then(closeCatalog(false))
      .then(closeCatalog(true)).then(publishReport(true))
      .expect(and { st.verdict == "failure", exitCode == 1 })

  run restored_run =
    init.then(parseArgs(true)).then(loadConfig("clean", 1)).then(authorizeScope(true)).then(openCatalog(true))
      .then(resolveRule(0, "refused")).then(closeCatalog(true)).then(publishReport(true))
      .then(resetRun)
      .then(parseArgs(true)).then(loadConfig("clean", 1)).then(authorizeScope(true)).then(openCatalog(true))
      .then(resolveRule(0, "live")).then(closeCatalog(true)).then(publishReport(true))
      .expect(and { st.verdict == "success", diags == List(), exitCode == 0 })

  run usage_run =
    init.then(parseArgs(false)).then(publishReport(true))
      .expect(and { st.verdict == "usage", exitCode == 2 })

  run short_write_run =
    init.then(parseArgs(true)).then(loadConfig("clean", 0)).then(publishReport(false))
      .expect(and { st.verdict == "failure", exitCode == 1 })
}
