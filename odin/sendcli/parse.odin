// `noko send`. Parsing and rendering are portable and pure. They borrow argv,
// never echo it in a usage failure and reject every malformed form before any
// store IO.
package sendcli

import instruction "../instruction"
import wb "../workboard"
import "core:unicode/utf8"

// The only workflow a local send can execute.
WORKFLOW :: "delegated"
MAX_HOST_PATH :: instruction.MAX_PATH

Command :: enum u8 {
	Submit,
	Resume,
	Status,
}

Delivery :: enum u8 {
	Ordinary,
	Detach,
	Immediate,
}

Format :: enum u8 {
	Text,
	Json,
	Jsonl,
}

Request :: struct {
	command:     Command,
	delivery:    Delivery,
	format:      Format,
	text:        string,
	host:        string,
	workflow:    string,
	working_dir: string,
	node:        string,
	local:       bool,
	has_topic:   bool,
	topic:       wb.Topic_ID,
	after:       [instruction.MAX_AFTER]instruction.ID,
	after_count: int,
	id:          instruction.ID,
}

HELP :: `noko send: hand one owner authorized instruction to a private local host
  noko send TEXT --host DIR [--topic SLUG] [--workflow delegated] [--working-dir DIR]
      [--local | --node ENV] [--after ID]... [--detach | --immediate]
      [--output text|json|jsonl]
  noko send --resume ID --host DIR [--output text|json|jsonl]
  noko send --status ID --host DIR [--output text|json|jsonl]
The host directory holds offline enrollment records. No signing key is read.
Remote nodes and workflows other than delegated are not supported.
Without --host, send gives TEXT to a real local agent and prints its answer:
  noko send TEXT --authorize-launch --agent PROFILE --executable EXE [--home DIR]
      [--model MODEL] [--access LEVEL] [--working-dir DIR] [--topic SLUG]
      [--deadline-ms N] [--local] [--detach] [--output text|json|jsonl]
  noko send --serve [--once]
PROFILE is claude-code, codex, antigravity, cursor, pi-rpc, cursor-acp, kiro-acp,
opencode-acp or muse-acp. LEVEL is read-only, workspace-write or the default
danger-full-access. --detach needs a running "noko send --serve".
`

path_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > MAX_HOST_PATH || path[0] != '/' || !utf8.valid_string(path) {return false}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {continue}
		part := path[start:i]
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {return false}
		start = i + 1
	}
	for c in transmute([]u8)path {
		if c < 0x20 || c == 0x7f {return false}
	}
	return true
}

@(private)
word_ok :: proc(text: string) -> bool {
	if len(text) < 1 || len(text) > 64 {return false}
	for c in transmute([]u8)text {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_' || c == '.') {return false}
	}
	return true
}

// A slug or the canonical topic: form, normalized once.
@(private)
topic_of :: proc(text: string) -> (wb.Topic_ID, bool) {
	prefix := wb.TOPIC_PREFIX
	if len(text) >= len(prefix) && text[:len(prefix)] == prefix {return wb.topic_make(text)}
	joined: [len(wb.TOPIC_PREFIX) + wb.MAX_TOPIC_SLUG]u8
	if len(text) == 0 || len(text) > wb.MAX_TOPIC_SLUG {return {}, false}
	n := copy(joined[:], prefix)
	n += copy(joined[n:], text)
	return wb.topic_make(string(joined[:n]))
}

Flag :: enum u8 {
	Host,
	Topic,
	Workflow,
	Working_Dir,
	Local,
	Node,
	After,
	Detach,
	Immediate,
	Output,
	Resume,
	Status,
}

@(private, rodata)
FLAG_NAMES := [Flag]string {
	.Host        = "--host",
	.Topic       = "--topic",
	.Workflow    = "--workflow",
	.Working_Dir = "--working-dir",
	.Local       = "--local",
	.Node        = "--node",
	.After       = "--after",
	.Detach      = "--detach",
	.Immediate   = "--immediate",
	.Output      = "--output",
	.Resume      = "--resume",
	.Status      = "--status",
}

// args are the arguments after `send`.
parse :: proc(args: []string) -> (q: Request, ok: bool) {
	seen: bit_set[Flag;u16]
	words := 0
	i := 0
	for i < len(args) {
		arg := args[i]
		i += 1
		if len(arg) == 0 {return {}, false}
		if arg[0] != '-' {
			words += 1
			q.text = arg
			continue
		}
		flag: Flag
		found := false
		for f in Flag {
			if FLAG_NAMES[f] == arg {
				flag, found = f, true
				break
			}
		}
		if !found || (flag != .After && flag in seen) {return {}, false}
		seen += {flag}
		if flag == .Local || flag == .Detach || flag == .Immediate {continue}
		if i >= len(args) {return {}, false}
		value := args[i]
		i += 1
		if len(value) == 0 || value[0] == '-' {return {}, false}
		switch flag {
		case .Host: q.host = value
		case .Topic:
			q.topic = topic_of(value) or_return
			q.has_topic = true
		case .Workflow:
			if !word_ok(value) {return {}, false}
			q.workflow = value
		case .Working_Dir:
			if !path_ok(value) {return {}, false}
			q.working_dir = value
		case .Node:
			if !word_ok(value) {return {}, false}
			q.node = value
		case .After:
			id := instruction.id_parse(value) or_return
			if q.after_count >= instruction.MAX_AFTER {return {}, false}
			for k in 0 ..< q.after_count {
				if q.after[k] == id {return {}, false}
			}
			q.after[q.after_count] = id
			q.after_count += 1
		case .Output:
			switch value {
			case "text": q.format = .Text
			case "json": q.format = .Json
			case "jsonl": q.format = .Jsonl
			case: return {}, false
			}
		case .Resume, .Status:
			q.id = instruction.id_parse(value) or_return
		case .Local, .Detach, .Immediate:
		}
	}
	if .Host not_in seen || !path_ok(q.host) {return {}, false}
	if .Resume in seen || .Status in seen {
		if .Resume in seen && .Status in seen {return {}, false}
		other := seen - {.Host, .Output, .Resume, .Status}
		if words != 0 || other != {} {return {}, false}
		q.command = .Resume in seen ? Command.Resume : Command.Status
		return q, true
	}
	if words != 1 || !wb.text_valid(q.text) {return {}, false}
	if .Local in seen && .Node in seen {return {}, false}
	if .Detach in seen && .Immediate in seen {return {}, false}
	q.local = .Local in seen
	if .Detach in seen {q.delivery = .Detach}
	if .Immediate in seen {q.delivery = .Immediate}
	return q, true
}
