// Pure request grammar, publication and output decisions of the local
// `noko loop` reads (docs/migration/noko-loop-read-commands.md). No host
// import. The caller supplies the root and run ID spelling checks and the
// confirmed reader as procedure values.
package loopcli

import lv "../loopviews"

Verb :: enum u8 {Status, Evidence, Gates, List, History, Stats}
Output :: enum u8 {Default, Json, Table}
Selector :: enum u8 {All, Review, Accept}

Grant :: struct {
	id, revision: u64,
	definition:   [32]u8,
}

// root borrows from the argument vector.
Request :: struct {
	verb:     Verb,
	root:     string,
	grants:   [lv.MAX_RUNS]Grant,
	n:        int,
	output:   Output,
	selector: Selector,
	check:    bool,
	filter:   lv.Filter,
}

Host_Checks :: struct {
	root_ok: proc(root: string) -> bool,
	run_id:  proc(text: string) -> (u64, bool),
}

Parsed :: enum u8 {Usage, Family_Help, Help, Request}

MAX_REVISION_GRANT :: 4096

@(private)
Option :: enum u8 {Root, Run, Output, Gate, Workflow, Status, Gate_Decision, Limit, Check}

verb_parse :: proc "contextless" (text: string) -> (Verb, bool) {
	switch text {
	case "status": return .Status, true
	case "evidence": return .Evidence, true
	case "gates": return .Gates, true
	case "list": return .List, true
	case "history": return .History, true
	case "stats": return .Stats, true
	}
	return .Status, false
}

is_help :: proc "contextless" (text: string) -> bool {
	return text == "-h" || text == "--help"
}

// True only for the six exact verbs and the standalone family help.
routed :: proc "contextless" (args: []string) -> bool {
	if len(args) == 0 { return false }
	if _, ok := verb_parse(args[0]); ok { return true }
	return len(args) == 1 && is_help(args[0])
}

@(private)
allowed :: proc "contextless" (verb: Verb) -> bit_set[Option] {
	switch verb {
	case .Status, .Evidence: return {.Root, .Run, .Output}
	case .Gates: return {.Root, .Run, .Output, .Gate, .Check}
	case .List, .History: return {.Root, .Run, .Output, .Workflow, .Status, .Gate_Decision, .Limit}
	case .Stats: return {.Root, .Run, .Limit}
	}
	return {}
}

@(private)
option_parse :: proc "contextless" (name: string) -> (Option, bool) {
	switch name {
	case "--root": return .Root, true
	case "--run": return .Run, true
	case "--output": return .Output, true
	case "--gate": return .Gate, true
	case "--workflow": return .Workflow, true
	case "--status": return .Status, true
	case "--gate-decision": return .Gate_Decision, true
	case "--limit": return .Limit, true
	case "--check": return .Check, true
	}
	return .Root, false
}

// Canonical positive decimal up to limit. limit stays far below overflow.
@(private)
decimal :: proc "contextless" (text: string, limit: u64) -> (u64, bool) {
	if len(text) == 0 || text[0] == '0' { return 0, false }
	value: u64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' { return 0, false }
		value = value * 10 + u64(c - '0')
		if value > limit { return 0, false }
	}
	return value, true
}

@(private)
hex_digest :: proc "contextless" (text: string) -> (digest: [32]u8, ok: bool) {
	if len(text) != 64 { return {}, false }
	for i in 0 ..< 64 {
		c := text[i]
		nibble: u8
		switch {
		case c >= '0' && c <= '9': nibble = c - '0'
		case c >= 'a' && c <= 'f': nibble = c - 'a' + 10
		case: return {}, false
		}
		digest[i / 2] = digest[i / 2] << 4 | nibble
	}
	return digest, true
}

// ID:REV:DEF with exactly two separators.
@(private)
grant_parse :: proc(text: string, checks: Host_Checks) -> (grant: Grant, ok: bool) {
	first, second, colons := 0, 0, 0
	for i in 0 ..< len(text) {
		if text[i] != ':' { continue }
		if colons == 0 { first = i } else { second = i }
		colons += 1
	}
	if colons != 2 { return {}, false }
	id := checks.run_id(text[:first]) or_return
	revision := decimal(text[first + 1:second], MAX_REVISION_GRANT) or_return
	definition := hex_digest(text[second + 1:]) or_return
	return {id, revision, definition}, true
}

parse :: proc(args: []string, checks: Host_Checks, out: ^Request) -> Parsed {
	out^ = {}
	out.filter.limit = lv.PAGE_DEFAULT
	if len(args) == 0 { return .Usage }
	if len(args) == 1 && is_help(args[0]) { return .Family_Help }
	verb, known := verb_parse(args[0])
	if !known { return .Usage }
	out.verb = verb
	rest := args[1:]
	if len(rest) == 1 && is_help(rest[0]) { return .Help }

	seen: bit_set[Option]
	positional := ""
	has_positional := false
	for i := 0; i < len(rest); i += 1 {
		token := rest[i]
		if len(token) == 0 { return .Usage }
		if token[0] != '-' {
			if has_positional { return .Usage }
			positional, has_positional = token, true
			continue
		}
		name, value := token, ""
		attached := false
		for j in 0 ..< len(token) {
			if token[j] == '=' {
				name, value, attached = token[:j], token[j + 1:], true
				break
			}
		}
		option, recognized := option_parse(name)
		if !recognized || option not_in allowed(verb) { return .Usage }
		if option != .Run && option in seen { return .Usage }
		seen += {option}
		if option == .Check {
			if attached { return .Usage }
			out.check = true
			continue
		}
		if !attached {
			if i + 1 >= len(rest) { return .Usage }
			i += 1
			value = rest[i]
		}
		if len(value) == 0 || value[0] == '-' { return .Usage }
		switch option {
		case .Root:
			if value == "/" || !checks.root_ok(value) { return .Usage }
			out.root = value
		case .Run:
			if out.n >= len(out.grants) { return .Usage }
			grant, ok := grant_parse(value, checks)
			if !ok { return .Usage }
			out.grants[out.n] = grant
			out.n += 1
		case .Output:
			switch value {
			case "json": out.output = .Json
			case "table":
				if verb != .List && verb != .History { return .Usage }
				out.output = .Table
			case: return .Usage
			}
		case .Gate:
			switch value {
			case "review": out.selector = .Review
			case "accept": out.selector = .Accept
			case: return .Usage
			}
		case .Workflow:
			digest, ok := hex_digest(value)
			if !ok { return .Usage }
			out.filter.workflow = digest
		case .Status:
			status, ok := lv.status_parse(value)
			if !ok { return .Usage }
			out.filter.status = status
		case .Gate_Decision:
			decision, ok := lv.decision_parse(value)
			if !ok { return .Usage }
			out.filter.decision = decision
		case .Limit:
			limit, ok := decimal(value, lv.PAGE_MAX)
			if !ok { return .Usage }
			out.filter.limit = int(limit)
		case .Check:
		}
	}

	if .Root not_in seen || out.n == 0 { return .Usage }
	switch verb {
	case .Status, .Evidence, .Gates:
		if !has_positional || out.n != 1 { return .Usage }
		id, ok := checks.run_id(positional)
		if !ok || id != out.grants[0].id { return .Usage }
	case .List, .History, .Stats:
		if has_positional {
			if .Workflow in seen { return .Usage }
			digest, ok := hex_digest(positional)
			if !ok { return .Usage }
			out.filter.workflow = digest
		}
	}
	// The shared batch owns the duplicate and revision rules.
	ids, revisions: [lv.MAX_RUNS]u64
	for grant, i in out.grants[:out.n] { ids[i], revisions[i] = grant.id, grant.revision }
	batch: lv.Batch
	if !lv.batch_init(&batch, ids[:out.n], revisions[:out.n]) { return .Usage }
	return .Request
}
