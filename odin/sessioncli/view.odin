package sessioncli

// Stable output bytes. Keys are in sorted order, as the historical CLI printed
// them. Persisted values are validated here and copied, never rewritten.

import "core:encoding/json"
import "core:mem"
import "core:slice"
import "core:strings"
import tr "../taskreconcile"

SESSION_ID_LIMIT :: 128

session_id_ok :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > SESSION_ID_LIMIT || strings.contains(id, "..") {return false}
	for i in 0 ..< len(id) {
		c := id[i]
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) {return false}
	}
	return true
}

write_json_string :: proc(b: ^strings.Builder, value: string) {
	HEX := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(value) {
		c := value[i]
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\b': strings.write_string(b, `\b`)
		case '\t': strings.write_string(b, `\t`)
		case '\n': strings.write_string(b, `\n`)
		case '\f': strings.write_string(b, `\f`)
		case '\r': strings.write_string(b, `\r`)
		case:
			if c < 0x20 {
				strings.write_string(b, `\u00`)
				strings.write_byte(b, HEX[c >> 4])
				strings.write_byte(b, HEX[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
write_optional :: proc(b: ^strings.Builder, value: string, present: bool) {
	if present {
		write_json_string(b, value)
	} else {
		strings.write_string(b, "null")
	}
}

// `payloads` are the verified canonical execution rows in order.
write_step_runs :: proc(b: ^strings.Builder, payloads: []string) {
	strings.write_string(b, `{"stepRuns":[`)
	for payload, i in payloads {
		if i > 0 {strings.write_byte(b, ',')}
		strings.write_string(b, payload)
	}
	strings.write_string(b, "]}\n")
}

write_completed :: proc(b: ^strings.Builder, id, root: string) {
	strings.write_string(b, `{"exitCode":0,"recovery":{"attemptNumber":1,"childSessionIds":[],"entryMode":"resume","inputReusePolicy":"existing-session","parentSessionId":`)
	write_json_string(b, id)
	strings.write_string(b, `,"preservedFailureEvidenceRefs":[],"reason":"resume existing session","rootSessionId":`)
	write_json_string(b, root)
	strings.write_string(b, `,"sourceSessionId":`)
	write_json_string(b, id)
	strings.write_string(b, `},"sessionId":`)
	write_json_string(b, id)
	strings.write_string(b, `,"sourceSessionId":`)
	write_json_string(b, id)
	strings.write_string(b, `,"status":"completed","type":"resume_result"}`)
	strings.write_byte(b, '\n')
}

// A validated session ID needs no escaping.
write_cancelled_hint :: proc(b: ^strings.Builder, id: string) {
	strings.write_string(b, "session ")
	strings.write_string(b, id)
	strings.write_string(b, " is cancelled and cannot be resumed; rerun from a step with `noko session rerun ")
	strings.write_string(b, id)
	strings.write_string(b, " <step-id>`")
}

write_cancelled :: proc(b: ^strings.Builder, id: string) {
	// The hint has no byte that JSON escapes.
	strings.write_string(b, `{"error":"`)
	write_cancelled_hint(b, id)
	strings.write_string(b, `","exitCode":1,"sessionId":`)
	write_json_string(b, id)
	strings.write_string(b, `,"status":"cancelled","type":"resume_result"}`)
	strings.write_byte(b, '\n')
}

write_undelivered :: proc(b: ^strings.Builder, status: Status) {
	name := STATUS_NAMES[status]
	strings.write_string(b, `{"accepted":false,"diagnostics":["session is already `)
	strings.write_string(b, name)
	strings.write_string(b, `; the continuation input was not delivered"],"status":"`)
	strings.write_string(b, name)
	strings.write_string(b, "\"}\n")
}

// The verified fields of one persisted header. Strings borrow the parsed value.
Header :: struct {
	session, root, parent, workflow, current_step: string,
	has_parent, has_current_step:                  bool,
	status:                                        Status,
	created, updated:                              string,
	failure:                                       json.Value,
	metadata:                                      json.Value,
}

@(private)
text_field :: proc(object: json.Object, name: string) -> (value: string, ok: bool) {
	found, exists := object[name]
	if !exists {return "", false}
	text := found.(json.String) or_return
	return string(text), true
}

// Absent and null are both "none". Any other non-string is corrupt.
@(private)
optional_field :: proc(object: json.Object, name: string) -> (value: string, present, ok: bool) {
	found, exists := object[name]
	if !exists {return "", false, true}
	#partial switch v in found {
	case json.Null:   return "", false, true
	case json.String: return string(v), true, true
	}
	return "", false, false
}

header_of :: proc(value: json.Value) -> (header: Header, ok: bool) {
	object := value.(json.Object) or_return
	header.session = text_field(object, "sessionId") or_return
	header.root = text_field(object, "rootSessionId") or_return
	header.workflow = text_field(object, "workflowId") or_return
	header.status = status_of(text_field(object, "status") or_return) or_return
	header.created = text_field(object, "createdAt") or_return
	header.updated = text_field(object, "updatedAt") or_return
	_ = tr.parse_rfc3339(header.created) or_return
	_ = tr.parse_rfc3339(header.updated) or_return
	header.parent, header.has_parent = optional_field(object, "parentSessionId") or_return
	header.current_step, header.has_current_step = optional_field(object, "currentStepId") or_return
	if failure, exists := object["failureKind"]; exists {header.failure = failure}
	if metadata, exists := object["metadata"]; exists {header.metadata = metadata}
	return header, session_id_ok(header.session) && session_id_ok(header.root)
}

// The persisted execution shape. A row missing a required member is corrupt.
execution_ok :: proc(value: json.Value) -> bool {
	object, is_object := value.(json.Object)
	if !is_object {return false}
	for name in ([?]string{"executionId", "stepId", "nodeId", "status", "startedAt"}) {
		if _, ok := text_field(object, name); !ok {return false}
	}
	for name in ([?]string{"attempt", "tokens", "cost", "durationMs"}) {
		found, exists := object[name]
		if !exists {return false}
		if _, ok := found.(json.Integer); !ok {return false}
	}
	if "inputSnapshot" not_in object || "metadata" not_in object {return false}
	status, _ := text_field(object, "status")
	switch status {
	case "skipped", "running", "completed", "failed", "cancelled":
	case:
		return false
	}
	started, _ := text_field(object, "startedAt")
	if _, ok := tr.parse_rfc3339(started); !ok {return false}
	_, _, backend_ok := optional_field(object, "backend")
	return backend_ok
}

@(private)
member :: proc(value: json.Value, name: string) -> (found: json.Value, ok: bool) {
	object := value.(json.Object) or_return
	found, ok = object[name]
	return found, ok
}

@(private)
count_of :: proc(value: json.Value) -> (count: i64, ok: bool) {
	n := value.(json.Integer) or_return
	return i64(n), i64(n) >= 0
}

@(private)
Gate :: struct {
	id:    string,
	count: i64,
}

@(private)
gate_count :: proc(value: json.Value) -> (count: i64, ok: bool) {
	if n, direct := count_of(value); direct {return n, true}
	for name in ([?]string{"totalVisits", "total_visits", "blockingVisitCount", "blocking_visit_count"}) {
		if found, exists := member(value, name); exists {
			if n, valid := count_of(found); valid {return n, true}
		}
	}
	return 0, false
}

// Persisted counts win. Otherwise failed and cancelled attempts are not visits.
@(private)
gate_counts :: proc(metadata: json.Value, executions: []json.Value, allocator: mem.Allocator) -> []Gate {
	gates := make([dynamic]Gate, allocator)
	persisted, exists := member(metadata, "gateVisitCounts")
	if !exists {
		if convergence, found := member(metadata, "convergence"); found {
			persisted, exists = member(convergence, "gates")
		}
	}
	if object, is_object := persisted.(json.Object); exists && is_object {
		for id, value in object {
			if n, ok := gate_count(value); ok {append(&gates, Gate{id, n})}
		}
	} else {
		for execution in executions {
			attempt := execution.(json.Object) or_continue
			status, _ := text_field(attempt, "status")
			if status == "failed" || status == "cancelled" {continue}
			value := member(attempt["metadata"], "gateId") or_continue
			id := value.(json.String) or_continue
			found := false
			for &gate in gates {
				if gate.id == string(id) {
					gate.count += 1
					found = true
					break
				}
			}
			if !found {append(&gates, Gate{string(id), 1})}
		}
	}
	slice.sort_by(gates[:], proc(a, b: Gate) -> bool {return a.id < b.id})
	return gates[:]
}

@(private)
event_time :: proc(value: json.Value) -> (at: tr.Instant, ok: bool) {
	if text, direct := value.(json.String); direct {return tr.parse_rfc3339(string(text))}
	for name in ([?]string{"timestamp", "observedAt", "at"}) {
		if found, exists := member(value, name); exists {
			if text, is_text := found.(json.String); is_text {return tr.parse_rfc3339(string(text))}
		}
	}
	return {}, false
}

@(private)
take_later :: proc(value: json.Value, latest: ^tr.Instant, known: ^bool) {
	at, ok := event_time(value)
	if ok && (!known^ || tr.before(latest^, at)) {latest^, known^ = at, true}
}

// Milliseconds since the latest backend event. Future events have age zero.
@(private)
latest_age :: proc(executions: []json.Value, now: tr.Instant) -> (age: i64, known: bool) {
	latest: tr.Instant
	for execution in executions {
		metadata := member(execution, "metadata") or_continue
		events := member(metadata, "recentBackendEvents") or_continue
		if list, is_list := events.(json.Array); is_list {
			for event in list {take_later(event, &latest, &known)}
		} else {
			take_later(events, &latest, &known)
		}
	}
	if !known || !tr.before(latest, now) {return 0, known}
	nanos := i64(now.nanos) - i64(latest.nanos)
	// Both instants are bounded by four digit years, so this cannot overflow.
	age = (now.seconds - latest.seconds) * 1000 + nanos / 1_000_000
	if nanos < 0 && nanos % 1_000_000 != 0 {age -= 1}
	return max(age, 0), true
}

// The latest running attempt names the backend, else the latest known one.
@(private)
active_backend :: proc(executions: []json.Value) -> (backend: string, ok: bool) {
	#reverse for execution in executions {
		object := execution.(json.Object) or_continue
		status, _ := text_field(object, "status")
		if status != "running" {continue}
		if name, present, _ := optional_field(object, "backend"); present && name != "" {return name, true}
		#reverse for earlier in executions {
			other := earlier.(json.Object) or_continue
			if name, present, _ := optional_field(other, "backend"); present && name != "" {return name, true}
		}
		break
	}
	return "", false
}

// The stored failure is a name or the one `unknown` object.
@(private)
write_failure :: proc(b: ^strings.Builder, failure: json.Value) -> bool {
	#partial switch v in failure {
	case nil:
		strings.write_string(b, "null")
	case json.Null:
		strings.write_string(b, "null")
	case json.String:
		write_json_string(b, string(v))
	case json.Object:
		reason, ok := text_field(v, "unknown")
		if !ok || len(v) != 1 {return false}
		strings.write_string(b, `{"unknown":`)
		write_json_string(b, reason)
		strings.write_byte(b, '}')
	case:
		return false
	}
	return true
}

// The historical ProgressDigest. `executions` passed execution_ok.
write_progress :: proc(b: ^strings.Builder, header: Header, executions: []json.Value, now: tr.Instant, allocator: mem.Allocator) -> bool {
	metadata := header.metadata
	strings.write_string(b, `{"activeBackend":`)
	backend, has_backend := active_backend(executions)
	write_optional(b, backend, has_backend)
	strings.write_string(b, `,"createdAt":`)
	write_json_string(b, header.created)
	strings.write_string(b, `,"currentStage":`)
	stage, has_stage := member(metadata, "currentStage")
	stage_text, stage_is_text := stage.(json.String)
	write_optional(b, string(stage_text), has_stage && stage_is_text)
	strings.write_string(b, `,"currentStep":`)
	write_optional(b, header.current_step, header.has_current_step)

	strings.write_string(b, `,"effectiveStepBudget":`)
	budget: i64
	has_budget := false
	if value, found := member(metadata, "effectiveStepBudget"); found {budget, has_budget = count_of(value)}
	if !has_budget {
		if step_budget, found := member(metadata, "stepBudget"); found {
			if value, limited := member(step_budget, "limit"); limited {budget, has_budget = count_of(value)}
		}
	}
	if has_budget {strings.write_i64(b, budget)} else {strings.write_string(b, "null")}

	strings.write_string(b, `,"failureKind":`)
	if !write_failure(b, header.failure) {return false}
	strings.write_string(b, `,"gateVisitCounts":{`)
	for gate, i in gate_counts(metadata, executions, allocator) {
		if i > 0 {strings.write_byte(b, ',')}
		write_json_string(b, gate.id)
		strings.write_byte(b, ':')
		strings.write_i64(b, gate.count)
	}
	strings.write_string(b, `},"latestBackendEventAgeMs":`)
	if age, known := latest_age(executions, now); known {strings.write_i64(b, age)} else {strings.write_string(b, "null")}

	imported := 0
	for execution in executions {
		if inner, found := member(execution, "metadata"); found {
			if _, present := member(inner, "importedFrom"); present {imported += 1}
		}
	}
	strings.write_string(b, `,"newExecutionCount":`)
	strings.write_i64(b, i64(len(executions) - imported))
	strings.write_string(b, `,"parentSessionId":`)
	write_optional(b, header.parent, header.has_parent)

	strings.write_string(b, `,"previousStatus":`)
	previous, has_previous := member(metadata, "previousStatus")
	previous_text, previous_is_text := previous.(json.String)
	_, previous_known := status_of(string(previous_text))
	write_optional(b, string(previous_text), has_previous && previous_is_text && previous_known)

	strings.write_string(b, `,"sessionId":`)
	write_json_string(b, header.session)
	strings.write_string(b, `,"status":`)
	write_json_string(b, STATUS_NAMES[header.status])
	strings.write_string(b, `,"updatedAt":`)
	write_json_string(b, header.updated)
	strings.write_string(b, `,"workflowId":`)
	write_json_string(b, header.workflow)
	strings.write_string(b, "}\n")
	return true
}
