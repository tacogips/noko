#+build darwin
package main

// `noko session list|latest|show|resume` without a store: the default run store
// (docs/migration/noko-run-defaults.md, section 6.3). Reads create nothing.

import approot "../../approot"
import policy "../../cachepolicy"
import pdfcli "../../pdfcli"
import runhome "../../runhome"
import runhost "../../runhost"
import sd "../../sessiondirectory"
import "core:mem"
import "core:strings"

@(private = "file")
SESSION_PREFIX :: "noko session: "
@(private = "file")
NOT_RECORDED_NOTE :: "note: this run was reserved but not recorded. It is still starting, or noko stopped before any step began."

@(private = "file")
Session_Options :: struct {
	workflow:    Maybe(string),
	status:      Maybe(runhome.State),
	limit:       int,
	after:       u64,
	json, table: bool,
	io:          Session_IO,
}

// Where a report is built and where it goes. The zero value is the context
// allocator and stdout; the tests fault the one and record the other.
Session_IO :: struct {
	builder: mem.Allocator, // lifetime: the caller's, for the whole call
	sink:    proc(stream: pdfcli.Stream, data: string) -> bool,
}

Session_Row :: struct {
	n:            u64,
	state:        runhome.State,
	workflow:     [128]u8,
	workflow_len: int,
	version:      i64,
}

default_session_routed :: proc(args: []string) -> bool {
	if len(args) == 0 {return false}
	for arg in args {
		for name in ([?]string{"--store", "--profile", "--profile-dir"}) {
			if arg == name || (len(arg) > len(name) && arg[:len(name)] == name && arg[len(name)] == '=') {return false}
		}
	}
	switch args[0] {
	case "list", "latest", "show":
		return true
	case "resume":
		if len(args) < 2 {return false}
		n, ok := runhome.number_of(args[1])
		if !ok {return false}
		facts, failure := runhome.inspect(process_home(), n)
		// An unsafe runs folder is explained here rather than by the legacy path.
		return failure.reason == .Unsafe || (failure.reason == .None && facts.present)
	}
	return false
}

@(private = "file")
session_usage :: proc() -> int {
	default_say(SESSION_PREFIX, "error: usage")
	return 2
}

@(private = "file")
session_memory :: proc() -> int {
	default_say(SESSION_PREFIX, "error: out of memory")
	return 1
}

@(private = "file")
session_parse_state :: proc "contextless" (text: string) -> (runhome.State, bool) {
	for state in runhome.State {
		if runhome.state_name(state) == text {return state, true}
	}
	return .Unreadable, false
}

// args are the options after the verb and, for show, after the number.
@(private = "file")
session_options :: proc(verb: string, args: []string) -> (o: Session_Options, ok: bool) {
	o.limit = sd.DEFAULT_LIMIT
	o.table = verb != "show"
	if len(args) % 2 != 0 {return o, false}
	seen_limit, seen_scope, seen_output := false, false, false
	for i := 0; i < len(args); i += 2 {
		value := args[i + 1]
		listing := verb == "list"
		switch args[i] {
		case "--workflow":
			if _, has := o.workflow.?; has || verb == "show" || !sd.workflow_ok(value) {return o, false}
			o.workflow = value
		case "--status":
			_, has := o.status.?
			state, known := session_parse_state(value)
			if !listing || has || !known {return o, false}
			o.status = state
		case "--limit":
			limit, valid := runhome.number_of(value)
			if !listing || seen_limit || !valid || limit > sd.MAX_PAGE {return o, false}
			seen_limit, o.limit = true, int(limit)
		case "--after":
			after, valid := runhome.number_of(value)
			if !listing || o.after != 0 || !valid {return o, false}
			o.after = after
		case "--scope":
			if seen_scope || value != "local" {return o, false}
			seen_scope = true
		case "--output":
			if seen_output {return o, false}
			seen_output = true
			switch value {
			case "json": o.json, o.table = true, false
			case "table": o.table = true
			case: return o, false
			}
		case:
			return o, false
		}
	}
	return o, true
}

@(private = "file")
row_workflow :: proc(row: ^Session_Row, bytes: []u8) {
	coord, ok := runhost.catalog_snapshot_decode(bytes)
	if !ok || len(coord.id) > len(row.workflow) {return}
	row.workflow_len = copy(row.workflow[:], coord.id)
	row.version = coord.sequence
}

// One run folder. present is false for an entry that vanished. report is large
// and is reused zeroed for each row.
session_row :: proc(home: string, n: u64, report: ^runhost.Report, local_answer := false) -> (row: Session_Row, present: bool) {
	row.n = n
	facts, failure := runhome.inspect(home, n)
	if failure.reason == .None && !facts.present {return row, false}
	evidence := runhome.Evidence{private = failure.reason == .None && facts.private, journal = facts.journal}
	// The parent desk must leave owner acquisition to its pending answer.
	if evidence.private && evidence.journal && !local_answer {
		path_buf: [approot.MAX_PATH]u8
		digits: [runhome.MAX_NAME]u8
		path, ok := runhome.root(home, n, path_buf[:])
		if ok {
			report^ = {}
			_ = runhost.status_summary({"--store", path, "--run-id", runhome.number_text(n, &digits)}, report)
			code := string(report.code[:report.code_len])
			evidence.busy = strings.has_prefix(code, "busy")
			if report.kind == .View_Report {
				view := &report.view
				evidence.readable = true
				evidence.terminal = view.has_terminal
				evidence.pending = view.has_pending
				if view.has_terminal {
					switch view.terminal.cause {
					case .Succeeded: evidence.ending = .Completed
					case .Cancelled: evidence.ending = .Cancelled
					case .None: evidence.ending = .Nonterminal
					case .Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory:
						evidence.ending = .Failed
					}
				}
				if view.has_snapshot {row_workflow(&row, view.snapshot[:view.snapshot_n])}
			}
		}
	}
	if row.workflow_len == 0 && facts.snapshot_n > 0 {row_workflow(&row, facts.snapshot[:facts.snapshot_n])}
	row.state = runhome.classify(evidence)
	return row, true
}

// HOME may hold any valid text, so strings are escaped.
@(private = "file")
session_json_string :: proc(b: ^strings.Builder, text: string) {
	digits := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case c < 0x20:
			strings.write_string(b, `\u00`)
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 0xf])
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
row_json :: proc(b: ^strings.Builder, row: ^Session_Row) {
	digits: [runhome.MAX_NAME]u8
	strings.write_string(b, `{"sessionId":"`)
	strings.write_string(b, runhome.number_text(row.n, &digits))
	strings.write_string(b, `","workflowId":`)
	if row.workflow_len > 0 {
		session_json_string(b, string(row.workflow[:row.workflow_len]))
	} else {
		strings.write_string(b, "null")
	}
	strings.write_string(b, `,"status":"`)
	strings.write_string(b, runhome.state_name(row.state))
	strings.write_byte(b, '"')
}

@(private = "file")
row_table :: proc(b: ^strings.Builder, row: ^Session_Row) {
	digits: [runhome.MAX_NAME]u8
	strings.write_string(b, runhome.number_text(row.n, &digits))
	strings.write_byte(b, '\t')
	strings.write_string(b, string(row.workflow[:row.workflow_len]) if row.workflow_len > 0 else "-")
	strings.write_byte(b, '\t')
	strings.write_string(b, runhome.state_title(row.state))
	strings.write_byte(b, '\n')
}

// The latch of one report. The builder helpers drop a failed growth, so only a
// report whose latch never failed is whole.
@(private = "file")
session_latch :: proc(io: Session_IO) -> policy.Latch {
	return {backing = io.builder if io.builder.procedure != nil else context.allocator}
}

@(private = "file")
session_emit :: proc(b: ^strings.Builder, latch: ^policy.Latch, io: Session_IO) -> int {
	// Nothing is sent of a report that could not be built.
	if latch.failed {return session_memory()}
	sink := io.sink if io.sink != nil else pdfcli.write_all
	if !sink(.Out, strings.to_string(b^)) {
		default_say(SESSION_PREFIX, "error: write failed")
		return 1
	}
	return 0
}

@(private = "file")
session_listing :: proc(home, verb: string, o: ^Session_Options) -> int {
	list, failure := runhome.numbers(home, context.allocator)
	defer delete(list)
	if failure.reason != .None {return default_runs_failure(SESSION_PREFIX, failure)}
	latest := verb == "latest"
	limit := 1 if latest else o.limit
	report, report_err := new(runhost.Report)
	if report_err != nil {return session_memory()}
	defer free(report)
	latch := session_latch(o.io)
	b := strings.builder_make(policy.latch_allocator(&latch))
	defer strings.builder_destroy(&b)
	if o.table {
		strings.write_string(&b, "SESSION\tWORKFLOW\tSTATUS\n")
	} else if !latest {
		strings.write_byte(&b, '[')
	}
	count := 0
	for n in list {
		if count >= limit {break}
		if o.after != 0 && n >= o.after {continue}
		row, present := session_row(home, n, report)
		if !present {continue}
		if name, has := o.workflow.?; has && string(row.workflow[:row.workflow_len]) != name {continue}
		if state, has := o.status.?; has && row.state != state {continue}
		if o.table {
			row_table(&b, &row)
		} else {
			if count > 0 {strings.write_byte(&b, ',')}
			row_json(&b, &row)
			strings.write_byte(&b, '}')
		}
		count += 1
	}
	if !o.table {
		if !latest {
			strings.write_string(&b, "]\n")
		} else {
			if count == 0 {strings.write_string(&b, "null")}
			strings.write_byte(&b, '\n')
		}
	}
	return session_emit(&b, &latch, o.io)
}

// show and resume refuse an entry that is not private with its reason.
@(private = "file")
session_entry :: proc(home: string, n: u64, text: string) -> (facts: runhome.Facts, code: int) {
	failure: runhome.Failure
	facts, failure = runhome.inspect(home, n)
	if failure.reason != .None {return facts, default_runs_failure(SESSION_PREFIX, failure)}
	if !facts.present {
		default_say(SESSION_PREFIX, "there is no run ", text)
		return facts, 1
	}
	if !facts.private {
		default_unsafe_run_say(SESSION_PREFIX, n, &facts)
		return facts, 1
	}
	return facts, 0
}

@(private = "file")
session_show :: proc(home: string, n: u64, text: string, o: ^Session_Options) -> int {
	_, code := session_entry(home, n, text)
	if code != 0 {return code}
	report, report_err := new(runhost.Report)
	if report_err != nil {return session_memory()}
	defer free(report)
	row, present := session_row(home, n, report)
	if !present {
		default_say(SESSION_PREFIX, "there is no run ", text)
		return 1
	}
	path_buf: [approot.MAX_PATH]u8
	path, ok := runhome.root(home, n, path_buf[:])
	if !ok {
		default_say(SESSION_PREFIX, "the run folder path is too long")
		return 1
	}
	latch := session_latch(o.io)
	b := strings.builder_make(policy.latch_allocator(&latch))
	defer strings.builder_destroy(&b)
	version: [runhome.MAX_NAME]u8
	if o.json {
		row_json(&b, &row)
		strings.write_string(&b, `,"version":`)
		if row.version > 0 {
			session_json_string(&b, runhome.number_text(u64(row.version), &version))
		} else {
			strings.write_string(&b, "null")
		}
		strings.write_string(&b, `,"store":`)
		session_json_string(&b, path)
		strings.write_string(&b, "}\n")
		return session_emit(&b, &latch, o.io)
	}
	strings.write_string(&b, "run: ")
	strings.write_string(&b, text)
	strings.write_string(&b, "\nworkflow: ")
	strings.write_string(&b, string(row.workflow[:row.workflow_len]) if row.workflow_len > 0 else "-")
	strings.write_string(&b, "\nversion: ")
	strings.write_string(&b, runhome.number_text(u64(row.version), &version) if row.version > 0 else "-")
	strings.write_string(&b, "\nstatus: ")
	strings.write_string(&b, runhome.state_name(row.state))
	strings.write_string(&b, "\nstore: ")
	strings.write_string(&b, path)
	strings.write_byte(&b, '\n')
	#partial switch row.state {
	case .Not_Recorded:
		strings.write_string(&b, NOT_RECORDED_NOTE + "\n")
	case .Nonterminal:
		strings.write_string(&b, "note: continue it with: noko session resume ")
		strings.write_string(&b, text)
		strings.write_byte(&b, '\n')
	}
	return session_emit(&b, &latch, o.io)
}

@(private = "file")
session_resume :: proc(home: string, n: u64, args: []string, completed: ^bool = nil) -> int {
	facts, code := session_entry(home, n, args[1])
	if code != 0 {return code}
	if !facts.journal {
		default_say(SESSION_PREFIX, NOT_RECORDED_NOTE)
		return 1
	}
	path_buf: [approot.MAX_PATH]u8
	path, ok := runhome.root(home, n, path_buf[:])
	if !ok {
		default_say(SESSION_PREFIX, "the run folder path is too long")
		return 1
	}
	request, request_err := make([]string, len(args) + 2, context.allocator)
	if request_err != nil {return session_memory()}
	defer delete(request)
	request[0], request[1], request[2], request[3] = "--store", path, "--run-id", args[1]
	copy(request[4:], args[2:])
	return runhost.process_main("resume", request, completed = completed)
}

// args is argv after `session`, admitted by default_session_routed.
default_session_main :: proc(args: []string, completed: ^bool = nil) -> int {
	home := process_home()
	if home == "" {
		default_no_home_say(SESSION_PREFIX)
		return 2
	}
	return default_session_at(home, args, completed = completed)
}

// The same over a named home folder, which the tests make private.
default_session_at :: proc(home: string, args: []string, io := Session_IO{}, completed: ^bool = nil) -> int {
	verb := args[0]
	if verb == "resume" {
		n, ok := runhome.number_of(args[1])
		if !ok {return session_usage()}
		return session_resume(home, n, args, completed)
	}
	if verb == "show" {
		if len(args) < 2 {return session_usage()}
		n, ok := runhome.number_of(args[1])
		if !ok {return session_usage()}
		o, parsed := session_options(verb, args[2:])
		if !parsed {return session_usage()}
		o.io = io
		return session_show(home, n, args[1], &o)
	}
	o, parsed := session_options(verb, args[1:])
	if !parsed {return session_usage()}
	o.io = io
	return session_listing(home, verb, &o)
}
