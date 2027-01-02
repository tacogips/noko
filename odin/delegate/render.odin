// Every byte `send` and `drone` print. Builders only; object keys are sorted,
// as Rust sorted them.
package delegate

import "../agentaccess"
import specialistcli "../specialistcli"
import "core:strings"

@(private)
quoted :: proc(b: ^strings.Builder, s: string) {
	specialistcli.write_string(b, s)
}

@(private)
field :: proc(b: ^strings.Builder, key, value: string) {
	strings.write_string(b, key)
	strings.write_string(b, ": ")
	strings.write_string(b, value)
	strings.write_byte(b, '\n')
}

@(private)
number :: proc(b: ^strings.Builder, n: i64) {
	strings.write_i64(b, n)
}

truncated :: proc(r: Record) -> bool {
	return r.state == .Truncated
}

// One record as an object with sorted keys.
render_record_json :: proc(b: ^strings.Builder, r: Record) {
	strings.write_string(b, `{"access":`)
	quoted(b, agentaccess.name(r.access.level))
	strings.write_string(b, `,"access_source":`)
	quoted(b, agentaccess.source_name(r.access.source))
	strings.write_string(b, `,"agent":`)
	quoted(b, agent_name(r.agent))
	strings.write_string(b, `,"answer_bytes":`)
	number(b, r.answer_bytes)
	strings.write_string(b, `,"answer_total_bytes":`)
	number(b, r.answer_total)
	strings.write_string(b, `,"attempt":1,"cancel_requested":`)
	strings.write_string(b, r.cancel_requested ? "true" : "false")
	for pair in ([][2]string{
		{"created_at", r.created_at},
		{"detail", r.detail},
		{"id", r.id},
		{"model", r.model},
		{"reason", r.reason},
		{"state", state_name(r.state)},
		{"topic", r.topic},
	}) {
		strings.write_string(b, `,"`)
		strings.write_string(b, pair[0])
		strings.write_string(b, `":`)
		quoted(b, pair[1])
	}
	strings.write_string(b, `,"truncated":`)
	strings.write_string(b, truncated(r) ? "true" : "false")
	for pair in ([][2]string{{"updated_at", r.updated_at}, {"usage", r.usage}, {"working_dir", r.working_dir}}) {
		strings.write_string(b, `,"`)
		strings.write_string(b, pair[0])
		strings.write_string(b, `":`)
		quoted(b, pair[1])
	}
	strings.write_byte(b, '}')
}

render_list_text :: proc(b: ^strings.Builder, records: []Record) {
	for r in records {
		strings.write_string(b, r.id)
		strings.write_byte(b, ' ')
		strings.write_string(b, state_name(r.state))
		strings.write_byte(b, ' ')
		strings.write_string(b, r.topic)
		strings.write_byte(b, '\n')
	}
}

render_list_json :: proc(b: ^strings.Builder, records: []Record) {
	strings.write_string(b, `{"drones":[`)
	for r, i in records {
		if i > 0 {strings.write_byte(b, ',')}
		render_record_json(b, r)
	}
	strings.write_string(b, "]}\n")
}

render_status_text :: proc(b: ^strings.Builder, r: Record) {
	field(b, "Drone", r.id)
	field(b, "Topic", r.topic)
	field(b, "Status", state_name(r.state))
	field(b, "Attempt", "1")
	field(b, "Pending escalations", "0")
	field(b, "Agent", agent_name(r.agent))
	field(b, "Model", r.model)
	field(b, "Access", agentaccess.name(r.access.level))
	field(b, "Working directory", r.working_dir)
	if r.reason != "" {field(b, "Reason", r.reason)}
	if r.usage != "" {field(b, "Usage", r.usage)}
	if r.answer_total > 0 {
		strings.write_string(b, "Answer: ")
		number(b, r.answer_bytes)
		strings.write_string(b, " of ")
		number(b, r.answer_total)
		strings.write_string(b, " bytes\n")
	}
}

render_status_json :: proc(b: ^strings.Builder, r: Record, answer: string, has_answer: bool) {
	strings.write_string(b, `{"latest_progress":`)
	if r.events > 0 || r.elapsed_ms > 0 {
		strings.write_string(b, `{"elapsed_ms":`)
		number(b, r.elapsed_ms)
		strings.write_string(b, `,"events":`)
		number(b, r.events)
		strings.write_byte(b, '}')
	} else {
		strings.write_string(b, "null")
	}
	strings.write_string(b, `,"output":`)
	if has_answer {quoted(b, answer)} else {strings.write_string(b, "null")}
	strings.write_string(b, `,"pending_escalations":[],"record":`)
	render_record_json(b, r)
	strings.write_string(b, "}\n")
}

// --- send ---

render_drone_line :: proc(b: ^strings.Builder, id: string) {
	field(b, "Drone", id)
}

// The text form of a state change, written to stderr.
render_progress_text :: proc(b: ^strings.Builder, s: State) {
	field(b, "Progress", state_name(s))
}

render_progress_frame :: proc(b: ^strings.Builder, r: Record) {
	strings.write_string(b, `{"drone_id":`)
	quoted(b, r.id)
	strings.write_string(b, `,"elapsed_ms":`)
	number(b, r.elapsed_ms)
	strings.write_string(b, `,"events":`)
	number(b, r.events)
	strings.write_string(b, `,"state":`)
	quoted(b, state_name(r.state))
	strings.write_string(b, `,"type":"progress"}`)
	strings.write_byte(b, '\n')
}

@(private)
placement :: proc(b: ^strings.Builder, r: Record) {
	strings.write_string(b, `{"drone_id":`)
	quoted(b, r.id)
	strings.write_string(b, `,"placement_node":"local","topic":`)
	quoted(b, r.topic)
	strings.write_byte(b, '}')
}

render_routing_frame :: proc(b: ^strings.Builder, r: Record) {
	strings.write_string(b, `{"data":`)
	placement(b, r)
	strings.write_string(b, `,"type":"routing"}`)
	strings.write_byte(b, '\n')
}

render_receipt :: proc(b: ^strings.Builder, r: Record, format: Format) {
	switch format {
	case .Text:
		field(b, "topic", r.topic)
		field(b, "drone_id", r.id)
		field(b, "placement_node", "local")
	case .Json:
		placement(b, r)
		strings.write_byte(b, '\n')
	case .Jsonl:
		strings.write_string(b, `{"data":`)
		placement(b, r)
		strings.write_string(b, `,"type":"detached"}`)
		strings.write_byte(b, '\n')
	}
}

// The line that names why a drone did not complete.
ended_text :: proc(b: ^strings.Builder, r: Record) {
	strings.write_string(b, "drone ")
	strings.write_string(b, r.id)
	strings.write_string(b, " ended: ")
	strings.write_string(b, state_name(r.state))
	if r.reason != "" {
		strings.write_string(b, ": ")
		strings.write_string(b, r.reason)
	}
	if r.reason == "owner_lost" {
		strings.write_string(b, ": the owner stopped; the agent may still be running or may have finished")
	}
}

// The final output of a settled drone. `answer` is the stored part. The exit
// code is exit_of(r.state).
render_result :: proc(out, err: ^strings.Builder, r: Record, answer: string, format: Format) {
	switch r.state {
	case .Completed, .Truncated:
		switch format {
		case .Text:
			strings.write_string(out, answer)
		case .Json:
			strings.write_string(out, `{"drone_id":`)
			quoted(out, r.id)
			strings.write_string(out, `,"output":`)
			quoted(out, answer)
			if r.state == .Truncated {
				strings.write_string(out, `,"total_bytes":`)
				number(out, r.answer_total)
				strings.write_string(out, `,"truncated":true`)
			}
			strings.write_string(out, "}\n")
		case .Jsonl:
			strings.write_string(out, `{"body":`)
			quoted(out, answer)
			strings.write_string(out, `,"type":"output"}`)
			strings.write_byte(out, '\n')
			if r.state == .Truncated {
				strings.write_string(out, `{"drone_id":`)
				quoted(out, r.id)
				strings.write_string(out, `,"total_bytes":`)
				number(out, r.answer_total)
				strings.write_string(out, `,"type":"truncated"}`)
				strings.write_byte(out, '\n')
			} else {
				strings.write_string(out, `{"drone_id":`)
				quoted(out, r.id)
				strings.write_string(out, `,"type":"completed"}`)
				strings.write_byte(out, '\n')
			}
		}
		if r.state == .Truncated {
			strings.write_string(err, "noko: drone ")
			strings.write_string(err, r.id)
			strings.write_string(err, ": answer truncated: ")
			number(err, r.answer_bytes)
			strings.write_string(err, " of ")
			number(err, r.answer_total)
			strings.write_string(err, " bytes stored\n")
		}
	case .Queued, .Starting, .Running, .Failed_Error, .Cancelled, .Unknown:
		if format == .Jsonl {
			message_start := strings.builder_len(err^)
			ended_text(err, r)
			strings.write_string(out, `{"message":`)
			quoted(out, strings.to_string(err^)[message_start:])
			strings.write_string(out, `,"type":"error"}`)
			strings.write_byte(out, '\n')
		} else {
			message := strings.builder_make(context.temp_allocator)
			ended_text(&message, r)
			strings.write_string(err, strings.to_string(message))
		}
		strings.write_byte(err, '\n')
	}
}
