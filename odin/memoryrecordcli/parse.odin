// Strict argv decoding for the record and version verbs, the legacy default
// policy and the typed choice between this grammar and the raw memory grammar.
// Nothing here performs IO.
package memoryrecordcli

import "core:strings"
import memorycli "../memorycli"
import mr "../memoryrecords"
import store "../memoryrecords/store"

// Empty in every shipped build. A seeded defect for replay controls only.
MUTANT :: #config(LEGACY_MEMORY_MUTANT, "")

Usage :: enum u8 {
	None,
	Help,
	Bad,
	// Parsed requests that fail at run time before any path is opened.
	Incomplete,
	Range,
}

Route :: enum u8 {
	Raw,
	Record,
	Reject,
}

// Facts a request carries beside the typed command.
Request_Meta :: struct {
	has_explicit_root: bool,
	// Borrowed from argv. Empty when no payload file was named.
	payload_file:      string,
}

Root_Arg :: enum u8 {
	Absent,
	Absolute,
	Relative,
}

// The ambient root below HOME. Missing_Dirs is a safe HOME without the private
// directories.
Home_State :: enum u8 {
	Ready,
	Missing_Dirs,
	Unsafe,
}

Payload_Source :: enum u8 {
	Absent,
	Inline,
	File,
	Both,
}

Output_Format :: enum u8 {
	Absent,
	Json,
	Text,
}

Legacy_Facts :: struct {
	verb:      mr.Verb,
	root_arg:  Root_Arg,
	home:      Home_State,
	db_exists: bool,
	has_links: bool,
	payload:   Payload_Source,
	output:    Output_Format,
}

Policy_Outcome :: enum u8 {
	Proceed,
	Usage_Bad,
	Usage_Incomplete,
	Unsafe_Home,
	Link,
	Not_Found,
}

Root_Choice :: enum u8 {
	None,
	Explicit,
	Ambient,
}

Dir_Effect :: enum u8 {
	None,
	Create,
}

Db_Effect :: enum u8 {
	None,
	Create,
	Use,
}

Payload_Mode :: enum u8 {
	None,
	Inline,
	File,
}

Legacy_Decision :: struct {
	outcome: Policy_Outcome,
	root:    Root_Choice,
	dirs:    Dir_Effect,
	db:      Db_Effect,
	payload: Payload_Mode,
}

// The one policy for root precedence, payload source, output format and the
// effect of an absent database. parse_request applies its usage outcomes and
// the store applies the same absent_action table.
decide_legacy_policy :: proc(f: Legacy_Facts) -> (d: Legacy_Decision) {
	writes := f.verb == .Save || f.verb == .Update
	versioned := false
	#partial switch f.verb {
	case .History, .Show_Version, .Restore_Version, .Undo, .Redo:
		versioned = true
	}
	text_admitted := MUTANT == "allow_output_text"
	if (f.output == .Text && !text_admitted) || (f.output != .Absent && !versioned) {
		return {outcome = .Usage_Bad}
	}
	source := f.payload
	if MUTANT == "allow_both_payloads" && source == .Both {
		source = .Inline
	}
	if source == .Both || writes != (source != .Absent) {
		return {outcome = .Usage_Bad}
	}
	ambient_retire := MUTANT == "retire_ambient" && f.root_arg == .Absent
	if f.verb == .Retire_History && f.root_arg != .Absolute && !ambient_retire {
		return {outcome = .Usage_Incomplete}
	}
	if f.root_arg == .Relative {
		return {outcome = .Usage_Bad}
	}
	d.root = .Explicit if f.root_arg == .Absolute else .Ambient
	if d.root == .Ambient && f.home == .Unsafe {
		return {outcome = .Unsafe_Home}
	}
	#partial switch source {
	case .Inline:
		d.payload = .Inline
	case .File:
		d.payload = .File
	}
	missing_dirs := d.root == .Ambient && f.home == .Missing_Dirs
	if f.db_exists && !missing_dirs {
		d.db = .Use
		return d
	}
	switch store.absent_action(f.verb, f.has_links) {
	case .Create:
		d.db = .Create
		if missing_dirs {
			d.dirs = .Create
		}
	case .Unresolved_Link:
		return {outcome = .Link}
	case .Not_Found:
		return {outcome = .Not_Found}
	case .Describe:
		if MUTANT == "auto_create_metadata" && missing_dirs {
			d.dirs = .Create
		}
	case .Empty_Query:
	}
	return d
}

@(private)
Flag :: enum u8 {
	Memory_Root,
	Payload_File,
	Workflow_Id,
	Node_Id,
	Record_Id,
	Payload_Json,
	Tag,
	Related_Id,
	File,
	Clear_Files,
	Match,
	Limit,
	Max_Payload_Bytes,
	Before_Version,
	Version,
	Expected_Head_Version,
	Through_Version,
	Dry_Run,
	Output,
}

@(private)
Flags :: bit_set[Flag;u32]

@(private, rodata)
FLAG_NAMES := [Flag]string {
	.Memory_Root       = "--memory-root",
	.Payload_File      = "--payload-file",
	.Workflow_Id       = "--workflow-id",
	.Node_Id           = "--node-id",
	.Record_Id         = "--record-id",
	.Payload_Json      = "--payload-json",
	.Tag               = "--tag",
	.Related_Id        = "--related-id",
	.File              = "--file",
	.Clear_Files       = "--clear-files",
	.Match             = "--match",
	.Limit             = "--limit",
	.Max_Payload_Bytes = "--max-payload-bytes",
	.Before_Version        = "--before-version",
	.Version               = "--version",
	.Expected_Head_Version = "--expected-head-version",
	.Through_Version       = "--through-version",
	.Dry_Run               = "--dry-run",
	.Output                = "--output",
}

@(private)
REPEATED :: Flags{.Tag, .Related_Id, .File, .Match}

// Only retire-history requires --memory-root. Writes accept exactly one payload
// source, which decide_legacy_policy enforces.
@(private)
allowed :: proc(verb: mr.Verb, allow_version_output: bool) -> (all, required: Flags) {
	root := Flags{.Memory_Root}
	scope := Flags{.Workflow_Id}
	payload := Flags{.Payload_Json, .Payload_File}
	output := Flags{.Output} if allow_version_output else Flags{}
	switch verb {
	case .Save:
		return root + scope + payload + {.Node_Id, .Tag, .Related_Id, .File}, scope
	case .Update:
		need := scope + {.Record_Id}
		return root + need + payload + {.Tag, .Related_Id, .File, .Clear_Files}, need
	case .Load, .Search:
		return root + scope + {.Record_Id, .Limit, .Max_Payload_Bytes, .Match, .Tag, .Related_Id}, scope
	case .Tags, .Related_Ids:
		return root + scope + {.Record_Id, .Limit}, scope
	case .Metadata:
		return root, {}
	case .History:
		need := Flags{.Record_Id}
		return root + need + output + {.Before_Version, .Limit}, need
	case .Show_Version:
		need := Flags{.Record_Id, .Version}
		return root + need + output, need
	case .Restore_Version:
		need := Flags{.Record_Id, .Version, .Expected_Head_Version}
		return root + need + output, need
	case .Undo, .Redo:
		need := Flags{.Record_Id, .Expected_Head_Version}
		return root + need + {.Output}, need
	case .Retire_History:
		need := root + {.Record_Id, .Workflow_Id, .Node_Id, .Tag, .Expected_Head_Version, .Through_Version}
		return need + {.Dry_Run}, need
	}
	return {}, {}
}

verb_of :: proc(name: string) -> (mr.Verb, bool) {
	for candidate, verb in mr.VERB_NAMES {
		if name == candidate {
			return verb, true
		}
	}
	return .Save, false
}

@(private)
is_help :: proc(s: string) -> bool {
	return s == "--help" || s == "-h"
}

// A token that reads as an option can never be a detached value.
@(private)
flag_token :: proc(s: string) -> bool {
	return len(s) > 1 && s[0] == '-'
}

// Parse borrowed argv. Lists and the canonical payload are allocated from
// allocator, which the caller releases as a whole. History, show-version and
// restore-version refuse --output here. The process entry points admit it.
parse :: proc(args: []string, allocator := context.allocator) -> (cmd: mr.Command, usage: Usage) {
	cmd, _, usage = parse_request(args, false, allocator)
	return cmd, usage
}

// The full request. A payload file is only named here and is never opened.
@(private)
parse_request :: proc(args: []string, allow_version_output: bool, allocator := context.allocator) -> (cmd: mr.Command, meta: Request_Meta, usage: Usage) {
	if len(args) == 0 {
		return {}, {}, .Bad
	}
	total := 0
	for a in args {
		if len(a) > mr.MAX_ARGV_BYTES - total {
			return {}, {}, .Bad
		}
		total += len(a)
	}
	verb, known := verb_of(args[0])
	if !known {
		return {}, {}, .Bad
	}
	cmd.verb = verb
	if len(args) == 2 && is_help(args[1]) {
		return cmd, {}, .Help
	}
	all, required := allowed(verb, allow_version_output)
	seen: Flags
	tags := make([dynamic]string, allocator)
	files := make([dynamic]string, allocator)
	patterns := make([dynamic]string, allocator)
	related := make([dynamic]i64, allocator)
	payload := ""
	positionals := 0
	relative, ranged := false, false
	output := Output_Format.Absent
	cmd.limit = mr.DEFAULT_LIMIT
	cmd.max_payload = mr.MAX_PAYLOAD_BYTES

	for i := 1; i < len(args); i += 1 {
		arg := args[i]
		if !flag_token(arg) {
			positionals += 1
			cmd.memory_id = arg
			continue
		}
		name, value := arg, ""
		attached := false
		if eq := strings.index_byte(arg, '='); eq >= 0 {
			name, value, attached = arg[:eq], arg[eq + 1:], true
		}
		flag: Flag
		found := false
		for candidate, f in FLAG_NAMES {
			if name == candidate {
				flag, found = f, true
			}
		}
		if !found || flag not_in all || (flag in seen && flag not_in REPEATED) {
			return {}, {}, .Bad
		}
		seen += {flag}
		if flag == .Clear_Files || flag == .Dry_Run {
			if attached {
				return {}, {}, .Bad
			}
			cmd.dry_run ||= flag == .Dry_Run
			continue
		}
		if !attached {
			if i + 1 >= len(args) || flag_token(args[i + 1]) {
				return {}, {}, .Bad
			}
			i += 1
			value = args[i]
		}
		if value == "" {
			return {}, {}, .Bad
		}
		ok := true
		switch flag {
		case .Memory_Root:
			cmd.root = value
			ok = len(value) <= mr.MAX_ROOT_BYTES
			if value[0] != '/' {
				relative = true
				ok = ok && verb == .Retire_History
			}
		case .Payload_File:
			meta.payload_file = value
			ok = mr.valid_file(value)
		case .Workflow_Id:
			cmd.workflow = value
			ok = mr.valid_text(value)
		case .Node_Id:
			cmd.node, cmd.has_node = value, true
			ok = mr.valid_text(value)
		case .Record_Id:
			cmd.record_id, ok = mr.parse_positive(value)
		case .Payload_Json:
			payload = value
		case .Tag:
			ok = mr.valid_text(value) && len(tags) < mr.MAX_ITEMS
			if ok {
				_, err := append(&tags, value)
				ok = err == nil
			}
		case .Related_Id:
			id, parsed := mr.parse_positive(value)
			ok = parsed && len(related) < mr.MAX_ITEMS
			if ok {
				_, err := append(&related, id)
				ok = err == nil
			}
		case .File:
			ok = mr.valid_file(value) && len(files) < mr.MAX_ITEMS
			if ok {
				_, err := append(&files, value)
				ok = err == nil
			}
		case .Match:
			ok = mr.valid_pattern(value) && len(patterns) < mr.MAX_PATTERNS
			if ok {
				_, err := append(&patterns, value)
				ok = err == nil
			}
		case .Limit:
			n, parsed := mr.parse_positive(value)
			if verb == .History {
				ok = parsed || value == "0"
				ranged = value == "0" || n > mr.MAX_HISTORY_LIMIT
			} else {
				ok = parsed && n <= mr.MAX_LIMIT
			}
			cmd.limit = int(n)
		case .Max_Payload_Bytes:
			n, parsed := mr.parse_positive(value)
			ok = parsed && n <= mr.MAX_PAYLOAD_BYTES
			cmd.max_payload = int(n)
		case .Before_Version:
			cmd.before_version, ok = mr.parse_positive(value)
		case .Version:
			cmd.version, ok = mr.parse_positive(value)
		case .Expected_Head_Version:
			cmd.expected_head, ok = mr.parse_positive(value)
		case .Through_Version:
			cmd.through_version, ok = mr.parse_positive(value)
		case .Output:
			// Text is recognized so that the policy can refuse it.
			output = .Text if value == "text" else .Json
			ok = value == "json" || value == "text"
		case .Clear_Files, .Dry_Run:
		}
		if !ok {
			return {}, {}, .Bad
		}
	}
	if positionals != 1 || !mr.valid_memory_id(cmd.memory_id) {
		return {}, {}, .Bad
	}
	// Only usage outcomes apply here. They do not depend on HOME or storage.
	facts := Legacy_Facts{verb = verb, db_exists = true, output = output}
	if .Memory_Root in seen {
		facts.root_arg = .Relative if relative else .Absolute
	}
	switch {
	case .Payload_Json in seen && .Payload_File in seen:
		facts.payload = .Both
	case .Payload_Json in seen:
		facts.payload = .Inline
	case .Payload_File in seen:
		facts.payload = .File
	}
	early := decide_legacy_policy(facts).outcome
	if verb == .Retire_History && (early == .Usage_Incomplete || required - seen != {}) {
		return cmd, {}, .Incomplete
	}
	if required - seen != {} || early == .Usage_Bad {
		return {}, {}, .Bad
	}
	if .Clear_Files in seen && .File in seen {
		return {}, {}, .Bad
	}
	meta.has_explicit_root = .Memory_Root in seen
	cmd.tags, cmd.files, cmd.patterns, cmd.related = tags[:], files[:], patterns[:], related[:]
	switch {
	case .Clear_Files in seen:
		cmd.files_mode = .Clear
	case .File in seen || verb == .Save:
		cmd.files_mode = .Replace
	case:
		cmd.files_mode = .Keep
	}
	if .Payload_Json in seen {
		canonical, err := mr.canonicalize(payload, allocator)
		if err != .None {
			return {}, {}, .Bad
		}
		cmd.payload = canonical
	}
	if ranged {
		return cmd, meta, .Range
	}
	return cmd, meta, .None
}

// Choose the owner of one memory command before stdin or any store access.
// update and history are evaluated by both grammars and exactly one may accept.
route :: proc(args: []string, allocator := context.allocator) -> Route {
	if len(args) == 0 {
		return .Raw
	}
	if args[0] == "topic" {return .Record}
	verb, known := verb_of(args[0])
	if !known {
		return .Raw
	}
	if verb != .Update && verb != .History {
		return .Record
	}
	// A bare history keeps its raw diagnostic.
	if (len(args) == 2 && is_help(args[1])) || (verb == .History && len(args) == 1) {
		return .Raw
	}
	_, raw := memorycli.parse(args)
	_, _, record := parse_request(args, true, allocator)
	owned := record == .None || record == .Range
	switch {
	case raw == .None && !owned:
		return .Raw
	case owned && raw != .None:
		return .Record
	}
	return .Reject
}
