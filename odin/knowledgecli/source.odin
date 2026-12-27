package knowledgecli

import kn "../knowledge"
import "core:strings"
import "core:unicode/utf8"

@(private)
Source_Action :: enum u8 { Invalid, Create, List, Inspect, Test, Rotate, Revoke }

@(private, rodata)
SOURCE_ACTIONS := [Source_Action]string{.Invalid = "", .Create = "create", .List = "list", .Inspect = "inspect", .Test = "test", .Rotate = "rotate", .Revoke = "revoke"}

@(private)
Source_Row :: struct {
	name: string,
	generation: u64,
	revoked: bool,
	scope: kn.Scope,
}

@(private)
SOURCE_COUNT :: 128
@(private)
MAX_SOURCE_ARGS :: 128

// Rows borrow the encoded catalogue or the current invocation.
@(private)
Source_Catalogue :: struct {
	rows: [SOURCE_COUNT]Source_Row,
	count: int,
}

@(private)
Source_Command :: struct {
	action: Source_Action,
	req: Request,
	name: string,
	consent: bool,
}

@(private)
Source_Error :: enum u8 {
	None, Missing, Revoked, Stale, Exists, Exhausted, Capacity, Consent,
	Corrupt, Unsafe, Foreign, Busy, Indeterminate, IO, Memory,
}

@(private)
source_name_valid :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 64 || s[0] < 'a' || s[0] > 'z' {return false}
	for b in bytes_of(s) {
		if !(b >= 'a' && b <= 'z' || b >= '0' && b <= '9' || b == '-' || b == '_') {return false}
	}
	return true
}

@(private)
source_scope_valid :: proc(s: kn.Scope) -> bool {
	if !kn.name_valid(s.library) || !kn.name_valid(s.notebook) {return false}
	if topic, present := s.topic.?; present {return kn.topic_check(topic) == .None}
	return true
}

@(private)
source_write :: proc(action: Source_Action) -> bool {
	return action == .Create || action == .Rotate || action == .Revoke
}

@(private)
source_has_scope :: proc(action: Source_Action) -> bool {
	return action == .Create || action == .Rotate
}

@(private)
source_scope :: proc(r: ^Request) -> kn.Scope {
	return kn.Scope{r.library, r.notebook, r.topic}
}

@(private)
source_confirmation :: proc(cur: ^Cursor, has_scope: bool) -> (tokens: []string, ok: bool) {
	start := cur.at
	for _ in 0 ..< 4 { _ = take(cur) or_return }
	if has_scope {
		for _ in 0 ..< 2 { _ = take(cur) or_return }
		marker := take(cur) or_return
		if marker == "topic" { _ = take(cur) or_return }
	}
	return cur.argv[start:cur.at], true
}

@(private)
source_usage_output :: proc(argv: []string) -> Output {
	cur := Cursor{argv[:min(len(argv), MAX_SOURCE_ARGS)], min(2, len(argv))}
	has_scope := len(argv) > 1 && (argv[1] == "create" || argv[1] == "rotate")
	for cur.at < len(cur.argv) {
		token, _ := take(&cur)
		flag, ok := lookup_flag(token)
		if !ok {continue}
		#partial switch flag {
		case .Topicless, .Raw_Stdout, .Clear_Tags, .Stdin:
		case .Confirm:
			if _, valid := source_confirmation(&cur, has_scope); !valid {return .Text}
		case .Output:
			if v, valid := take(&cur); valid && v == "json" {return .Json}
			return .Text
		case:
			_, _ = take(&cur)
		}
	}
	return .Text
}

@(private)
parse_source :: proc(argv: []string) -> (cmd: Source_Command, why: Usage) {
	if len(argv) > MAX_SOURCE_ARGS {return {}, .Oversized}
	for arg in argv {
		if len(arg) > MAX_ARG {return {}, .Oversized}
		if !utf8.valid_string(arg) {return {}, .Bad_Utf8}
		if strings.index_byte(arg, 0) >= 0 {return {}, .Bad_Value}
	}
	if len(argv) < 2 {return {}, .Missing_Verb}
	for name, action in SOURCE_ACTIONS {
		if name == argv[1] {cmd.action = action}
	}
	if cmd.action == .Invalid {return {}, .Unknown_Verb}
	cur := Cursor{argv, 2}
	if cmd.action != .List {
		name, ok := take(&cur)
		if !ok {return {}, .Missing_Operand}
		if !source_name_valid(name) {return {}, .Bad_Value}
		cmd.name = name
	}
	required := Flags{.Store}
	if source_write(cmd.action) {required += {.Generation, .Actor, .Confirm}}
	if cmd.action == .Test {required += {.Generation}}
	has_scope := source_has_scope(cmd.action)
	if has_scope {required += {.Library, .Notebook}}
	allowed := required + {.Output}
	if has_scope {allowed += {.Topic, .Topicless}}
	confirm: []string
	generation, actor: string
	for cur.at < len(argv) {
		token, _ := take(&cur)
		if !strings.has_prefix(token, "--") {return {}, .Extra_Operand}
		flag, known := lookup_flag(token)
		if !known {return {}, .Unknown_Option}
		if flag not_in allowed {return {}, .Inapplicable_Option}
		if flag in cmd.req.seen {return {}, .Duplicate_Option}
		cmd.req.seen += {flag}
		#partial switch flag {
		case .Topicless:
		case .Confirm:
			ok: bool
			confirm, ok = source_confirmation(&cur, has_scope)
			if !ok {return {}, .Bad_Consent}
		case:
			value, ok := take(&cur)
			if !ok {return {}, .Bad_Value}
			if flag == .Actor {
				actor = value
				continue
			}
			if flag == .Generation {generation = value}
			if result := parse_valued(&cmd.req, flag, value); result != .None {return {}, result}
		}
	}
	if cmd.req.seen & required != required {return {}, .Missing_Option}
	if has_scope {
		topic, topicless := .Topic in cmd.req.seen, .Topicless in cmd.req.seen
		if topic && topicless {return {}, .Conflicting_Option}
		if !topic && !topicless {return {}, .Missing_Option}
	}
	if .Generation in cmd.req.seen && (cmd.req.generation == 0) != (cmd.action == .Create) {return {}, .Bad_Value}
	if source_write(cmd.action) {
		cmd.consent = actor == "user" && confirm[0] == SOURCE_ACTIONS[cmd.action] &&
			confirm[1] == actor && confirm[2] == cmd.name && confirm[3] == generation
		if has_scope {
			cmd.consent = cmd.consent && confirm[4] == cmd.req.library && confirm[5] == cmd.req.notebook
			if t, present := cmd.req.topic.?; present {
				cmd.consent = cmd.consent && len(confirm) == 8 && confirm[6] == "topic" && confirm[7] == t
			} else {
				cmd.consent = cmd.consent && len(confirm) == 7 && confirm[6] == "topicless"
			}
		}
	}
	return cmd, .None
}

@(private)
source_index :: proc(cat: ^Source_Catalogue, name: string) -> (int, bool) {
	for i in 0 ..< cat.count {
		if cat.rows[i].name >= name {return i, cat.rows[i].name == name}
	}
	return cat.count, false
}

@(private)
source_select :: proc(cat: ^Source_Catalogue, name: string, generation: u64) -> (Source_Row, Source_Error) {
	i, found := source_index(cat, name)
	if !found {return {}, .Missing}
	row := cat.rows[i]
	if row.revoked {return {}, .Revoked}
	when MUTANT != "source_generation_skip" {
		if generation != row.generation {return {}, .Stale}
	}
	return row, .None
}

// Plan exactly one replacement, without changing the validated predecessor.
@(private)
source_transition :: proc(cat: ^Source_Catalogue, cmd: ^Source_Command) -> (row: Source_Row, index: int, insert: bool, why: Source_Error) {
	if !source_write(cmd.action) || !cmd.consent {return {}, 0, false, .Consent}
	i, found := source_index(cat, cmd.name)
	if found && cat.rows[i].revoked {return {}, 0, false, .Revoked}
	if cmd.action == .Create {
		if found {return {}, 0, false, .Exists}
		if cmd.req.generation != 0 {return {}, 0, false, .Stale}
		if cat.count >= SOURCE_COUNT {return {}, 0, false, .Capacity}
		return Source_Row{cmd.name, 1, false, source_scope(&cmd.req)}, i, true, .None
	}
	if !found {return {}, 0, false, .Missing}
	gen := cat.rows[i].generation
	if gen != cmd.req.generation {return {}, 0, false, .Stale}
	if gen == max(u64) {return {}, 0, false, .Exhausted}
	if cmd.action == .Revoke {return Source_Row{name = cmd.name, generation = gen + 1, revoked = true}, i, false, .None}
	return Source_Row{cmd.name, gen + 1, false, source_scope(&cmd.req)}, i, false, .None
}
