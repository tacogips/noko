package runhost

// Argument grammar and rendering of `noko session export`, `logs` and
// `monitor` (docs/migration/noko-session-export-logs-monitor.md). Nothing here
// opens a file or reads a clock. Rows are owned by the reader in
// session_report_darwin.odin or by an independent consumer.

import sr "../sessionreport"
import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:time"

Report_Action :: enum u8 {Export, Logs, Monitor}

Report_Parse :: enum u8 {Ok, Help, Usage, Unsupported}

// Strings borrow argv.
Report_Args :: struct {
	action:    Report_Action,
	id:        u64,
	root:      string,
	workflow:  string,
	has_workflow, has_age, text: bool,
	max_age_s: u64,
}

// One dispatched attempt. events holds canonical compact JSON. The native
// logs reader builds it from stored event classes. It leaves the import mark,
// gate and backend empty because nothing persists them.
Report_Execution :: struct {
	step_id:              string,
	status:               sr.Execution_Status,
	has_events, imported: bool,
	events:               string,
	gate_id:              string,
	backend:              string,
}

Report_Run :: struct {
	id:          u64,
	workflow_id: string,
	status:      sr.Session_Status,
	executions:  []Report_Execution,
}

report_action_of :: proc(word: string) -> (Report_Action, bool) {
	switch word {
	case "export": return .Export, true
	case "logs": return .Logs, true
	case "monitor": return .Monitor, true
	}
	return .Export, false
}

report_usage :: proc "contextless" (a: Report_Action) -> string {
	switch a {
	case .Export: return "usage: noko session export ID --store ROOT [--output json]\n"
	case .Logs: return "usage: noko session logs ID --store ROOT [--output json]\n"
	case .Monitor: return "usage: noko session monitor --store ROOT [--workflow ID] [--max-output-age-seconds S] [--timeout-seconds T] [--output json|text]\n"
	}
	return ""
}

// Unsupported catalog options in their catalog order.
report_unsupported :: proc "contextless" (a: Report_Action) -> string {
	switch a {
	case .Export, .Logs:
		return "unsupported: --message-json --message-file --prompt-variant --continue-session --resume-step-exec --follow\n"
	case .Monitor:
		return "unsupported: --scope --working-dir --scheduler-max-silence-seconds --event-source --require-app --app-profile\n"
	}
	return ""
}

@(private)
report_is_unsupported :: proc(a: Report_Action, name: string) -> bool {
	switch a {
	case .Export, .Logs:
		switch name {
		case "--message-json", "--message-file", "--prompt-variant", "--continue-session", "--resume-step-exec", "--follow": return true
		}
	case .Monitor:
		switch name {
		case "--scope", "--working-dir", "--scheduler-max-silence-seconds", "--event-source", "--require-app", "--app-profile": return true
		}
	}
	return false
}

// args[0] is the action word. Named options may stand in any order, with a
// separate or an attached value. The last scalar value wins except --store,
// which is the store authority and may appear once.
parse_report_args :: proc(args: []string) -> (req: Report_Args, kind: Report_Parse) {
	if len(args) == 0 {return {}, .Usage}
	action, known := report_action_of(args[0])
	if !known {return {}, .Usage}
	req.action = action
	for a in args[1:] {
		if a == "-h" || a == "--help" {return req, .Help}
	}
	output, age, timeout, positional: string
	has_output, has_timeout, has_store, has_positional: bool
	for i := 1; i < len(args); i += 1 {
		word := args[i]
		if len(word) == 0 {return req, .Usage}
		if word[0] != '-' {
			if has_positional {return req, .Usage}
			positional, has_positional = word, true
			continue
		}
		name, value := word, ""
		attached := false
		for j in 0 ..< len(word) {
			if word[j] == '=' {
				name, value, attached = word[:j], word[j + 1:], true
				break
			}
		}
		if report_is_unsupported(action, name) {return req, .Unsupported}
		takes := name == "--store" || name == "--output" ||
			(action == .Monitor && (name == "--workflow" || name == "--max-output-age-seconds" || name == "--timeout-seconds"))
		if !takes {return req, .Usage}
		if !attached {
			if i + 1 >= len(args) {return req, .Usage}
			i += 1
			value = args[i]
			if len(value) >= 2 && value[:2] == "--" {return req, .Usage}
		}
		if len(value) == 0 {return req, .Usage}
		switch name {
		case "--store":
			if has_store {return req, .Usage}
			req.root, has_store = value, true
		case "--output": output, has_output = value, true
		case "--workflow": req.workflow, req.has_workflow = value, true
		case "--max-output-age-seconds": age, req.has_age = value, true
		case "--timeout-seconds": timeout, has_timeout = value, true
		}
	}
	if !has_store || !root_spelling_ok(req.root) {return req, .Usage}
	if has_output {
		if output == "text" && action == .Monitor {req.text = true}
		else if output != "json" {return req, .Usage}
	}
	if req.has_age {
		v, ok := canonical_u64(age)
		if !ok || v > u64(max(i64)) {return req, .Usage}
		req.max_age_s = v
	}
	if has_timeout {
		// Validates the single scan. Nothing polls.
		v, ok := canonical_u64(timeout)
		if !ok || v < 1 || v > 300 {return req, .Usage}
	}
	if action == .Monitor {
		if has_positional {return req, .Usage}
	} else {
		id, ok := canonical_run_id(positional)
		if !has_positional || !ok {return req, .Usage}
		req.id = id
	}
	return req, .Ok
}

@(private)
bput_json :: proc(b: ^Builder, s: string) {
	bput(b, "\"")
	digits := "0123456789abcdef"
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 0x20 && c != '"' && c != '\\' {continue}
		bput(b, s[start:i])
		start = i + 1
		switch c {
		case '"': bput(b, "\\\"")
		case '\\': bput(b, "\\\\")
		case '\b': bput(b, "\\b")
		case '\t': bput(b, "\\t")
		case '\n': bput(b, "\\n")
		case '\f': bput(b, "\\f")
		case '\r': bput(b, "\\r")
		case:
			esc := [6]u8{'\\', 'u', '0', '0', digits[c >> 4], digits[c & 15]}
			bput(b, string(esc[:]))
		}
	}
	bput(b, s[start:])
	bput(b, "\"")
}

// The snapshot itself in the common representation. Keys are sorted.
@(private)
report_export_json :: proc(b: ^Builder, run: ^Report_Run) {
	bput(b, "{\"executions\":[")
	for e, i in run.executions {
		if i > 0 {bput(b, ",")}
		bput(b, "{\"status\":\"")
		bput(b, sr.execution_status_name(e.status))
		bput(b, "\",\"stepId\":")
		bput_json(b, e.step_id)
		bput(b, "}")
	}
	bput(b, "],\"parentSessionId\":null,\"rootSessionId\":\"")
	bput_u64(b, run.id)
	bput(b, "\",\"sessionId\":\"")
	bput_u64(b, run.id)
	bput(b, "\",\"status\":\"")
	bput(b, sr.session_status_name(run.status))
	bput(b, "\",\"workflowId\":")
	bput_json(b, run.workflow_id)
	bput(b, "}\n")
}

@(private)
report_logs_json :: proc(b: ^Builder, run: ^Report_Run) {
	bput(b, "{\"logs\":[")
	first := true
	for e in run.executions {
		if !sr.log_included(e.has_events) {continue}
		if !first {bput(b, ",")}
		first = false
		bput(b, e.events)
	}
	bput(b, "]}\n")
}

@(private)
report_event_instant :: proc(value: json.Value) -> (ns: i64, ok: bool) {
	text: string
	#partial switch v in value {
	case json.String:
		text = string(v)
	case json.Object:
		for key in ([]string{"timestamp", "observedAt", "at"}) {
			found, has := v[key]
			if !has {continue}
			s, is_text := found.(json.String)
			if !is_text {continue}
			text = string(s)
			break
		}
	}
	if len(text) == 0 {return 0, false}
	at, consumed := time.rfc3339_to_time_utc(text)
	if consumed != len(text) {return 0, false}
	return time.time_to_unix_nano(at), true
}

// The latest valid instant over a singleton or each immediate array element of
// every present events value. ok is false for undecodable metadata, which is
// never read as absence.
@(private)
report_latest_event :: proc(run: ^Report_Run, a: runtime.Allocator) -> (latest: i64, found, ok: bool) {
	for e in run.executions {
		if !sr.log_included(e.has_events) {continue}
		value, err := json.parse(transmute([]u8)e.events, .JSON, true, a)
		if err != .None {
			json.destroy_value(value, a)
			return 0, false, false
		}
		defer json.destroy_value(value, a)
		if list, is_list := value.(json.Array); is_list {
			for item in list {
				if ns, valid := report_event_instant(item); valid && (!found || ns > latest) {latest, found = ns, true}
			}
		} else if ns, valid := report_event_instant(value); valid && (!found || ns > latest) {
			latest, found = ns, true
		}
	}
	return latest, found, true
}

// Emits gateVisitCounts only when some execution carries a gate, keys sorted.
@(private)
report_gates_json :: proc(b: ^Builder, run: ^Report_Run) {
	any_gate := false
	for e in run.executions {any_gate = any_gate || len(e.gate_id) != 0}
	if !any_gate {return}
	bput(b, "\"gateVisitCounts\":{")
	previous := ""
	first := true
	for {
		next := ""
		count: u64
		for e in run.executions {
			if len(e.gate_id) == 0 || !sr.gate_visit(e.status) || e.gate_id <= previous {continue}
			if len(next) == 0 || e.gate_id < next {next, count = e.gate_id, 1}
			else if e.gate_id == next {count += 1}
		}
		if len(next) == 0 {break}
		if !first {bput(b, ",")}
		first = false
		bput_json(b, next)
		bput(b, ":")
		bput_u64(b, count)
		previous = next
	}
	bput(b, "},")
}

// The last running execution's backend, else the last known backend while some
// execution is running.
@(private)
report_active_backend :: proc(run: ^Report_Run) -> string {
	running := -1
	for e, i in run.executions {
		if e.status == .Running {running = i}
	}
	if running < 0 {return ""}
	if len(run.executions[running].backend) != 0 {return run.executions[running].backend}
	#reverse for e in run.executions {
		if len(e.backend) != 0 {return e.backend}
	}
	return ""
}

@(private)
report_entry_json :: proc(b: ^Builder, run: ^Report_Run, now_ns: i64, req: Report_Args, a: runtime.Allocator) -> bool {
	latest, has_event, ok := report_latest_event(run, a)
	if !ok {return false}
	age: u64
	if has_event {age = sr.age_from_ns(now_ns, latest)}
	fresh: u64
	for e in run.executions {
		if sr.new_execution(e.imported) {fresh += 1}
	}
	bput(b, "{\"progress\":{")
	if backend := report_active_backend(run); len(backend) != 0 {
		bput(b, "\"activeBackend\":")
		bput_json(b, backend)
		bput(b, ",")
	}
	report_gates_json(b, run)
	bput(b, "\"latestBackendEventAgeMs\":")
	if has_event {bput_u64(b, age)} else {bput(b, "null")}
	bput(b, ",\"newExecutionCount\":")
	bput_u64(b, fresh)
	bput(b, ",\"parentSessionId\":null,\"sessionId\":\"")
	bput_u64(b, run.id)
	bput(b, "\",\"status\":\"")
	bput(b, sr.session_status_name(run.status))
	bput(b, "\",\"workflowId\":")
	bput_json(b, run.workflow_id)
	bput(b, "},\"sessionId\":\"")
	bput_u64(b, run.id)
	bput(b, "\",\"stale\":")
	bput(b, "true" if sr.stale(req.has_age, req.max_age_s, has_event, age) else "false")
	bput(b, ",\"workflowId\":")
	bput_json(b, run.workflow_id)
	bput(b, "}")
	return true
}

// An upper bound of the rendered size. Escaping grows a byte at most six fold.
@(private)
report_bound :: proc(runs: []Report_Run) -> int {
	total := 64
	for run in runs {
		total += 512 + 12 * len(run.workflow_id)
		for e in run.executions {
			total += 128 + 6 * len(e.step_id) + len(e.events) + 12 * len(e.gate_id) + 6 * len(e.backend)
		}
	}
	return total
}

// Stage the whole response. Export and logs take exactly one run. The caller
// deletes text with the same allocator. A refusal returns no bytes.
session_report_render :: proc(req: Report_Args, runs: []Report_Run, now_ns: i64, a: runtime.Allocator) -> (text: []u8, ok: bool) {
	if req.action != .Monitor && len(runs) != 1 {return nil, false}
	buf, err := make([]u8, report_bound(runs), a)
	if err != nil {return nil, false}
	b := Builder{buf = buf, ok = true}
	complete := true
	switch req.action {
	case .Export:
		report_export_json(&b, &runs[0])
	case .Logs:
		report_logs_json(&b, &runs[0])
	case .Monitor:
		if !req.text {bput(&b, "{\"sessions\":[")}
		for &run, i in runs {
			if !req.text && i > 0 {bput(&b, ",")}
			if !report_entry_json(&b, &run, now_ns, req, a) {
				complete = false
				break
			}
			if req.text {bput(&b, "\n")}
		}
		if !req.text {bput(&b, "]}\n")}
	}
	if !complete || !b.ok {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
		return nil, false
	}
	// Copy to an exact allocation so the caller can delete the returned slice.
	exact, eerr := make([]u8, b.n, a)
	if eerr == nil {copy(exact, buf[:b.n])}
	mem.zero_explicit(raw_data(buf), len(buf))
	delete(buf, a)
	if eerr != nil {return nil, false}
	return exact, true
}
