package runhost

// Pure argv boundary of `noko workflow rerun`. Nothing is opened here. The
// grammar is fixed order store, new ID, source ID, step, then an optional
// grant in the shared flowrun grammar. No file, replacement plan, input bytes,
// budget override, model switch or profile set is accepted, and no
// caller-supplied evidence has a place to enter.

import fr "../flowrun"

HELP_RERUN :: "usage: noko workflow rerun --store ROOT --run-id NEW --from-run SOURCE --from-step STEP [GRANT]\n" +
	"Derives a new run NEW from the settled run SOURCE at the step STEP in the same\n" +
	"private store and runs it. SOURCE is never changed. Repeat the grant SOURCE was\n" +
	"sealed with when the workflow has agent steps. The report names both runs, the\n" +
	"selection, the ordered deliveries and the counts. Read it again with:\n" +
	"  noko session lineage NEW --store ROOT\n" +
	"example: noko workflow rerun --store \"$ROOT\" --run-id 8 --from-run 7 --from-step review GRANT\n"

HELP_LINEAGE :: "usage: noko session lineage ID --store ROOT [--output json]\n" +
	"Read-only report of how the derived run ID was made. It prints the parent, the\n" +
	"selection, the ordered deliveries with origin and destination keys and the\n" +
	"counts. It never prints inputs, grants, paths or raw errors.\n"

// Plain values. Strings borrow argv.
Rerun_Args :: struct {
	root:      string,
	child:     u64,
	parent:    u64,
	step_id:   string,
	has_grant: bool,
	grant:     fr.Grant,
}

MAX_RERUN_GRANT_TOKENS :: 15

// Grant-only tail. Budgets, help, model switches and profile sets are usage.
// A fixed dummy operand is given to flowrun and is never opened.
@(private)
parse_grant_only :: proc(rest: []string) -> (has_grant: bool, grant: fr.Grant, ok: bool) {
	if len(rest) > MAX_RERUN_GRANT_TOKENS || contains_profile_flag(rest) {return}
	for tok in rest {
		if len(tok) == 0 || !no_nul(tok) || tok == "--max-steps" || tok == "--deadline-ms" || tok == "--help" || tok == "--allow-model" {
			return
		}
	}
	ext: [MAX_RERUN_GRANT_TOKENS + 1]string
	copy(ext[:], rest)
	ext[len(rest)] = "rerun-dummy"
	dec, code := fr.decide(ext[:len(rest) + 1])
	if code != .None || dec.help {return}
	return dec.has_grant, dec.grant, true
}

parse_rerun :: proc(tail: []string) -> (args: Rerun_Args, kind: Parse_Kind) {
	if len(tail) == 1 && tail[0] == "--help" {return {}, .Help}
	if len(tail) < 8 || tail[0] != "--store" || tail[2] != "--run-id" || tail[4] != "--from-run" || tail[6] != "--from-step" {
		return {}, .Usage
	}
	root := tail[1]
	if len(root) == 0 || root[0] == '-' || !root_spelling_ok(root) {return {}, .Usage}
	child, child_ok := canonical_run_id(tail[3])
	parent, parent_ok := canonical_run_id(tail[5])
	if !child_ok || !parent_ok || child == parent || !step_token_ok(tail[7]) {return {}, .Usage}
	has_grant, grant, grant_ok := parse_grant_only(tail[8:])
	if !grant_ok {return {}, .Usage}
	return Rerun_Args{root = root, child = child, parent = parent, step_id = tail[7], has_grant = has_grant, grant = grant}, .Ok
}

// `noko session lineage ID --store ROOT [--output json]`. The only output is
// compact JSON, so the optional flag only accepts its one value.
parse_lineage :: proc(args: []string) -> (id: u64, root: string, ok: bool) {
	if len(args) != 4 && len(args) != 6 {return}
	if args[0] != "lineage" || args[2] != "--store" || !root_spelling_ok(args[3]) {return}
	if len(args) == 6 && (args[4] != "--output" || args[5] != "json") {return}
	value, id_ok := canonical_run_id(args[1])
	if !id_ok {return}
	return value, args[3], true
}
