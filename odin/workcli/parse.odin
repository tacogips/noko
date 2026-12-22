// Argument parsing for `noko work`. Pure and portable: it borrows argv, never
// echoes it, and rejects every malformed form before any IO.
package workcli

import wb "../workboard"
import wp "../workplan"
import "core:unicode/utf8"

Usage :: enum u8 {
	None,
	Missing_Action,
	Unknown_Action,
	Unknown_Option,
	Repeated_Option,
	Missing_Value,
	Help_Not_Alone,
	Missing_Store,
	Invalid_Store,
	Missing_Topic,
	Invalid_Topic,
	Wrong_Arguments,
	Invalid_Number,
	Invalid_Kind,
	Invalid_Status,
	Invalid_Text,
	Write_Option_On_Read,
	Missing_Request,
	Missing_Signature,
	Invalid_Request,
	Invalid_Signature,
	Out_Of_Memory,
}

usage_text :: proc(u: Usage) -> string {
	switch u {
	case .None: return "no error"
	case .Missing_Action: return "missing action"
	case .Unknown_Action: return "unknown action"
	case .Unknown_Option: return "unknown option"
	case .Repeated_Option: return "repeated option"
	case .Missing_Value: return "option needs a value"
	case .Help_Not_Alone: return "--help must be the only argument after the action"
	case .Missing_Store: return "missing --store"
	case .Invalid_Store: return "--store must be an absolute path without dot, empty or control components"
	case .Missing_Topic: return "missing --topic"
	case .Invalid_Topic: return "--topic must be topic:SLUG with 1-64 lowercase letters, digits or hyphens"
	case .Wrong_Arguments: return "wrong number of arguments"
	case .Invalid_Number: return "numbers must be canonical unsigned decimals; identifiers start at 1"
	case .Invalid_Kind: return "kind must be folder, project or task"
	case .Invalid_Status: return "unknown status"
	case .Invalid_Text: return "text must be 1-4096 bytes of UTF-8 without control characters"
	case .Write_Option_On_Read: return "write options are not accepted by a read action"
	case .Missing_Request: return "missing --request"
	case .Missing_Signature: return "missing --signature"
	case .Invalid_Request: return "--request must be lowercase hex of one canonical signed request for this action"
	case .Invalid_Signature: return "--signature must be 128 lowercase hex digits"
	case .Out_Of_Memory: return "out of memory"
	}
	return "usage error"
}

Parsed :: struct {
	help:     bool,
	any_help: bool, // `noko work --help`: the action list
	op:       wp.Operation,
	json:     bool,
	store:    string, // borrowed from argv
	request:  wp.Request,
	cap:      wp.Capability, // store stays false until the host binds a descriptor
	wire:     [dynamic]u8, // decoded signed request, owned; payload and finding borrow it
}

MAX_PATH :: 1024
MAX_COMPONENT :: 255

// Absolute, canonical path: every component is non-empty, not "." or "..",
// and holds no control character. No trailing separator.
path_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > MAX_PATH || path[0] != '/' {return false}
	start := 1
	for i in 1 ..= len(path) {
		if i == len(path) || path[i] == '/' {
			comp := path[start:i]
			if len(comp) == 0 || len(comp) > MAX_COMPONENT || comp == "." || comp == ".." {return false}
			start = i + 1
		}
	}
	for c in transmute([]u8)path {
		if c < 0x20 || c == 0x7f {return false}
	}
	return utf8.valid_string(path)
}

// 1-4096 bytes of UTF-8 without any control, format or separator character
// and with a visible rune.
text_ok :: proc(text: string) -> bool {
	if !wb.text_valid(text) {return false}
	for r in text {
		if is_unsafe_rune(r) {return false}
	}
	return true
}

// Runes that can steer a terminal or reorder display.
is_unsafe_rune :: proc "contextless" (r: rune) -> bool {
	switch {
	case r < 0x20, r == 0x7f, r >= 0x80 && r <= 0x9f: return true
	case r == 0x061c, r == 0x200b, r == 0x200c, r == 0x200d, r == 0x200e, r == 0x200f: return true
	case r >= 0x2028 && r <= 0x202e: return true
	case r >= 0x2060 && r <= 0x2069: return true
	case r == 0xfeff, r == 0xfffd: return true
	}
	return false
}

// Canonical unsigned decimal: digits only, no sign or leading zero, no
// overflow past u64.
parse_u64 :: proc(text: string) -> (v: u64, ok: bool) {
	if len(text) == 0 || len(text) > 20 {return 0, false}
	if len(text) > 1 && text[0] == '0' {return 0, false}
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

@(private)
parse_id :: proc(text: string) -> (u64, bool) {
	v, ok := parse_u64(text)
	return v, ok && v != 0
}

// A positive canonical decimal task ID, the same validation as the CLI operands.
// Public so a bound host reuses it and never re-implements it.
parse_task_id :: proc(text: string) -> (wb.Task_ID, bool) {
	v, ok := parse_id(text)
	return wb.Task_ID(v), ok
}

Opt :: enum u8 {
	Store,
	Topic,
	Profile,
	Target,
	Operation,
	Expected,
	Json,
	Write,
	Request,
	Signature,
}

@(private)
opt_of :: proc(arg: string) -> (Opt, bool, bool) { 	// option, takes value, known
	switch arg {
	case "--store": return .Store, true, true
	case "--topic": return .Topic, true, true
	case "--profile": return .Profile, true, true
	case "--target": return .Target, true, true
	case "--operation": return .Operation, true, true
	case "--expected": return .Expected, true, true
	case "--json": return .Json, false, true
	case "--write": return .Write, false, true
	case "--request": return .Request, true, true
	case "--signature": return .Signature, true, true
	}
	return .Json, false, false
}

@(private)
arity :: proc(op: wp.Operation) -> (lo, hi: int) {
	switch op {
	case .Register, .List, .Lanes: return 0, 0
	case .Create: return 2, 3
	case .Retitle, .Move, .Locate, .Unlocate, .Link, .Promote: return 2, 2
	case .Status: return 3, 3
	case .Comment: return 2, 3
	case .Show, .Handover_Show: return 1, 1
	case .Assign, .Deliver, .Reject, .Retry, .Supersede, .Accept, .Reopen: return 0, 0
	}
	return 0, 0
}

@(private)
binding_of :: proc(text: string) -> wp.Binding {
	return text == "local" ? .Local : .Other
}

// args are the arguments after "work". Options come before the positionals,
// or before an explicit "--"; later words are always positional text.
parse :: proc(args: []string) -> (p: Parsed, why: Usage) {
	if len(args) == 0 {return {}, .Missing_Action}
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		p.help, p.any_help = true, true
		return
	}
	op, known := wp.op_parse(args[0])
	if !known {return {}, .Unknown_Action}
	p.op = op
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		p.help = true
		return
	}
	seen: bit_set[Opt;u16]
	values: [Opt]string
	i := 1
	for i < len(args) {
		arg := args[i]
		if arg == "--" {
			i += 1
			break
		}
		if len(arg) < 2 || arg[0] != '-' {break}
		if arg == "--help" || arg == "-h" {return {}, .Help_Not_Alone}
		opt, takes, ok := opt_of(arg)
		if !ok {return {}, .Unknown_Option}
		if opt in seen {return {}, .Repeated_Option}
		seen += {opt}
		i += 1
		if takes {
			if i >= len(args) {return {}, .Missing_Value}
			values[opt] = args[i]
			i += 1
		}
	}
	pos := args[i:]

	if .Store not_in seen {return {}, .Missing_Store}
	if !path_ok(values[.Store]) {return {}, .Invalid_Store}
	p.store = values[.Store]
	if .Topic not_in seen {return {}, .Missing_Topic}
	topic, tok := wb.topic_make(values[.Topic])
	if !tok {return {}, .Invalid_Topic}
	p.json = .Json in seen

	lo, hi := arity(op)
	if len(pos) < lo || len(pos) > hi {return {}, .Wrong_Arguments}

	edit := wp.is_edit(op)
	if !edit && (seen & {.Profile, .Target, .Operation, .Expected, .Write, .Request, .Signature}) != {} {return {}, .Write_Option_On_Read}
	signed_edit := wp.operation_action(op) != .None
	if !signed_edit && (seen & {.Request, .Signature}) != {} {return {}, .Unknown_Option}
	if signed_edit {
		if .Request not_in seen {return {}, .Missing_Request}
		if .Signature not_in seen {return {}, .Missing_Signature}
	}

	// Authority is built from explicit flags only; missing or mismatched
	// authority is a denial decided by workplan, not a usage error.
	p.cap.topic = topic
	if .Profile in seen {p.cap.profile = binding_of(values[.Profile])}
	if .Target in seen {p.cap.target = binding_of(values[.Target])}
	p.cap.write = .Write in seen
	if .Operation in seen {
		if granted, gok := wp.op_parse_id(values[.Operation]); gok {
			p.cap.op_grant, p.cap.op = .Named, granted
		} else {
			p.cap.op_grant = .Unknown
		}
	}
	if .Expected in seen {
		v, vok := parse_u64(values[.Expected])
		if !vok {return {}, .Invalid_Number}
		p.cap.has_expected, p.cap.expected = true, v
	}

	switch op {
	case .Register: p.request = wp.Register_Req{topic}
	case .List: p.request = wp.List_Req{topic}
	case .Lanes: p.request = wp.Lanes_Req{topic}
	case .Show:
		task, ok := parse_id(pos[0])
		if !ok {return {}, .Invalid_Number}
		p.request = wp.Show_Req{topic, wb.Task_ID(task)}
	case .Handover_Show:
		task, ok := parse_id(pos[0])
		if !ok {return {}, .Invalid_Number}
		p.request = wp.Handover_Show_Req{topic, wb.Task_ID(task)}
	case .Assign, .Deliver, .Reject, .Retry, .Supersede, .Accept, .Reopen:
		signed, swhy := parse_signed(op, values[.Request], values[.Signature], &p.wire)
		if swhy != .None {
			parsed_release(&p)
			return {}, swhy
		}
		p.request = signed
	case .Create:
		kind: wb.Kind
		switch pos[0] {
		case "folder": kind = .Folder
		case "project": kind = .Project
		case "task": kind = .Task
		case: return {}, .Invalid_Kind
		}
		if !text_ok(pos[1]) {return {}, .Invalid_Text}
		parent: u64
		if len(pos) == 3 {
			v, ok := parse_id(pos[2])
			if !ok {return {}, .Invalid_Number}
			parent = v
		}
		p.request = wp.Create_Req{topic, kind, pos[1], wb.Task_ID(parent)}
	case .Retitle:
		task, ok := parse_id(pos[0])
		if !ok {return {}, .Invalid_Number}
		if !text_ok(pos[1]) {return {}, .Invalid_Text}
		p.request = wp.Retitle_Req{topic, wb.Task_ID(task), pos[1]}
	case .Move:
		task, ok := parse_id(pos[0])
		if !ok {return {}, .Invalid_Number}
		parent: u64
		if pos[1] != "none" {
			v, pok := parse_id(pos[1])
			if !pok {return {}, .Invalid_Number}
			parent = v
		}
		p.request = wp.Move_Req{topic, wb.Task_ID(task), wb.Task_ID(parent)}
	case .Locate, .Unlocate:
		task, ok := parse_id(pos[0])
		parent, pok := parse_id(pos[1])
		if !ok || !pok {return {}, .Invalid_Number}
		if op == .Locate {
			p.request = wp.Locate_Req{topic, wb.Task_ID(task), wb.Task_ID(parent)}
		} else {
			p.request = wp.Unlocate_Req{topic, wb.Task_ID(task), wb.Task_ID(parent)}
		}
	case .Status:
		task, ok := parse_id(pos[0])
		if !ok {return {}, .Invalid_Number}
		status, sok := wb.status_parse(pos[1])
		if !sok {return {}, .Invalid_Status}
		rev, rok := parse_u64(pos[2])
		if !rok {return {}, .Invalid_Number}
		p.request = wp.Status_Req{topic, wb.Task_ID(task), status, rev}
	case .Link:
		from, ok := parse_id(pos[0])
		to, tok2 := parse_id(pos[1])
		if !ok || !tok2 {return {}, .Invalid_Number}
		p.request = wp.Link_Req{topic, wb.Task_ID(from), wb.Task_ID(to)}
	case .Comment:
		task, ok := parse_id(pos[0])
		if !ok {return {}, .Invalid_Number}
		if !text_ok(pos[1]) {return {}, .Invalid_Text}
		reply: u64
		if len(pos) == 3 {
			v, rok := parse_id(pos[2])
			if !rok {return {}, .Invalid_Number}
			reply = v
		}
		p.request = wp.Comment_Req{topic, wb.Task_ID(task), pos[1], wb.Comment_ID(reply)}
	case .Promote:
		task, ok := parse_id(pos[0])
		comment, cok := parse_id(pos[1])
		if !ok || !cok {return {}, .Invalid_Number}
		p.request = wp.Promote_Req{topic, wb.Task_ID(task), wb.Comment_ID(comment)}
	}
	return
}
