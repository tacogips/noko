package operator

// Discovery text for the opt-in durable sliding window form. It reuses the
// existing durable run and resume entries, so no operation, ID or ordinal is
// added. The text is always shown.
// Value-only: no IO, environment or mutable state.

@(private)
WINDOW_FLAG :: "--durable-window"

@(private)
WINDOW_RUN_SYNTAX :: " | noko workflow run --store ROOT --run-id N " + WINDOW_FLAG + " [--max-steps N] [--deadline-ms MS] [GRANT] FILE"

@(private)
WINDOW_RESUME_SYNTAX :: " | noko workflow resume --store ROOT --run-id N " + WINDOW_FLAG + " [GRANT]"

@(private)
WINDOW_RUN_EXAMPLE :: `noko workflow run --store "$ROOT" --run-id 7 ` + WINDOW_FLAG + ` GRANT "$FILE"`

@(private)
WINDOW_RESUME_EXAMPLE :: `noko workflow resume --store "$ROOT" --run-id 7 ` + WINDOW_FLAG + ` GRANT`

@(private)
WINDOW_OWNERSHIP :: "; " + WINDOW_FLAG + " goes right after --run-id, once, and only on run or resume; one local session owns the window; status and cancel by ID take no flag and never launch"

@(private)
WINDOW_RUN_LIMIT :: "; " + WINDOW_FLAG + " admits one entry, one tagged worker and one join, 0 to 254 items, window capacity 1 or 2, 4096 bytes per item, 1 MiB plan"

@(private)
WINDOW_RESUME_LIMIT :: "; " + WINDOW_FLAG + " takes no FILE or overrides and reopens the pinned source by ID"

@(private)
WINDOW_RUN_GRANT :: "; " + WINDOW_FLAG + " takes the single Claude GRANT, never PGRANT or --allow-model, and no grant for pure plans"

@(private)
WINDOW_RESUME_GRANT :: "; " + WINDOW_FLAG + " needs fresh matching single GRANT to launch, none for grant-free recovery, never PGRANT"

// Entry with the window form added. Other operations pass through unchanged.
// Only strings and the first example change, so the profile example stays.
@(private)
with_window :: proc "contextless" (e: Entry) -> Entry {
	r := e
	#partial switch e.op {
	case .Workflow_Run_Durable:
		r.syntax = RUN_DURABLE_SYNTAX + WINDOW_RUN_SYNTAX
		r.example = WINDOW_RUN_EXAMPLE
		r.condition = RUN_DURABLE_CONDITION + WINDOW_RUN_GRANT + WINDOW_OWNERSHIP
		r.limit = DURABLE_LIMIT + WINDOW_RUN_LIMIT
	case .Workflow_Resume:
		r.syntax = RESUME_SYNTAX + WINDOW_RESUME_SYNTAX
		r.example = WINDOW_RESUME_EXAMPLE
		r.condition = RESUME_CONDITION + WINDOW_RESUME_GRANT + WINDOW_OWNERSHIP
		r.limit = DURABLE_LIMIT + WINDOW_RESUME_LIMIT
	}
	return r
}
