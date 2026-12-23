// Pure decisions of `noko loop diff|promote|recover|start`
// (docs/migration/noko-legacy-loop-ops.md). Value types only. No file, store,
// process or transport. The Lean proof and the Quint model beside this package
// state the same rules. The gate applies its mutants to private copies, so
// keep the marked lines exact.
package loopops

import "core:strings"
import lv "../loopviews"

EXIT_OK :: 0
EXIT_REFUSED :: 1
EXIT_USAGE :: 2

MAX_GRANTS :: lv.MAX_RUNS
MAX_REVISION :: 4096

FLAG_ROOT :: "--root"
FLAG_DEFINITION :: "--definition"
FLAG_GRANT :: "--grant"
FLAG_BASELINE :: "--baseline"
FLAG_SCOPE :: "--scope"
FLAG_STORE :: "--store"
FLAG_RUN_ID :: "--run-id"
FLAG_FROM_STEP :: "--from-step"
FLAG_FROM_GATE :: "--from-gate"
FLAG_POLICY :: "--policy"
FLAG_ENDPOINT :: "--endpoint"

DIFF_HELP :: "usage: noko loop diff CANDIDATE_ID --root PATH --definition HEX --grant ID@REV [--grant ID@REV ...] [--baseline ID]\n"
PROMOTE_HELP :: "usage: noko loop promote WORKFLOW_FILE [--scope project|user]\n"
RECOVER_HELP :: "usage: noko loop recover SESSION_ID --store ROOT --run-id NEW (--from-step STEP | --from-gate GATE --policy FILE) [LAUNCH_GRANT...]\n"
START_HELP :: "usage: noko loop start [--store ROOT --run-id ID] [OPTIONS...] FILE\n" +
	"Runs a local workflow, or a review loop when a review flag is present. --endpoint is not supported.\n"

Command_Status :: enum u8 {Ok, Help, Usage, Refused}

// message is fixed text for a Refused outcome and empty otherwise.
Outcome :: struct {
	status:  Command_Status,
	message: string,
}

Diff_Command :: struct {
	candidate, baseline:         u64,
	has_candidate, has_baseline: bool,
	root:                        string,
	definition:                  [32]u8,
	ids, revisions:              [MAX_GRANTS]u64,
	n:                           int,
}

Promote_Command :: struct {
	file, scope: string,
}

// grant borrows the trailing launch grant tokens of the caller.
Recover_Command :: struct {
	session, new_id:              u64,
	root, step, gate, policy:     string,
	has_step, has_gate:           bool,
	has_policy:                   bool,
	grant:                        []string,
}

canonical_u64 :: proc(text: string) -> (u64, bool) {
	if len(text) == 0 || len(text) > 20 || text[0] == '0' { return 0, false }
	value: u64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' { return 0, false }
		digit := u64(c - '0')
		if value > (max(u64) - digit) / 10 { return 0, false }
		value = value * 10 + digit
	}
	return value, true
}

@(private)
is_help :: proc(token: string) -> bool {
	return token == "--help" || token == "-h"
}

// The flag at tail[i^] with its attached or following value. A value that is
// missing, empty or itself an option is refused. i^ ends on the last token used.
@(private)
take_flag :: proc(tail: []string, i: ^int) -> (name, value: string, ok: bool) {
	token := tail[i^]
	if at := strings.index_byte(token, '='); at >= 0 {
		return token[:at], token[at + 1:], len(token) > at + 1
	}
	if i^ + 1 >= len(tail) || len(tail[i^ + 1]) == 0 || tail[i^ + 1][0] == '-' { return token, "", false }
	i^ += 1
	return token, tail[i^], true
}

@(private)
is_option :: proc(token: string) -> bool {
	return len(token) > 0 && token[0] == '-'
}

@(private)
parse_definition :: proc(text: string, out: ^[32]u8) -> bool {
	if len(text) != 64 { return false }
	for i in 0 ..< 64 {
		c := text[i]
		nibble: u8
		switch c {
		case '0' ..= '9': nibble = c - '0'
		case 'a' ..= 'f': nibble = c - 'a' + 10
		case: return false
		}
		out[i / 2] = out[i / 2] << 4 | nibble
	}
	return true
}

@(private)
add_grant :: proc(c: ^Diff_Command, text: string) -> (refusal: string, ok: bool) {
	at := strings.index_byte(text, '@')
	if at < 0 { return "", false }
	id, id_ok := canonical_u64(text[:at])
	revision, revision_ok := canonical_u64(text[at + 1:])
	if !id_ok || !revision_ok || revision > MAX_REVISION { return "", false }
	for prior in c.ids[:c.n] {
		if prior == id { return "conflicting grants for one session", true }
	}
	if c.n >= MAX_GRANTS { return "too many grants", true }
	c.ids[c.n], c.revisions[c.n] = id, revision
	c.n += 1
	return "", true
}

// tail starts after `diff`. A syntax error wins over a later operand refusal.
parse_diff :: proc(tail: []string, c: ^Diff_Command) -> Outcome {
	c^ = {}
	has_root, has_definition, help := false, false, false
	refusal := ""
	for i := 0; i < len(tail); i += 1 {
		token := tail[i]
		if is_help(token) {
			help = true
			continue
		}
		if !is_option(token) {
			id, ok := canonical_u64(token)
			if c.has_candidate || !ok { return {status = .Usage} }
			c.candidate, c.has_candidate = id, true
			continue
		}
		name, value, ok := take_flag(tail, &i)
		if !ok { return {status = .Usage} }
		switch name {
		case FLAG_ROOT:
			if has_root || len(value) < 2 || value[0] != '/' { return {status = .Usage} }
			c.root, has_root = value, true
		case FLAG_DEFINITION:
			if has_definition || !parse_definition(value, &c.definition) { return {status = .Usage} }
			has_definition = true
		case FLAG_GRANT:
			message, parsed := add_grant(c, value)
			if !parsed { return {status = .Usage} }
			if refusal == "" { refusal = message }
		case FLAG_BASELINE:
			id, parsed := canonical_u64(value)
			if c.has_baseline || !parsed { return {status = .Usage} }
			c.baseline, c.has_baseline = id, true
		case:
			return {status = .Usage}
		}
	}
	if help { return {status = .Help} }
	if !c.has_candidate { return {.Refused, "missing candidate session id"} }
	if !has_root || !has_definition { return {status = .Usage} }
	if refusal != "" { return {.Refused, refusal} }
	return {}
}

// tail starts after `promote`.
parse_promote :: proc(tail: []string, c: ^Promote_Command) -> Outcome {
	c^ = {}
	help := false
	for i := 0; i < len(tail); i += 1 {
		token := tail[i]
		if is_help(token) {
			help = true
			continue
		}
		if !is_option(token) {
			if c.file != "" || token == "" { return {status = .Usage} }
			c.file = token
			continue
		}
		name, value, ok := take_flag(tail, &i)
		if !ok || name != FLAG_SCOPE || c.scope != "" { return {status = .Usage} }
		c.scope = value
	}
	if help { return {status = .Help} }
	if c.file == "" { return {.Refused, "missing workflow"} }
	if c.scope != "" && c.scope != "project" && c.scope != "user" { return {.Refused, "invalid scope"} }
	return {}
}

@(private)
set_once :: proc(slot: ^string, present: ^bool, value: string) -> bool {
	if present^ { return false }
	slot^, present^ = value, true
	return true
}

// tail starts after `recover`. The first unknown option after SESSION_ID starts
// the launch grant, which runs to the end and is judged by the rerun parser.
parse_recover :: proc(tail: []string, c: ^Recover_Command) -> Outcome {
	c^ = {}
	help, has_session, has_root, has_new := false, false, false, false
	new_text := ""
	scan: for i := 0; i < len(tail); i += 1 {
		token := tail[i]
		if is_help(token) {
			help = true
			continue
		}
		if !is_option(token) {
			id, ok := canonical_u64(token)
			if has_session || !ok { return {status = .Usage} }
			c.session, has_session = id, true
			continue
		}
		flag := token
		if at := strings.index_byte(token, '='); at >= 0 { flag = token[:at] }
		switch flag {
		case FLAG_STORE, FLAG_RUN_ID, FLAG_FROM_STEP, FLAG_FROM_GATE, FLAG_POLICY:
		case:
			if !has_session { return {status = .Usage} }
			c.grant = tail[i:]
			break scan
		}
		name, value, ok := take_flag(tail, &i)
		if !ok { return {status = .Usage} }
		stored := false
		switch name {
		case FLAG_STORE: stored = set_once(&c.root, &has_root, value)
		case FLAG_RUN_ID: stored = set_once(&new_text, &has_new, value)
		case FLAG_FROM_STEP: stored = set_once(&c.step, &c.has_step, value)
		case FLAG_FROM_GATE: stored = set_once(&c.gate, &c.has_gate, value)
		case FLAG_POLICY: stored = set_once(&c.policy, &c.has_policy, value)
		}
		if !stored { return {status = .Usage} }
	}
	if has_new {
		id, ok := canonical_u64(new_text)
		if !ok { return {status = .Usage} }
		c.new_id = id
	}
	if help { return {status = .Help} }
	if !has_session { return {.Refused, "missing session id"} }
	if !has_root || !has_new || len(c.root) < 2 || c.root[0] != '/' || c.new_id == c.session { return {status = .Usage} }
	if reason := check_selector(c.has_step, c.has_gate); reason != .None { return {.Refused, selector_message(reason)} }
	if c.has_gate != c.has_policy { return {status = .Usage} }
	return {}
}

Start_Route :: enum u8 {Review, Durable, Standalone}
Start_Refusal :: enum u8 {None, Help, Empty, Remote_Unsupported, Misplaced_Store}

@(private)
is_review_flag :: proc(token: string) -> bool {
	switch token {
	case "--verifier-contract", "--verify", "--review", "--repair", "--accept", "--review-driver":
		return true
	}
	return false
}

// tail starts after `start`. The whole tail is judged before any effect.
classify_start :: proc(tail: []string) -> (route: Start_Route, refusal: Start_Refusal) {
	if len(tail) == 1 && is_help(tail[0]) { return .Standalone, .Help }
	if len(tail) == 0 { return .Standalone, .Empty }
	review, store := false, false
	for token in tail {
		if token == FLAG_ENDPOINT || strings.has_prefix(token, FLAG_ENDPOINT + "=") {
			return .Standalone, .Remote_Unsupported // endpoint
		}
		if is_review_flag(token) { review = true }
		if token == FLAG_STORE { store = true }
	}
	if review { return .Review, .None }
	if tail[0] == FLAG_STORE { return .Durable, .None }
	if store { return .Standalone, .Misplaced_Store }
	return .Standalone, .None
}

start_exit :: proc(refusal: Start_Refusal) -> int {
	switch refusal {
	case .None, .Help: return EXIT_OK
	case .Empty, .Remote_Unsupported, .Misplaced_Store: return EXIT_USAGE
	}
	return EXIT_USAGE
}
