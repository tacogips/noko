// Package eventsserve holds the pure decisions of `noko events emit` and
// `noko events serve`. It takes values and returns values. It opens no file,
// socket or database and reads no clock or environment. Strings are borrowed
// from the caller unless a procedure takes an allocator.
package eventsserve

import "core:strings"
import "core:unicode/utf8"

MIN_LIMIT :: 1
MAX_LIMIT :: 1000
CHANNEL_STDIN :: "stdin"

Verb :: enum u8 {
	Emit,
	Serve,
}

VERB_NAMES := [Verb]string {
	.Emit  = "emit",
	.Serve = "serve",
}

Scope :: enum u8 {
	Auto,
	Project,
	User,
}

// The launch grant of agent runs. Strings are borrowed from argv.
Grant_Options :: struct {
	authorized:                   bool,
	claude, workdir, home, model: string,
	limit:                        Agent_Access, // Danger_Full_Access when absent
	max_steps:                    u32, // 256 when absent
	deadline_ms:                  u64, // 300000 when absent
}

Options :: struct {
	verb:          Verb,
	help:          bool,
	source_grants: bool, // serve only, explicit source authority
	remote_sources, chat_replies: bool,
	read_only:     bool, // --read-only or --dry-run
	scope:         Scope,
	output:        string,
	event_file:    string, // --event-file wins over --file
	file:          string,
	mock_scenario: string,
	channel:       string,
	has_channel:   bool,
	limit:         int, // zero when absent
	source:        string, // emit operand
	routine_store: string, // serve only, borrowed from argv
	redispatch, retry_key: string, // exact borrowed argv values
	grant:         Grant_Options,
}

// reason is static. name is the offending option without its dashes.
Fault :: struct {
	reason: string,
	name:   string,
}

@(private)
Value_Option :: enum u8 {
	Scope,
	Output,
	Event_File,
	File,
	Mock_Scenario,
	Status,
	Limit,
	Channel,
	Claude,
	Workdir,
	Home,
	Model,
	Max_Agent_Sandbox,
	Max_Steps,
	Deadline_Ms,
	Routine_Store,
	Redispatch,
	Retry_Key,
}

@(private)
GRANT_VALUES :: bit_set[Value_Option]{.Claude, .Workdir, .Home, .Model, .Max_Agent_Sandbox, .Max_Steps, .Deadline_Ms}

@(private)
VALUE_NAMES := [Value_Option]string {
	.Scope         = "scope",
	.Output        = "output",
	.Event_File    = "event-file",
	.File          = "file",
	.Mock_Scenario = "mock-scenario",
	.Status        = "status",
	.Limit         = "limit",
	.Channel       = "runtime-environment-channel",
	.Claude            = "claude",
	.Workdir           = "workdir",
	.Home              = "home",
	.Model             = "model",
	.Max_Agent_Sandbox = "max-agent-sandbox",
	.Max_Steps         = "max-steps",
	.Deadline_Ms       = "deadline-ms",
	.Routine_Store     = "routine-store",
	.Redispatch        = "redispatch",
	.Retry_Key         = "retry-key",
}

@(private)
is_flag :: proc(arg: string) -> bool {
	return arg == "--help" || arg == "--read-only" || arg == "--dry-run" || arg == "--authorize-launch" || arg == "--source-grants" || arg == "--remote-sources" || arg == "--chat-replies"
}

// True when the first operand of an events tail is emit or serve. Option
// values are consumed first, so another verb whose argument says emit is not
// claimed.
claims :: proc(args: []string) -> bool {
	if len(args) == 1 && args[0] == CHILD_VERB {
		return true
	}
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if strings.has_prefix(arg, "--") {
			if !is_flag(arg) && strings.index_byte(arg, '=') < 0 && i + 1 < len(args) && !strings.has_prefix(args[i + 1], "--") {
				i += 1
			}
			continue
		}
		if arg == "-h" {
			continue
		}
		return arg == VERB_NAMES[.Emit] || arg == VERB_NAMES[.Serve]
	}
	return false
}

parse_limit :: proc(text: string) -> (int, bool) {
	if len(text) == 0 {
		return 0, false
	}
	n := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		n = n * 10 + int(c - '0')
		if n > MAX_LIMIT {
			return 0, false
		}
	}
	return n, n >= MIN_LIMIT
}

// Unsigned decimal from 1 to high. The check precedes the multiply.
@(private)
parse_bounded :: proc "contextless" (text: string, high: u64) -> (u64, bool) {
	if len(text) == 0 {
		return 0, false
	}
	n: u64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		digit := u64(c - '0')
		if n > (high - digit) / 10 {
			return 0, false
		}
		n = n * 10 + digit
	}
	return n, n >= 1
}

@(private)
apply_value :: proc(out: ^Options, option: Value_Option, value: string) -> string {
	switch option {
	case .Limit:
		n, ok := parse_limit(value)
		if !ok {
			return "--limit must be between 1 and 1000"
		}
		out.limit = n
	case .Output:
		if value != "json" && value != "jsonl" && value != "text" && value != "table" {
			return "invalid output format"
		}
		out.output = value
	case .Scope:
		switch value {
		case "project":
			out.scope = .Project
		case "user":
			out.scope = .User
		case "all", "auto":
			out.scope = .Auto
		case:
			return "invalid scope"
		}
	case .Status:
		if value != "dispatched" && value != "skipped" && value != "failed" {
			return "invalid event status"
		}
	case .Event_File:
		out.event_file = value
	case .File:
		out.file = value
	case .Mock_Scenario:
		out.mock_scenario = value
	case .Channel:
		// The serve host validates the channel before it binds.
		out.channel, out.has_channel = value, true
	case .Claude:
		out.grant.claude = value
	case .Workdir:
		out.grant.workdir = value
	case .Home:
		out.grant.home = value
	case .Model:
		out.grant.model = value
	case .Max_Agent_Sandbox:
		level, ok := agent_level_parse(value)
		if !ok {
			return "invalid agent sandbox level"
		}
		out.grant.limit = level
	case .Max_Steps:
		n, ok := parse_bounded(value, MAX_AGENT_STEPS)
		if !ok {
			return "--max-steps must be between 1 and 256"
		}
		out.grant.max_steps = u32(n)
	case .Deadline_Ms:
		n, ok := parse_bounded(value, MAX_AGENT_DEADLINE_MS)
		if !ok {
			return "--deadline-ms must be between 1 and 86399000"
		}
		out.grant.deadline_ms = n
	case .Redispatch:
		out.redispatch = value
	case .Retry_Key:
		out.retry_key = value
	case .Routine_Store:
		// The serve host checks that the path is absolute.
		out.routine_store = value
	}
	return ""
}

// args is the whole tail after `events`. An empty reason means success.
parse_args :: proc(args: []string) -> (out: Options, fault: Fault) {
	seen: bit_set[Value_Option]
	operands: [2]string
	count := 0
	out.grant = {limit = .Danger_Full_Access, max_steps = MAX_AGENT_STEPS, deadline_ms = DEFAULT_AGENT_DEADLINE_MS}
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		switch arg {
		case "--help", "-h":
			out.help = true
			continue
		case "--read-only", "--dry-run":
			out.read_only = true
			continue
		case "--source-grants":
			if out.source_grants {
				return out, {reason = "duplicate option", name = "source-grants"}
			}
			out.source_grants = true
			continue
		case "--remote-sources":
			if out.remote_sources do return out, {reason = "duplicate option", name = "remote-sources"}
			out.remote_sources = true
			continue
		case "--chat-replies":
			if out.chat_replies do return out, {reason = "duplicate option", name = "chat-replies"}
			out.chat_replies = true
			continue
		case "--authorize-launch":
			if out.grant.authorized {
				return out, {reason = "duplicate option", name = "authorize-launch"}
			}
			out.grant.authorized = true
			continue
		}
		if len(arg) < 2 || arg[0] != '-' {
			if count < len(operands) {
				operands[count] = arg
			}
			count += 1
			continue
		}
		if len(arg) < 3 || arg[1] != '-' {
			return out, {reason = "invalid option"}
		}
		name, value := arg[2:], ""
		attached := strings.index_byte(name, '=')
		if attached >= 0 {
			name, value = name[:attached], name[attached + 1:]
			if value == "" {
				return out, {reason = "invalid option"}
			}
		}
		option: Value_Option
		known := false
		for candidate, each in VALUE_NAMES {
			if candidate == name {
				option, known = each, true
				break
			}
		}
		if !known {
			return out, {reason = "unknown option", name = name}
		}
		if attached < 0 {
			if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") || args[i + 1] == "" {
				return out, {reason = "option requires a value", name = name}
			}
			i += 1
			value = args[i]
		}
		if reason := apply_value(&out, option, value); reason != "" {
			return out, {reason = reason}
		}
		if option in seen {
			return out, {reason = "duplicate option", name = name}
		}
		seen += {option}
	}
	if count == 0 || (operands[0] != VERB_NAMES[.Emit] && operands[0] != VERB_NAMES[.Serve]) {
		return out, {reason = "invalid event command arguments"}
	}
	out.verb = .Emit if operands[0] == VERB_NAMES[.Emit] else .Serve
	if out.verb == .Emit && out.source_grants {
		return out, {reason = "--source-grants belongs to events serve"}
	}
	if out.verb == .Emit && (out.remote_sources || out.chat_replies) {
		return out, {reason = "remote options belong to events serve"}
	}
	if out.help {
		return out, {}
	}
	if !remote_options_valid(out) || (out.remote_sources && .Status in seen) {
		return out, {reason = "remote sources require source grants, stdin and ordinary serve"}
	}
	if out.verb == .Emit && .Routine_Store in seen {
		return out, {reason = "--routine-store belongs to events serve"}
	}
	wanted := 2 if out.verb == .Emit else 1
	if count != wanted {
		return out, {reason = "invalid event command arguments"}
	}
	if out.verb == .Emit {
		out.source = operands[1]
	}
	redispatch := bit_set[Value_Option]{.Redispatch, .Retry_Key}
	if seen & redispatch != {} {
		allowed := redispatch | {.Scope, .Output} | GRANT_VALUES
		if seen & redispatch != redispatch || seen & ~allowed != {} || out.verb != .Emit ||
		   out.read_only || out.scope == .Auto || out.source == "" || !utf8.valid_string(out.redispatch) ||
		   !retry_key_valid(out.retry_key) {
			return out, {reason = "invalid redispatch arguments"}
		}
	}
	// A grant is whole or absent. Part of one never runs anything.
	needed := bit_set[Value_Option]{.Claude, .Workdir, .Home}
	if out.grant.authorized {
		if seen & needed != needed {
			return out, {reason = "incomplete launch grant"}
		}
	} else if seen & GRANT_VALUES != {} {
		return out, {reason = "incomplete launch grant"}
	}
	return out, {}
}


// Also used by the loaded serve entry.
remote_options_valid :: proc(o: Options) -> bool {
	if o.chat_replies && !o.remote_sources do return false
	if !o.remote_sources do return true
	return o.verb == .Serve && o.source_grants && o.has_channel && o.channel == CHANNEL_STDIN &&
		o.mock_scenario == "" && o.event_file == "" && o.file == "" && o.redispatch == "" && o.retry_key == ""
}
