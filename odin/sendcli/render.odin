package sendcli

// Deterministic reports. Object keys are written in sorted order. Nothing is
// rendered until the whole result is decided, so no partial output exists.

import instruction "../instruction"
import "core:strings"

Kind :: enum u8 {
	Refused,
	Detached,
	Completed,
	Status,
}

// A self contained result with no heap owner. Output bytes exist only for a
// completed and disclosed result.
Reply :: struct {
	kind:     Kind,
	reason:   string, // static slug of a refusal
	has_id:   bool,
	id:       instruction.ID,
	state:    instruction.State,
	bot:      u64,
	topic_n:  int,
	topic:    [instruction.MAX_TOPIC]u8,
	output_n: int,
	output:   [instruction.MAX_TEXT]u8,
}

reply_topic :: proc(r: ^Reply) -> string {
	return string(r.topic[:r.topic_n])
}

reply_output :: proc(r: ^Reply) -> string {
	return string(r.output[:r.output_n])
}

// A claim left by a dead process reads as pending. A started row without a
// receipt reads as indeterminate.
state_name :: proc(s: instruction.State) -> string {
	switch s {
	case .Absent: return "absent"
	case .Pending, .Claimed: return "pending"
	case .Started: return "indeterminate"
	case .Completed: return "completed"
	case .Denied: return "denied"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	}
	return "absent"
}

@(private)
put :: proc(b: ^strings.Builder, parts: ..string) {
	for part in parts {strings.write_string(b, part)}
}

@(private)
quoted :: proc(b: ^strings.Builder, text: string) {
	digits := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch {
		case c == '"': put(b, `\"`)
		case c == '\\': put(b, `\\`)
		case c == '\n': put(b, `\n`)
		case c == '\r': put(b, `\r`)
		case c == '\t': put(b, `\t`)
		case c < 0x20:
			put(b, `\u00`)
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 0xf])
		case: strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private)
routing :: proc(b: ^strings.Builder, r: ^Reply, id: string) {
	put(b, `{"bot_id":`)
	strings.write_u64(b, r.bot)
	put(b, `,"drone_id":`)
	quoted(b, id)
	put(b, `,"placement_node":"local","topic":`)
	quoted(b, reply_topic(r))
	put(b, "}")
}

// Fill standard output and standard error for one reply and return the exit
// status.
render :: proc(r: ^Reply, format: Format, out, err: ^strings.Builder) -> int {
	text_id: [36]u8
	id := instruction.id_format(r.id, &text_id)
	switch r.kind {
	case .Refused:
		if format == .Jsonl {
			put(out, `{"message":`)
			quoted(out, r.reason)
			put(out, `,"type":"error"}`, "\n")
		} else {
			put(err, "noko: send: ", r.reason, "\n")
			if r.has_id {put(err, "drone_id: ", id, "\n")}
		}
		return 1
	case .Detached:
		switch format {
		case .Text:
			put(out, "bot_id: ")
			strings.write_u64(out, r.bot)
			put(out, "\ntopic: ", reply_topic(r), "\ndrone_id: ", id, "\nplacement_node: local\n")
		case .Json:
			routing(out, r, id)
			put(out, "\n")
		case .Jsonl:
			put(out, `{"data":`)
			routing(out, r, id)
			put(out, `,"type":"detached"}`, "\n")
		}
	case .Completed:
		switch format {
		case .Text:
			put(out, reply_output(r))
			put(err, "drone_id: ", id, "\nstate: completed\n")
		case .Json:
			put(out, `{"drone_id":`)
			quoted(out, id)
			put(out, `,"output":`)
			quoted(out, reply_output(r))
			put(out, "}\n")
		case .Jsonl:
			put(out, `{"data":`)
			routing(out, r, id)
			put(out, `,"type":"routing"}`, "\n", `{"drone_id":`)
			quoted(out, id)
			put(out, `,"state":"started","type":"progress"}`, "\n", `{"body":`)
			quoted(out, reply_output(r))
			put(out, `,"type":"output"}`, "\n", `{"drone_id":`)
			quoted(out, id)
			put(out, `,"type":"completed"}`, "\n")
		}
	case .Status:
		if format == .Text {
			put(out, "drone_id: ", id, "\nstate: ", state_name(r.state), "\n")
		} else {
			put(out, `{"drone_id":`)
			quoted(out, id)
			put(out, `,"state":`)
			quoted(out, state_name(r.state))
			if format == .Jsonl {put(out, `,"type":"status"`)}
			put(out, "}\n")
		}
	}
	return 0
}
