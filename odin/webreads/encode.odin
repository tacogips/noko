package webreads

import "../envlive"

// Every string written here is a fixed literal, a profile name, a public
// identifier or an environment variable name. None needs JSON escaping.

UNAVAILABLE_BODY :: `{"error":"unavailable"}`

@(private)
Writer :: struct {
	buf:  []u8,
	used: u64,
	ok:   bool,
}

@(private)
put :: proc(w: ^Writer, text: string) {
	if !w.ok || !fits(w.used, 1, u64(len(text)), u64(len(w.buf))) {
		w.ok = false
		return
	}
	copy(w.buf[int(w.used):], text)
	w.used += u64(len(text))
}

// Room for repeated rows is established before the first one is written.
@(private)
reserve :: proc(w: ^Writer, rows: int, width: u64) {
	if !fits(w.used, u64(rows), width, u64(len(w.buf))) {w.ok = false}
}

@(private)
put_number :: proc(w: ^Writer, value: u64) {
	digits: [20]u8
	put(w, decimal(&digits, value))
}

@(private)
status_names := [Status]string {
	.Pending   = "pending",
	.Succeeded = "succeeded",
	.Failed    = "failed",
}

@(private)
put_profile :: proc(w: ^Writer, profile: string) {
	put(w, `"profile":"`)
	put(w, profile)
	put(w, `","revision":2`)
}

@(private)
put_session :: proc(w: ^Writer, run: ^Run) {
	put(w, `"sessionId":"`)
	put_number(w, run.number)
	put(w, `","sessionRevision":"`)
	put_number(w, run.session_revision)
	put(w, `","status":"`)
	put(w, status_names[run.status])
	put(w, `"`)
}

@(private)
failure_body :: proc "contextless" (code: Code) -> string {
	switch code {
	case .Ok:
	case .Invalid_Request: return `{"error":"invalid_request"}`
	case .Conflict: return `{"error":{"code":"profile_or_instance_conflict","message":"Select the current profile and instance."}}`
	case .Source_Missing: return `{"error":{"code":"workflow_source_not_found","message":"Workflow source was not found"},"revision":2}`
	case .Instance_Missing: return `{"error":{"code":"instance_not_found","message":"Workflow instance was not found"},"revision":2}`
	case .Session_Missing: return `{"error":{"code":"session_not_found","message":"Workflow session was not found"},"revision":2}`
	case .Unavailable:
	}
	return UNAVAILABLE_BODY
}

// The reply body for one answer, in buf or a fixed literal. Members are sorted.
// An overflow publishes no partial data.
encode :: proc(g: ^Grant, profile: string, op: ^Operands, a: ^Answer, buf: []u8) -> (body: string, status: int) {
	if a.code != .Ok {return failure_body(a.code), code_status(a.code)}
	w := Writer{buf = buf, ok = true}
	switch op.route {
	case .None:
		w.ok = false
	case .Sources:
		put(&w, `{"directories":[],"discovered":[`)
		reserve(&w, g.source_count, SOURCE_ROW_MAX)
		for i in 0 ..< g.source_count {
			if i > 0 {put(&w, ",")}
			name := id_string(&g.sources[i].workflow)
			put(&w, `{"sourceId":"`)
			put(&w, name)
			put(&w, `","workflowId":"`)
			put(&w, name)
			put(&w, `"}`)
		}
		put(&w, `],"profile":"`)
		put(&w, profile)
		put(&w, `","projectDirectories":[],"repositories":[],"revision":2}`)
	case .Definition:
		source := &g.sources[a.source]
		name := id_string(&source.workflow)
		put(&w, `{"edges":`)
		put_number(&w, u64(source.edges))
		put(&w, `,"nodes":`)
		put_number(&w, u64(source.nodes))
		put(&w, `,`)
		put_profile(&w, profile)
		put(&w, `,"sourceId":"`)
		put(&w, name)
		put(&w, `","steps":`)
		put_number(&w, u64(source.steps))
		put(&w, `,"workflowId":"`)
		put(&w, name)
		put(&w, `"}`)
	case .Executions:
		put(&w, `{"executions":[`)
		reserve(&w, a.run_count, EXECUTION_ROW_MAX)
		for i in 0 ..< a.run_count {
			if i > 0 {put(&w, ",")}
			put(&w, `{`)
			put_session(&w, &g.runs[a.runs[i]])
			put(&w, `}`)
		}
		put(&w, `],"identity":"`)
		put(&w, id_string(&op.first))
		put(&w, `",`)
		put_profile(&w, profile)
		put(&w, `}`)
	case .Execution_Detail, .Global_Detail:
		if a.run_count != 1 {
			w.ok = false
			break
		}
		run := &g.runs[a.runs[0]]
		put(&w, `{"identity":"`)
		put(&w, id_string(&run.identity))
		put(&w, `",`)
		put_profile(&w, profile)
		put(&w, `,`)
		put_session(&w, run)
		put(&w, `,"workflowId":"`)
		put(&w, id_string(&run.pin.workflow))
		put(&w, `"}`)
	case .Environment:
		put(&w, `{"environmentVariables":[`)
		reserve(&w, int(a.names.count), NAME_ROW_MAX)
		for i in 0 ..< int(a.names.count) {
			if i > 0 {put(&w, ",")}
			put(&w, `{"isSet":true,"masked":"********","name":"`)
			put(&w, envlive.name_string(&a.names.items[i]))
			put(&w, `"}`)
		}
		put(&w, `],"identity":"`)
		put(&w, id_string(&op.first))
		put(&w, `","instanceRevision":"`)
		put_number(&w, a.revision)
		put(&w, `",`)
		put_profile(&w, profile)
		put(&w, `}`)
	}
	if !w.ok {return UNAVAILABLE_BODY, 503}
	return string(w.buf[:int(w.used)]), 200
}
