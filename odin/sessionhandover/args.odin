package sessionhandover

// Admission of `noko session handover`. Parsing touches no file.

import wb "../workboard"
import wp "../workplan"
import "core:strings"
import "core:unicode/utf8"

DEFAULT_REASON :: "manual"
OPERATION :: "noko.session.handover"

USAGE :: "usage: noko session handover SESSION [--task ID] [--reason TEXT] [--sink command|file|git-ref|store]... [--output json|text] [--scope local] [--working-dir DIR] --store DIR --topic TOPIC --run-store DIR --profile local --target local --write --operation noko.session.handover --expected VERSION --request HEX --signature HEX\n"

@(private)
Option :: enum u8 {
	Task,
	Reason,
	Sink,
	Output,
	Scope,
	Working_Dir,
	Store,
	Topic,
	Run_Store,
	Profile,
	Target,
	Operation,
	Expected,
	Request,
	Signature,
	Write,
	Principal,
	Immediate,
	Execute,
	Destination,
}

@(private)
option_names := [Option]string {
	.Task        = "--task",
	.Reason      = "--reason",
	.Sink        = "--sink",
	.Output      = "--output",
	.Scope       = "--scope",
	.Working_Dir = "--working-dir",
	.Store       = "--store",
	.Topic       = "--topic",
	.Run_Store   = "--run-store",
	.Profile     = "--profile",
	.Target      = "--target",
	.Operation   = "--operation",
	.Expected    = "--expected",
	.Request     = "--request",
	.Signature   = "--signature",
	.Write       = "--write",
	.Principal   = "--principal",
	.Immediate   = "--immediate",
	.Execute     = "--execute",
	.Destination = "--destination",
}

// Borrowed views of the argument vector plus the decoded scalars.
Options :: struct {
	session:     u64,
	task:        Maybe(wb.Task_ID),
	reason:      string,
	sinks:       wb.Sinks,
	text:        bool,
	topic:       wb.Topic_ID,
	store:       string,
	run_store:   string,
	working_dir: string,
	scope:       string,
	profile:     string,
	target:      string,
	operation:   string,
	write:       bool,
	expected:    Maybe(u64),
	request:     string,
	signature:   string,
	refused:     bool, // a principal, immediate, execution or destination option
}

@(private)
decimal :: proc "contextless" (s: string) -> (u64, bool) {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {return 0, false}
	v: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

@(private)
text_ok :: proc(s: string) -> bool {
	if len(s) > wb.MAX_TEXT || !utf8.valid_string(s) {return false}
	return strings.index_byte(s, 0) < 0
}

@(private)
sink_of :: proc "contextless" (s: string) -> (wb.Sink, bool) {
	switch s {
	case "command": return .Command, true
	case "file": return .File, true
	case "git-ref", "gitRef": return .Git_Ref, true
	case "store": return .Store, true
	}
	return .Command, false
}

@(private)
is_flag :: proc "contextless" (o: Option) -> bool {
	return o == .Write || o == .Immediate || o == .Execute
}

parse_options :: proc(args: []string) -> (out: Options, ok: bool) {
	out.reason = DEFAULT_REASON
	seen: bit_set[Option]
	have_session := false
	i := 0
	for i < len(args) {
		word := args[i]
		i += 1
		if !strings.has_prefix(word, "-") {
			if have_session {return out, false}
			id, idok := decimal(word)
			if !idok || id == 0 {return out, false}
			out.session, have_session = id, true
			continue
		}
		name, value := word, ""
		attached := false
		if eq := strings.index_byte(word, '='); eq >= 0 {
			name, value, attached = word[:eq], word[eq + 1:], true
		}
		option: Option
		known := false
		for candidate in Option {
			if option_names[candidate] == name {
				option, known = candidate, true
				break
			}
		}
		if !known {return out, false}
		if option in seen && option != .Sink {return out, false}
		seen += {option}
		if is_flag(option) {
			if attached {return out, false}
		} else if !attached {
			if i >= len(args) {return out, false}
			value = args[i]
			i += 1
		}
		if !is_flag(option) && option != .Reason && value == "" {return out, false}
		switch option {
		case .Task:
			id, idok := decimal(value)
			if !idok || id == 0 {return out, false}
			out.task = wb.Task_ID(id)
		case .Reason:
			if !text_ok(value) {return out, false}
			out.reason = value
		case .Sink:
			sink, sok := sink_of(value)
			if !sok {return out, false}
			out.sinks += {sink}
		case .Output:
			if value != "json" && value != "text" {return out, false}
			out.text = value == "text"
		case .Scope: out.scope = value
		case .Working_Dir: out.working_dir = value
		case .Store: out.store = value
		case .Topic:
			topic, tok := wb.topic_make(value)
			if !tok {return out, false}
			out.topic = topic
		case .Run_Store: out.run_store = value
		case .Profile: out.profile = value
		case .Target: out.target = value
		case .Operation: out.operation = value
		case .Expected:
			version, vok := decimal(value)
			if !vok {return out, false}
			out.expected = version
		case .Request: out.request = value
		case .Signature: out.signature = value
		case .Write: out.write = true
		case .Principal, .Immediate, .Execute, .Destination: out.refused = true
		}
	}
	// A refused option is reported as such even without the other operands.
	if out.refused {return out, true}
	complete := have_session && out.store != "" && out.run_store != "" && out.topic.n != 0 &&
		out.request != "" && out.signature != ""
	return out, complete
}

@(private)
nibble :: proc "contextless" (c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

@(private)
hex_into :: proc "contextless" (text: string, dst: []u8) -> bool {
	if len(text) % 2 != 0 || len(text) / 2 != len(dst) {return false}
	for i in 0 ..< len(dst) {
		hi, hok := nibble(text[2 * i])
		lo, lok := nibble(text[2 * i + 1])
		if !hok || !lok {return false}
		dst[i] = hi << 4 | lo
	}
	return true
}

// Decode the canonical intent and detached signature. The intent borrows its
// reason from wire, which must outlive it.
decode_signed :: proc(request_hex, signature_hex: string, wire: []u8) -> (intent: wb.Session_Intent, sig: wb.Signature, ok: bool) {
	if len(request_hex) == 0 || len(request_hex) % 2 != 0 || len(request_hex) / 2 > len(wire) {return}
	bytes := wire[:len(request_hex) / 2]
	if !hex_into(request_hex, bytes) || !hex_into(signature_hex, sig[:]) {return}
	intent, ok = wb.session_parse(bytes)
	return
}

// Every supplied argument must equal the signed intent.
arguments_match :: proc(o: ^Options, intent: ^wb.Session_Intent) -> bool {
	expected, granted := o.expected.?
	return granted && intent.action == .Request && intent.run_id == o.session && intent.topic == o.topic &&
		intent.reason == o.reason && intent.sinks == o.sinks && intent.version == expected
}

request_of :: proc(o: ^Options, intent: wb.Session_Intent, sig: wb.Signature) -> wp.Session_Req {
	expected := o.expected.? or_else 0
	return wp.Session_Req{signed = intent, sig = sig, expected = expected, task = o.task}
}

// Lexical join of a selected directory to an absolute base. Dot components are
// refused in every relative part.
join_directory :: proc(base, value: string, allocator := context.allocator) -> (string, bool) {
	if value == "" {return "", false}
	rest := value
	for part in strings.split_iterator(&rest, "/") {
		if part == "." || part == ".." {return "", false}
	}
	if value[0] == '/' {
		out, err := strings.clone(value, allocator)
		return out, err == .None
	}
	if base == "" || base[0] != '/' {return "", false}
	out, err := strings.concatenate({strings.trim_right(base, "/"), "/", value}, allocator)
	return out, err == .None
}
