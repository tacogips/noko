#+build darwin
package main

// Task handover projections shared by `noko task` and `noko task serve`. Every
// value is copied into the caller's arena from a verified runhost result.

import "core:mem"
import "core:strings"
import runhost "../../runhost"
import th "../../taskhandover"
import gql "../../../vendor/odin-graphql/graphql"

// An object with copied members. ok is false on allocation failure.
task_object :: proc(arena: mem.Allocator, pairs: []gql.Field_Value) -> (gql.Value, bool) {
	out, err := make([]gql.Field_Value, len(pairs), arena)
	if err != nil { return {}, false }
	copy(out, pairs)
	return gql.v_obj(out), true
}

task_text_value :: proc(text: string, arena: mem.Allocator) -> (gql.Value, bool) {
	if len(text) == 0 { return gql.v_str(""), true }
	bytes, err := make([]u8, len(text), arena)
	if err != nil { return {}, false }
	copy(bytes, text)
	return gql.v_str(string(bytes)), true
}

task_code_name :: proc(code: runhost.Task_Code) -> (name, message: string) {
	switch code {
	case .None:          return "", ""
	case .Invalid_Input: return "invalid_input", "invalid handover input"
	case .Not_Found:     return "not_found", "handover was not found"
	case .Conflict:      return "conflict", "handover state conflicts with the request"
	case .Unauthorized:  return "unauthorized", "handover request is unauthorized"
	case .Internal:      return "internal", "handover provider failed"
	}
	return "internal", "handover provider failed"
}

task_errors_value :: proc(code: runhost.Task_Code, arena: mem.Allocator) -> (gql.Value, bool) {
	count := 0 if code == .None else 1
	items, err := make([]gql.Value, count, arena)
	if err != nil { return {}, false }
	if count == 1 {
		name, message := task_code_name(code)
		item, ok := task_object(arena, {{name = "code", value = gql.v_str(name)}, {name = "message", value = gql.v_str(message)}})
		if !ok { return {}, false }
		items[0] = item
	}
	return gql.v_list(items), true
}

// The requestTaskHandover payload. A failure clears every success member.
task_mutation_value :: proc(task: string, change: ^runhost.Task_Change, code: runhost.Task_Code, arena: mem.Allocator) -> (gql.Value, bool) {
	task_id, state, request := gql.v_null(), gql.v_null(), gql.v_null()
	if code == .None {
		ok_task, ok_id: bool
		task_id, ok_task = task_text_value(task, arena)
		request, ok_id = task_text_value(runhost.task_text(&change.id), arena)
		if !ok_task || !ok_id { return {}, false }
		state = gql.v_str("running")
	}
	errors, errors_ok := task_errors_value(code, arena)
	if !errors_ok { return {}, false }
	return task_object(arena, {
		{name = "taskId", value = task_id},
		{name = "taskState", value = state},
		{name = "decisionKind", value = gql.v_null()},
		{name = "requestId", value = request},
		{name = "errors", value = errors},
	})
}

task_u64_value :: proc(v: u64, arena: mem.Allocator) -> (gql.Value, bool) {
	text, ok := runtime_decimal(v, arena)
	return gql.v_str(text), ok
}

@(private = "file")
task_digest_value :: proc(digest: [32]u8, arena: mem.Allocator) -> (gql.Value, bool) {
	raw := digest
	text: [64]u8
	_ = th.hex_encode(text[:], raw[:])
	return task_text_value(string(text[:]), arena)
}

// The packet object in canonical member order, built from the verified inputs
// that produced the stored bytes. Stored JSON is never spliced.
@(private = "file")
task_packet_object :: proc(s: ^runhost.Task_Sealed, digest: gql.Value, arena: mem.Allocator) -> (gql.Value, bool) {
	p := runhost.task_sealed_packet(s)
	created, ok_created := task_text_value(p.created_at, arena)
	attempt, ok_attempt := task_text_value(p.from_attempt, arena)
	session, ok_session := task_u64_value(p.run_id, arena)
	id, ok_id := task_text_value(p.id, arena)
	request, ok_request := task_text_value(p.request_id, arena)
	task, ok_task := task_text_value(p.task_id, arena)
	step, ok_step := task_text_value(p.resume_step, arena)
	instance, ok_instance := task_digest_value(p.instance, arena)
	chain, ok_chain := task_digest_value(p.park_chain, arena)
	revision, ok_revision := task_digest_value(p.revision, arena)
	guard, ok_guard := task_object(arena, {})
	sinks, sinks_err := make([]gql.Value, 0, arena)
	if !ok_created || !ok_attempt || !ok_session || !ok_id || !ok_request || !ok_task || !ok_step ||
	   !ok_instance || !ok_chain || !ok_revision || !ok_guard || sinks_err != nil {
		return {}, false
	}
	contract, ok_contract := task_object(arena, {{name = "guardPolicy", value = guard}, {name = "resumeStepId", value = step}})
	workflow, ok_workflow := task_object(arena, {{name = "instance", value = instance}, {name = "parkChain", value = chain}, {name = "revision", value = revision}})
	reason: gql.Value
	ok_reason: bool
	if p.presence {
		traits, err := make([]gql.Value, 1, arena)
		if err != nil { return {}, false }
		traits[0] = gql.v_str(th.PRESENCE_TRAIT)
		presence, ok_presence := task_object(arena, {{name = "traits", value = gql.v_list(traits)}})
		if !ok_presence { return {}, false }
		reason, ok_reason = task_object(arena, {{name = "kind", value = gql.v_str(th.reason_kind(true))}, {name = "presence", value = presence}})
	} else {
		reason, ok_reason = task_object(arena, {
			{name = "kind", value = gql.v_str(th.reason_kind(false))},
			{name = "question", value = gql.v_str(th.question_text(false))},
			{name = "questionId", value = attempt},
		})
	}
	if !ok_contract || !ok_workflow || !ok_reason { return {}, false }
	return task_object(arena, {
		{name = "brief", value = gql.v_str(th.brief_text(p.presence))},
		{name = "contract", value = contract},
		{name = "createdAt", value = created},
		{name = "digest", value = digest},
		{name = "fromAttemptId", value = attempt},
		{name = "fromSessionId", value = session},
		{name = "generation", value = gql.v_int(i64(p.generation))},
		{name = "id", value = id},
		{name = "reason", value = reason},
		{name = "requestId", value = request},
		{name = "sinks", value = gql.v_list(sinks)},
		{name = "taskId", value = task},
		{name = "version", value = gql.v_int(1)},
		{name = "workflow", value = workflow},
	})
}

// The taskHandover payload. found is false for a null handover.
task_lookup_value :: proc(s: ^runhost.Task_Sealed, found: bool, code: runhost.Task_Code, arena: mem.Allocator) -> (gql.Value, bool) {
	handover := gql.v_null()
	if found && code == .None {
		digest, ok_digest := task_text_value(string(s.digest[:]), arena)
		id, ok_id := task_text_value(runhost.task_text(&s.handover), arena)
		task, ok_task := task_text_value(runhost.task_text(&s.task), arena)
		step, ok_step := task_text_value(runhost.task_text(&s.resume), arena)
		if !ok_digest || !ok_id || !ok_task || !ok_step { return {}, false }
		packet, ok_packet := task_packet_object(s, digest, arena)
		if !ok_packet { return {}, false }
		object, ok_object := task_object(arena, {
			{name = "handoverId", value = id},
			{name = "taskId", value = task},
			{name = "digest", value = digest},
			{name = "reasonKind", value = gql.v_str(th.reason_kind(s.presence))},
			{name = "resumeStepId", value = step},
			{name = "brief", value = gql.v_str(th.brief_text(s.presence))},
			{name = "packet", value = packet},
		})
		if !ok_object { return {}, false }
		handover = object
	}
	errors, errors_ok := task_errors_value(code, arena)
	if !errors_ok { return {}, false }
	return task_object(arena, {{name = "handover", value = handover}, {name = "errors", value = errors}})
}

// The tasksAwaitingHandover payload. A failed list returns no rows.
task_awaiting_value :: proc(items: []runhost.Task_Sealed, code: runhost.Task_Code, arena: mem.Allocator) -> (gql.Value, bool) {
	count := len(items) if code == .None else 0
	rows, rows_err := make([]gql.Value, count, arena)
	if rows_err != nil { return {}, false }
	for i in 0 ..< count {
		s := &items[i]
		task, ok_task := task_text_value(runhost.task_text(&s.task), arena)
		id, ok_id := task_text_value(runhost.task_text(&s.handover), arena)
		created, ok_created := task_text_value(runhost.task_text(&s.created_at), arena)
		traits, traits_err := make([]gql.Value, 1 if s.presence else 0, arena)
		if !ok_task || !ok_id || !ok_created || traits_err != nil { return {}, false }
		if s.presence { traits[0] = gql.v_str(th.PRESENCE_TRAIT) }
		question := gql.v_null() if s.presence else gql.v_str(th.question_text(false))
		row, ok_row := task_object(arena, {
			{name = "taskId", value = task},
			{name = "handoverId", value = id},
			{name = "reasonKind", value = gql.v_str(th.reason_kind(s.presence))},
			{name = "requiredTraits", value = gql.v_list(traits)},
			{name = "needsAnswer", value = gql.v_bool(s.needs_answer)},
			{name = "questionText", value = question},
			{name = "createdAt", value = created},
		})
		if !ok_row { return {}, false }
		rows[i] = row
	}
	errors, errors_ok := task_errors_value(code, arena)
	if !errors_ok { return {}, false }
	return task_object(arena, {{name = "tasks", value = gql.v_list(rows)}, {name = "errors", value = errors}})
}

@(private = "file")
task_json_string :: proc(b: ^strings.Builder, s: string) {
	digits := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"':  strings.write_string(b, "\\\"")
		case c == '\\': strings.write_string(b, "\\\\")
		case c == '\n': strings.write_string(b, "\\n")
		case c < 0x20:
			strings.write_string(b, "\\u00")
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 15])
		case:           strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

// Compact JSON of a projection. Projections hold no floating point values.
task_json :: proc(b: ^strings.Builder, v: gql.Value) {
	switch v.kind {
	case .Absent, .Null, .Float: strings.write_string(b, "null")
	case .Bool:                  strings.write_string(b, "true" if v.b else "false")
	case .Int:                   strings.write_i64(b, v.i)
	case .String, .Enum:         task_json_string(b, v.s)
	case .List:
		strings.write_byte(b, '[')
		for item, i in v.items {
			if i > 0 { strings.write_byte(b, ',') }
			task_json(b, item)
		}
		strings.write_byte(b, ']')
	case .Object:
		strings.write_byte(b, '{')
		for f, i in v.fields {
			if i > 0 { strings.write_byte(b, ',') }
			task_json_string(b, f.name)
			strings.write_byte(b, ':')
			task_json(b, f.value)
		}
		strings.write_byte(b, '}')
	}
}
