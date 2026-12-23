#+build darwin
package main

// `noko session continue|progress|rerun|resume|step-runs` over the configured
// existing store or an explicit native store
// (docs/migration/noko-legacy-sessioncli-compatibility.md). Usage errors exit 2
// before any IO. Every write happens in the runhost recovery adapter.

import "core:c"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import sc "../../sessioncli"
import tc "../../taskcommand"
import tr "../../taskreconcile"
import trl "../../taskreconcile/local"

// Bounds the raw text. The 1 MiB rule applies to the compact object.
@(private = "file")
SCLI_RAW_MESSAGE_LIMIT :: 8 * 1024 * 1024

@(private = "file")
scli_fail :: proc(code: int, message: string, subject := "", suffix := "") -> int {
	_ = pdfcli.write_all(.Err, message)
	_ = pdfcli.write_all(.Err, subject)
	_ = pdfcli.write_all(.Err, suffix)
	_ = pdfcli.write_all(.Err, "\n")
	return code
}

@(private = "file")
scli_publish :: proc(text: string, code: int) -> int {
	if !pdfcli.write_all(.Out, text) {return scli_fail(1, "noko session: error: write failed")}
	return code
}

@(private = "file")
scli_environment :: proc(name: cstring) -> string {
	value := posix.getenv(name)
	return "" if value == nil else string(value)
}

@(private = "file")
scli_usage_failure :: proc(failure: sc.Failure) -> int {
	switch failure.code {
	case .Unknown_Option:     return scli_fail(2, "unknown option: --", failure.subject)
	case .Invalid_Option:     return scli_fail(2, "invalid option: --", failure.subject)
	case .Missing_Value:      return scli_fail(2, "missing value for --", failure.subject)
	case .Unsupported_Output: return scli_fail(2, "unsupported output format: ", failure.subject, " (supported: json)")
	case .Out_Of_Memory:      return scli_fail(1, "noko session: error: out of memory")
	case .None, .Invalid_Arguments:
	}
	return scli_fail(2, "invalid arguments")
}

@(private = "file")
scli_help :: proc(action: sc.Action, allocator: mem.Allocator) -> int {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "Usage: noko session ")
	strings.write_string(&b, sc.ACTION_NAMES[action])
	strings.write_string(&b, " [arguments]\nOptions:")
	for option in sc.options_of(action) {
		strings.write_string(&b, " --")
		strings.write_string(&b, sc.OPTION_NAMES[option])
	}
	strings.write_byte(&b, '\n')
	return scli_publish(strings.to_string(b), 0)
}

@(private = "file")
scli_message_file :: proc(path: string, allocator: mem.Allocator) -> (text: string, ok: bool) {
	name := strings.clone_to_cstring(path, allocator)
	fd := posix.open(name, {.CLOEXEC, .NONBLOCK})
	if fd < 0 {return}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || u32(transmute(posix._mode_t)st.st_mode) & 0o170000 != 0o100000 {return}
	buffer, err := make([]u8, SCLI_RAW_MESSAGE_LIMIT + 1, allocator)
	if err != nil {return}
	done := 0
	for done < len(buffer) {
		remaining := len(buffer) - done
		n := posix.read(fd, raw_data(buffer[done:]), c.size_t(remaining))
		if n < 0 {return}
		if n == 0 {break}
		done += int(n)
	}
	if done > SCLI_RAW_MESSAGE_LIMIT {return}
	return string(buffer[:done]), true
}

// Argument rules that need no store.
@(private = "file")
scli_admit :: proc(request: ^sc.Request) -> (code: int, admitted: bool) {
	count := len(request.positionals)
	switch request.action {
	case .Progress, .Step_Runs:
		if count == 0 {return scli_fail(1, "missing session id"), false}
	case .Resume:
		if count != 1 {return scli_fail(1, "expected one session id"), false}
	case .Rerun:
		if count != 2 {return scli_fail(1, "expected 2 positional arguments"), false}
	case .Continue:
		if count != 1 {return scli_fail(1, "expected 1 positional arguments"), false}
		if request.seen & {.Prompt_Variant, .Continue_Session, .Resume_Step_Exec, .Follow} != {} {
			return scli_fail(2, "UNSUPPORTED_OVERRIDE: continue payload overrides are not supported by the execution provider"), false
		}
	}
	if !sc.session_id_ok(request.positionals[0]) {return scli_fail(1, "invalid session id"), false}
	return 0, true
}

@(private = "file")
scli_database :: proc(allocator: mem.Allocator) -> (database, message: string) {
	return trl.resolve_database(scli_environment("HOME"), scli_environment("XDG_CONFIG_HOME"), allocator)
}

// `session reconcile` is routed inside runhost and needs the same locator.
@(init, private = "file")
scli_install_resolver :: proc "contextless" () {
	runhost.session_database_resolver = scli_database
}

@(private = "file")
scli_reply ::proc(reply: runhost.Recovery_Reply) -> int {
	if reply.errors != "" {_ = scli_fail(reply.code, reply.errors)}
	if reply.out != "" {return scli_publish(reply.out, reply.code)}
	return reply.code
}

// Zero means no extension. Refused spellings never reach a store.
@(private = "file")
scli_max_steps :: proc(request: ^sc.Request) -> (steps: int, ok: bool) {
	if .Max_Steps not_in request.seen {return 0, true}
	value := request.value[.Max_Steps]
	parsed, valid := strconv.parse_int(value, 10)
	return parsed, valid && parsed > 0 && parsed <= tc.MAX_STEP_VISITS
}

session_commands_main :: proc(args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	if len(args) == 0 {return scli_fail(2, "invalid arguments")}
	action, known := sc.action_of(args[0])
	if !known {return scli_fail(2, "invalid arguments")}
	storage: virtual.Arena
	if virtual.arena_init_growing(&storage) != nil {return scli_fail(1, "noko session: error: out of memory")}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	request, failure := sc.parse(action, args[1:], arena)
	if failure.code != .None {return scli_usage_failure(failure)}
	if request.help {return scli_help(action, arena)}
	if code, admitted := scli_admit(&request); !admitted {return code}
	id := request.positionals[0]

	message := ""
	has_message := false
	if action == .Continue {
		from_argument := .Message_Json in request.seen
		from_file := .Message_File in request.seen
		if from_argument && from_file {return scli_fail(1, "--message-json and --message-file are mutually exclusive")}
		if from_argument {
			message, has_message = request.value[.Message_Json], true
			if len(message) > SCLI_RAW_MESSAGE_LIMIT {return scli_fail(1, "message exceeds 1 MiB")}
		}
		if from_file {
			text, read := scli_message_file(request.value[.Message_File], arena)
			if !read {return scli_fail(1, "cannot read message file")}
			message, has_message = text, true
		}
	}

	max_steps, steps_ok := scli_max_steps(&request)
	if !steps_ok {return scli_fail(1, "invalid max steps")}
	if .Acknowledge_Interrupted in request.seen && request.seen & {.Retry_Failed_Step, .Max_Steps} != {} {
		return scli_fail(1, "--acknowledge-interrupted cannot be combined with --retry-failed-step or --max-steps")
	}

	if request.seen & sc.LOCATOR_OPTIONS != {} {
		step := request.positionals[1] if action == .Rerun else ""
		return scli_reply(runhost.session_native({
			root = request.value[.Store], profile_root = request.value[.Profile_Dir], profile = request.value[.Profile],
			id = id, step = step, action = action,
			cancel = .Cancel_Interrupted in request.seen, preserve = .Preserve_History in request.seen,
			retry = .Retry_Failed_Step in request.seen, acknowledged = .Acknowledge_Interrupted in request.seen,
			max_steps = u64(max_steps),
		}, arena))
	}

	database, invalid := trl.resolve_database(scli_environment("HOME"), scli_environment("XDG_CONFIG_HOME"), arena)
	if invalid != "" {return scli_fail(1, invalid)}
	probe_lock := action == .Resume || action == .Continue || action == .Rerun
	record, reason := runhost.session_history_read(database, id, probe_lock, has_message, message, arena)
	switch reason {
	case .Unavailable:     return scli_fail(1, "session store unavailable")
	case .Corrupt:         return scli_fail(1, "session history digest mismatch")
	case .Invalid_Message: return scli_fail(1, "message must be a JSON object of at most 1 MiB")
	case .None:
	}
	header: sc.Header
	if record.found {
		decoded, valid := sc.header_of(record.header)
		if !valid || decoded.session != id {return scli_fail(1, "session history digest mismatch")}
		header = decoded
	}

	facts := sc.Facts{
		action = action,
		found = record.found,
		status = header.status,
		owner = record.owner,
		retirement = record.retirement,
		locked = record.locked,
		input = record.input,
		cancel_interrupted = .Cancel_Interrupted in request.seen,
		acknowledged = .Acknowledge_Interrupted in request.seen,
	}
	recovery := sc.needs_recovery(facts)
	decision := sc.decide(facts)
	// Input free terminal replies never look at the scope.
	scope := tc.Scope.Any
	replied := decision == .Report_Undelivered || decision == .Report_Completed || decision == .Report_Cancelled
	if (recovery || (action == .Continue && has_message && replied)) && .Scope in request.seen {
		switch request.value[.Scope] {
		case "project": scope = .Project
		case "user": scope = .User
		case: return scli_fail(1, "invalid scope")
		}
	}
	json_output := action == .Continue || .Output in request.seen
	if recovery {
		if .Mock_Scenario in request.seen {return scli_fail(1, "--mock-scenario is not supported for stored sessions")}
		return scli_reply(runhost.session_recover({
			load = trl.run_workflow, database = database, id = id, action = action, observed = record.header_text,
			input = record.input, message = record.message, scope = scope,
			cancel = .Cancel_Interrupted in request.seen, acknowledged = request.acknowledged[:],
			retry_failed = .Retry_Failed_Step in request.seen, max_steps = max_steps,
			preserve = .Preserve_History in request.seen,
			step = request.positionals[1] if action == .Rerun else "",
			json_output = json_output,
		}, arena))
	}
	out := strings.builder_make(arena)
	#partial switch decision {
	case .Show_Step_Runs:
		sc.write_step_runs(&out, record.payloads)
		return scli_publish(strings.to_string(out), 0)
	case .Show_Progress:
		now := tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
		if !sc.write_progress(&out, header, record.executions, now, arena) {return scli_fail(1, "session history digest mismatch")}
		return scli_publish(strings.to_string(out), 0)
	case .Report_Completed:
		if json_output {
			sc.write_completed(&out, header.session, header.root)
		} else {
			strings.write_string(&out, "session ")
			strings.write_string(&out, header.session)
			strings.write_string(&out, " is already completed\n")
		}
		return scli_publish(strings.to_string(out), 0)
	case .Report_Cancelled:
		if json_output {
			sc.write_cancelled(&out, header.session)
			return scli_publish(strings.to_string(out), 1)
		}
		sc.write_cancelled_hint(&out, header.session)
		return scli_fail(1, strings.to_string(out))
	case .Report_Undelivered:
		sc.write_undelivered(&out, header.status)
		return scli_publish(strings.to_string(out), 1)
	}
	return scli_fail(1, sc.refusal_text(decision))
}
