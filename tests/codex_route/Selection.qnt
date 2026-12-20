module Selection {
  type Input = { consent: bool, claude: bool, codex: bool, supported: bool, valid: bool, effort: str }
  var input: Input
  var op: str
  var decision: str
  var reason: str
  var route: str
  var effort: str
  pure def eligible(i: Input): bool = i.consent and (i.claude != i.codex) and i.supported and i.valid and Set("missing", "none", "low", "medium", "high", "xhigh", "max").contains(i.effort) and (i.codex or i.effort == "missing")
  pure def why(i: Input): str = if (not(i.consent)) "consent" else if (i.claude == i.codex) "route" else if (not(i.supported)) "unsupported" else "invalid"
  action init = all { input' = { consent: false, claude: false, codex: false, supported: true, valid: true, effort: "missing" }, op' = "init", decision' = "", reason' = "", route' = "", effort' = "" }
  action selectInput(i: Input): bool = all { eligible(i), input' = i, op' = "select", decision' = "select", reason' = "", route' = if (i.codex) "codex" else "claude", effort' = if (i.codex) (if (i.effort == "missing") "medium" else i.effort) else "" }
  action reject(i: Input): bool = all { not(eligible(i)), input' = i, op' = "reject", decision' = "reject", reason' = why(i), route' = "", effort' = "" }
  action step = {
    nondet consent = Set(true, false).oneOf()
    nondet claude = Set(true, false).oneOf()
    nondet codex = Set(true, false).oneOf()
    nondet supported = Set(true, false).oneOf()
    nondet valid = Set(true, false).oneOf()
    nondet e = Set("missing", "none", "low", "medium", "high", "xhigh", "max", "invalid").oneOf()
    val i = { consent: consent, claude: claude, codex: codex, supported: supported, valid: valid, effort: e }
    any { selectInput(i), reject(i) }
  }
  val safe = op == "init" or (decision == "select") == eligible(input)
  pure val codexCase = { consent: true, claude: false, codex: true, supported: true, valid: true, effort: "missing" }
  pure val claudeCase = { consent: true, claude: true, codex: false, supported: true, valid: true, effort: "missing" }
  val directed = eligible(codexCase) and eligible(claudeCase)
    and Set("missing", "none", "low", "medium", "high", "xhigh", "max").forall(e => eligible({ ...codexCase, effort: e }))
    and not(eligible({ ...codexCase, consent: false }))
    and not(eligible({ ...codexCase, codex: false }))
    and not(eligible({ ...codexCase, claude: true }))
    and not(eligible({ ...codexCase, valid: false }))
    and not(eligible({ ...codexCase, supported: false }))
    and not(eligible({ ...codexCase, effort: "invalid" }))
    and not(eligible({ ...claudeCase, effort: "high" }))
}
