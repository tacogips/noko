// The grammar of the unsigned `send` and `drone` forms. Pure: it borrows argv
// and a usage failure never repeats an argument.
package delegate

import "../agentaccess"
import wb "../workboard"

DEFAULT_TOPIC :: "topic:general"

Launch_Request :: struct {
	text, executable, home, model, working_dir: string,
	agent:       Agent,
	access:      agentaccess.Access,
	topic:       wb.Topic_ID,
	deadline_ms: u64,
	detach:      bool,
	local:       bool,
	format:      Format,
}

Serve_Request :: struct {
	once: bool,
}

List_Request :: struct {
	topic:      wb.Topic_ID,
	has_topic:  bool,
	status:     string,
	format:     Format,
}

Status_Request :: struct {
	id:     string,
	follow: bool,
	format: Format,
}

Cancel_Request :: struct {
	id:     string,
	format: Format,
}

Command :: union {
	Launch_Request,
	Serve_Request,
	List_Request,
	Status_Request,
	Cancel_Request,
}

Usage :: enum u8 {
	None,
	Invalid,
	Authorize_Required,
	Agent_Required,
	Unsupported_Agent,
	Home_Required,
	Home_Refused,
}

Unsupported :: enum u8 {
	None,
	Node,
	Workflow,
	After,
}

// True unless the signed inbox command (sendcli) owns the arguments.
send_is_delegate :: proc(args: []string) -> bool {
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {return false}
	for a in args {
		if a == "--host" || a == "--resume" || a == "--status" {return false}
	}
	return true
}

// True for the store-less list, status and cancel forms.
drone_is_delegate :: proc(args: []string) -> bool {
	if len(args) == 0 {return false}
	switch args[0] {
	case "list", "status", "cancel":
	case: return false
	}
	for a in args[1:] {
		if a == "--store" || a == "--topics" || a == "--help" || a == "-h" {return false}
	}
	return true
}

topic_of :: proc(text: string) -> (wb.Topic_ID, bool) {
	prefix :: wb.TOPIC_PREFIX
	if len(text) >= len(prefix) && text[:len(prefix)] == prefix {return wb.topic_make(text)}
	joined: [len(wb.TOPIC_PREFIX) + wb.MAX_TOPIC_SLUG]u8
	if len(text) > wb.MAX_TOPIC_SLUG {return {}, false}
	n := copy(joined[:], prefix)
	n += copy(joined[n:], text)
	return wb.topic_make(string(joined[:n]))
}

@(private)
format_of :: proc(text: string, jsonl: bool) -> (Format, bool) {
	switch text {
	case "text": return .Text, true
	case "json": return .Json, true
	case "jsonl": return .Jsonl, jsonl
	}
	return .Text, false
}

@(private)
number_of :: proc(text: string) -> (u64, bool) {
	if len(text) == 0 || len(text) > 9 {return 0, false}
	n: u64
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
		n = n * 10 + u64(c - '0')
	}
	return n, true
}

@(private)
Option :: enum u8 {
	Authorize_Launch,
	Agent,
	Executable,
	Home,
	Model,
	Access,
	Working_Dir,
	Topic,
	Deadline_Ms,
	Local,
	Detach,
	Output,
	Node,
	Workflow,
	After,
}

@(private)
option_of :: proc(text: string) -> (Option, bool) {
	switch text {
	case "--authorize-launch": return .Authorize_Launch, true
	case "--agent":            return .Agent, true
	case "--executable":       return .Executable, true
	case "--home":             return .Home, true
	case "--model":            return .Model, true
	case "--access":           return .Access, true
	case "--working-dir":      return .Working_Dir, true
	case "--topic":            return .Topic, true
	case "--deadline-ms":      return .Deadline_Ms, true
	case "--local":            return .Local, true
	case "--detach":           return .Detach, true
	case "--output":           return .Output, true
	case "--node":             return .Node, true
	case "--workflow":         return .Workflow, true
	case "--after":            return .After, true
	}
	return .Authorize_Launch, false
}

// The arguments after `send`.
parse_send :: proc(args: []string) -> (command: Command, usage: Usage, unsupported: Unsupported) {
	if len(args) > 0 && args[0] == "--serve" {
		if len(args) == 1 {return Serve_Request{}, .None, .None}
		if len(args) == 2 && args[1] == "--once" {return Serve_Request{once = true}, .None, .None}
		return nil, .Invalid, .None
	}
	if len(args) == 0 || len(args[0]) == 0 || args[0][0] == '-' {return nil, .Invalid, .None}
	q := Launch_Request {
		text        = args[0],
		deadline_ms = DEFAULT_DEADLINE_MS,
		format      = .Text,
	}
	q.topic, _ = topic_of(DEFAULT_TOPIC)
	level_text: string
	agent_text: string
	seen: bit_set[Option;u16]
	refused: Unsupported
	i := 1
	for i < len(args) {
		option, known := option_of(args[i])
		if !known {return nil, .Invalid, .None}
		// --after may be given again; it is refused anyway.
		if option in seen && option != .After {return nil, .Invalid, .None}
		seen += {option}
		i += 1
		value: string
		switch option {
		case .Authorize_Launch, .Local, .Detach:
		case .Agent, .Executable, .Home, .Model, .Access, .Working_Dir, .Topic, .Deadline_Ms, .Output, .Node, .Workflow,
		     .After:
			if i >= len(args) || (len(args[i]) >= 2 && args[i][:2] == "--") {return nil, .Invalid, .None}
			value = args[i]
			i += 1
			if value == "" {return nil, .Invalid, .None}
		}
		switch option {
		case .Authorize_Launch:
		case .Agent: agent_text = value
		case .Executable: q.executable = value
		case .Home: q.home = value
		case .Model: q.model = value
		case .Access: level_text = value
		case .Working_Dir: q.working_dir = value
		case .Topic:
			topic, ok := topic_of(value)
			if !ok {return nil, .Invalid, .None}
			q.topic = topic
		case .Deadline_Ms:
			n, ok := number_of(value)
			if !ok || n < 1 || n > MAX_DEADLINE_MS {return nil, .Invalid, .None}
			q.deadline_ms = n
		case .Local: q.local = true
		case .Detach: q.detach = true
		case .Output:
			f, ok := format_of(value, true)
			if !ok {return nil, .Invalid, .None}
			q.format = f
		case .Node: refused = .Node
		case .Workflow: refused = .Workflow
		case .After: refused = .After
		}
	}
	access, access_ok := agentaccess.resolve(level_text, .Access in seen)
	if !access_ok {return nil, .Invalid, .None}
	q.access = access
	if refused != .None {return nil, .None, refused}
	if .Authorize_Launch not_in seen {return nil, .Authorize_Required, .None}
	if .Agent not_in seen || .Executable not_in seen {return nil, .Agent_Required, .None}
	agent, ok := agent_parse(agent_text)
	if !ok {return nil, .Unsupported_Agent, .None}
	q.agent = agent
	switch agent {
	case .Claude_Code, .Codex:
		if .Home not_in seen {return nil, .Home_Required, .None}
	case .Antigravity, .Cursor, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp:
		if .Home in seen {return nil, .Home_Refused, .None}
	}
	return q, .None, .None
}

@(private)
status_ok :: proc(text: string) -> bool {
	switch text {
	case "queued", "running", "waiting", "stalled", "disconnected", "completed", "failed", "cancelled", "truncated",
	     "unknown":
		return true
	}
	return false
}

// Whether a drone state is listed under a --status word.
status_matches :: proc(word: string, s: State) -> bool {
	switch word {
	case "queued": return s == .Queued || s == .Starting
	case "running": return s == .Running
	case "completed": return s == .Completed
	case "failed": return s == .Failed_Error
	case "cancelled": return s == .Cancelled
	case "truncated": return s == .Truncated
	case "unknown": return s == .Unknown
	}
	return false
}

// The arguments after `drone`: list, status or cancel.
parse_drone :: proc(args: []string) -> (command: Command, usage: Usage) {
	if len(args) == 0 {return nil, .Invalid}
	action := args[0]
	list := List_Request{}
	status := Status_Request{}
	cancel := Cancel_Request{}
	id: string
	have_output, have_topic, have_status, have_follow: bool
	format := Format.Text
	i := 1
	for i < len(args) {
		a := args[i]
		i += 1
		if len(a) >= 2 && a[:2] == "--" {
			value: string
			if a != "--follow" {
				if i >= len(args) || (len(args[i]) >= 2 && args[i][:2] == "--") {return nil, .Invalid}
				value = args[i]
				i += 1
			}
			switch {
			case a == "--output" && !have_output:
				f, ok := format_of(value, false)
				if !ok {return nil, .Invalid}
				format, have_output = f, true
			case a == "--topic" && action == "list" && !have_topic:
				topic, ok := topic_of(value)
				if !ok {return nil, .Invalid}
				list.topic, list.has_topic, have_topic = topic, true, true
			case a == "--status" && action == "list" && !have_status:
				if !status_ok(value) {return nil, .Invalid}
				list.status, have_status = value, true
			case a == "--follow" && action == "status" && !have_follow:
				status.follow, have_follow = true, true
			case:
				return nil, .Invalid
			}
			continue
		}
		if id != "" || a == "" {return nil, .Invalid}
		id = a
	}
	switch action {
	case "list":
		if id != "" {return nil, .Invalid}
		list.format = format
		return list, .None
	case "status":
		if id == "" {return nil, .Invalid}
		status.id, status.format = id, format
		return status, .None
	case "cancel":
		if id == "" {return nil, .Invalid}
		cancel.id, cancel.format = id, format
		return cancel, .None
	}
	return nil, .Invalid
}
