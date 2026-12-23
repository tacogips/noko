package loopcli

FAMILY_HELP :: `Usage: noko loop <status|evidence|gates|list|history|stats> --root ROOT --run ID:REV:DEF [options]

Read confirmed local review runs. Nothing is started, repaired or written.
Grant one to eight runs. REV is the committed revision (1 to 4096).
DEF is the SHA-256 of the admitted source as 64 lowercase hex digits.
`

@(private)
STATUS_HELP :: `Usage: noko loop status ID --root ROOT --run ID:REV:DEF [--output json]

Print one run snapshot. Only closed step executions are listed.
Root and parent links, failure kind, timestamps, messages, variables and
payloads are not available locally.
`

@(private)
EVIDENCE_HELP :: `Usage: noko loop evidence ID --root ROOT --run ID:REV:DEF [--output json]

Print the step manifest. gates and verification are empty and certify nothing.
Source metadata, digests, worktree, policy, recovery, costs, artifacts,
changed files, commands, risks and timestamps are not available locally.
`

@(private)
GATES_HELP :: `Usage: noko loop gates ID --root ROOT --run ID:REV:DEF [--output json] [--gate review|accept] [--check]

Print review and accept decisions. Authored gate IDs, severity and findings
are not available locally. --check exits 3 on any selected rejection and
1 while a selected role has no decision.
`

@(private)
LIST_HELP :: `Usage: noko loop list [DEF] --root ROOT --run ID:REV:DEF... [--workflow DEF]
  [--status LABEL] [--gate-decision passed|rejected|accepted] [--limit 1..50]
  [--output json|table]

Filter the granted runs, then take the first matches by ascending run ID.
Creation and update times and blocking finding counts are not available.
`

@(private)
HISTORY_HELP :: `Usage: noko loop history [DEF] --root ROOT --run ID:REV:DEF... [--workflow DEF]
  [--status LABEL] [--gate-decision passed|rejected|accepted] [--limit 1..50]
  [--output json|table]

Same page as list. Each run appears once at its granted revision.
Creation and update times and blocking finding counts are not available.
`

@(private)
STATS_HELP :: `Usage: noko loop stats [DEF] --root ROOT --run ID:REV:DEF... [--limit 1..50]

Count the sessions and gate decisions of exactly the selected page.
`

verb_help :: proc "contextless" (verb: Verb) -> string {
	switch verb {
	case .Status: return STATUS_HELP
	case .Evidence: return EVIDENCE_HELP
	case .Gates: return GATES_HELP
	case .List: return LIST_HELP
	case .History: return HISTORY_HELP
	case .Stats: return STATS_HELP
	}
	return FAMILY_HELP
}
