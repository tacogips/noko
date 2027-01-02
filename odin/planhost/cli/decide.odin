package cli

// Pure argv decisions for the production run/validate composition
// (planhost design.md "Public surfaces" and "Run arguments"). No effect
// lives here: shape failures are decided before any file IO.

import fp "../../flowplan"
import fr "../../flowrun"

VALIDATE_HELP_TEXT :: "usage: noko workflow validate [--check-agent] --file FILE\nValidate one versioned local workflow file at FILE. On success prints one compact line with revision, instance and maxIssues. Admission is the same decision used by inspect, run and serve.\n"

// One nonempty path without NUL or leading dash.
valid_file_arg :: proc "contextless" (p: string) -> bool {
	if len(p) == 0 || p[0] == '-' { return false }
	for i in 0 ..< len(p) {
		if p[i] == 0 { return false }
	}
	return true
}

// Normalize a strict-run tail whose first token is `--file` into the
// operand-last form flowrun.decide requires: RUN-OPTIONS..., FILE in a
// caller-owned 14-slot buffer. Rejects a missing/invalid FILE, more
// than 13 remaining tokens, any `--help`, and any second `--file`,
// before copying. All other validation is flowrun.decide's.
normalize_strict_run :: proc(tail: []string, buf: []string) -> (args: []string, ok: bool) {
	if len(buf) < 14 { return nil, false }
	if len(tail) < 2 || !valid_file_arg(tail[1]) { return nil, false }
	rest := tail[2:]
	if len(rest) > 13 { return nil, false }
	for t in rest {
		if t == "--help" || t == "--file" { return nil, false }
	}
	for t, i in rest {
		buf[i] = t
	}
	buf[len(rest)] = tail[1]
	return buf[:len(rest) + 1], true
}

USAGE_FLAG :: "--usage"
MAX_USAGE_TAIL :: 16
// A positional tail that names a standalone selector may carry the longest
// complete grant: the protocol row has 18 tokens, plus --max-steps and
// --deadline-ms with values and one --usage.
MAX_STANDALONE_USAGE_TAIL :: 23

@(private)
names_standalone_selector :: proc "contextless" (tail: []string) -> bool {
	for t in tail {
		if t == "--codex" || t == "--antigravity" || t == "--protocol" { return true }
	}
	return false
}

// Options that consume the next token. A usage flag in a value position is
// never recognized, so removing it can never turn an invalid value valid.
@(private)
takes_value :: proc "contextless" (t: string) -> bool {
	switch t {
	case "--max-steps", "--deadline-ms", "--claude", "--workdir", "--home", "--model",
	     "--codex", "--antigravity", "--protocol", "--grant-launcher", "--executable",
	     "--scratch-root", "--node", "--grant-model":
		return true
	}
	return false
}

// Remove one bare `--usage` from the option region of a standalone run
// tail: before the final operand, or after a leading `--file FILE` pair.
// Returns (tail, false, true) when absent and the unchanged tail. Duplicates,
// displaced or value-position use, a trailing operand, mixed help and
// oversized tails are not ok. All other validation is left to decide.
strip_usage :: proc(tail: []string, buf: []string) -> (args: []string, usage: bool, ok: bool) {
	first := -1
	count := 0
	for t, i in tail {
		if t == USAGE_FLAG {
			if first < 0 { first = i }
			count += 1
		}
	}
	if count == 0 { return tail, false, true }
	strict := tail[0] == "--file"
	limit := MAX_USAGE_TAIL
	if !strict && names_standalone_selector(tail) { limit = MAX_STANDALONE_USAGE_TAIL }
	if count != 1 || len(tail) > limit || len(buf) < limit { return nil, false, false }
	start := 2 if strict else 0
	end := len(tail) if strict else len(tail) - 1
	if first < start || first >= end { return nil, false, false }
	if first > start && takes_value(tail[first - 1]) { return nil, false, false }
	for t in tail {
		if t == "--help" { return nil, false, false }
	}
	n := 0
	for t, i in tail {
		if i == first { continue }
		buf[n] = t
		n += 1
	}
	return buf[:n], true, true
}

// Parse a validate tail: `--file FILE` with optional leading
// `--check-agent` in fixed order.
parse_validate_tail :: proc(tail: []string) -> (file: string, check_agent: bool, ok: bool) {
	switch len(tail) {
	case 2:
		if tail[0] == "--file" && valid_file_arg(tail[1]) { return tail[1], false, true }
	case 3:
		if tail[0] == "--check-agent" && tail[1] == "--file" && valid_file_arg(tail[2]) { return tail[2], true, true }
	}
	return "", false, false
}

// Compact conversion of a compiler diagnostic to a flowrun code, for
// plain (non-strict) run reporting. Same first-match table as
// flowgraph.compact_code, with flowrun's code spellings.
compact_fr_code :: proc "contextless" (d: fp.Diagnostic) -> fr.Code {
	if d.code == .None { return .None }
	if d.code == .Out_Of_Memory { return .Out_Of_Memory }
	if d.code == .Internal { return .Internal }
	if d.phase == .Syntax && d.code == .Invalid_Json { return .Invalid_Json }
	if d.phase == .Syntax && d.code == .Limit { return .Limit }
	if d.code == .Denied { return .Denied }
	if d.code == .Unsupported_Access { return .Access_Unsupported }
	if d.phase == .Schema || d.phase == .Resolution || d.phase == .Graph { return .Invalid_Plan }
	return .Internal
}
