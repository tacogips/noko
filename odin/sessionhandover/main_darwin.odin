#+build darwin
package sessionhandover

// The one command-line entry. Failure output is a fixed slug that never repeats
// an argument, path, payload, signature or backend error.

import wb "../workboard"
import wp "../workplan"
import flowrun "../flowrun"
import "core:c"
import "core:strings"
import "core:sys/posix"

@(private)
reason_slugs := [wb.Session_Reason]string {
	.None             = "none",
	.Invalid          = "invalid",
	.Stale_Version    = "stale-version",
	.Stale_Revision   = "stale-revision",
	.Stale_Generation = "stale-generation",
	.Stale_Attempt    = "stale-attempt",
	.Stale_History    = "stale-history",
	.Stale_Run        = "stale-run",
	.Not_Authorized   = "not-authorized",
	.Bad_Signature    = "bad-signature",
	.Foreign_Store    = "foreign-store",
	.Missing_Task     = "missing-task",
	.Scope_Mismatch   = "scope-mismatch",
	.Unbound          = "unbound-session",
	.Ambiguous        = "ambiguous-session",
	.Wrong_Task       = "task-mismatch",
	.Already_Bound    = "already-bound",
	.Inactive         = "inactive",
	.Delegated        = "delegated-unsupported",
	.Run_Mismatch     = "run-mismatch",
	.No_Pending       = "no-pending",
	.Table_Full       = "history-full",
	.Overflow         = "overflow",
	.Collision        = "collision",
	.Corrupt          = "corrupt",
	.Out_Of_Memory    = "out-of-memory",
}

@(private)
fault_slugs := [Fault]string {
	.None             = "none",
	.Unsafe_Store     = "unsafe-store",
	.Unsafe_Run_Store = "unsafe-run-store",
	.Busy             = "busy",
	.Run_Unavailable  = "run-unavailable",
	.Run_Unconfirmed  = "run-unconfirmed",
	.Board            = "board-unavailable",
	.Indeterminate    = "durability-unconfirmed",
	.Clock            = "clock",
}

outcome_slug :: proc "contextless" (o: Outcome) -> string {
	if o.fault != .None {return fault_slugs[o.fault]}
	if o.why != .None {return reason_slugs[o.why]}
	return "board-unavailable"
}

@(private)
write_all :: proc(fd: posix.FD, text: string) -> bool {
	data := transmute([]u8)text
	done := 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(fd, raw_data(data[done:]), c.size_t(uint(remaining)))
		if n <= 0 || int(n) > remaining {return false}
		done += int(n)
	}
	return true
}

@(private)
fail :: proc(code: int, slug: string) -> int {
	_ = write_all(2, "noko session handover: error: ")
	_ = write_all(2, slug)
	_ = write_all(2, "\n")
	return code
}

process_main :: proc(args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return write_all(1, USAGE) ? 0 : 1
	}
	options, parsed := parse_options(args)
	if !parsed {return fail(2, "usage")}
	if options.refused || (options.scope != "" && options.scope != "local") {return fail(1, "unsupported")}
	_, versioned := options.expected.?
	if options.profile != "local" || options.target != "local" || !options.write ||
	   options.operation != OPERATION || !versioned {
		return fail(1, "denied")
	}

	wire: [wp.MAX_SESSION_WIRE]u8
	intent, sig, decoded := decode_signed(options.request, options.signature, wire[:])
	if !decoded {return fail(2, "usage")}
	if !arguments_match(&options, &intent) {return fail(1, "signed-mismatch")}

	cwd: [MAX_PATH + 1]u8
	if posix.getcwd(raw_data(cwd[:]), len(cwd)) == nil {return fail(1, "working-directory")}
	base := string(cstring(raw_data(cwd[:])))
	if options.working_dir != "" {
		joined, ok := join_directory(base, options.working_dir, context.temp_allocator)
		if !ok {return fail(1, "working-directory")}
		base = joined
		fd, opened := walk_directory(base)
		if !opened {return fail(1, "working-directory")}
		posix.close(posix.FD(fd))
	}
	board_path, board_ok := join_directory(base, options.store, context.temp_allocator)
	if !board_ok {return fail(1, "unsafe-store")}
	run_path, run_ok := join_directory(base, options.run_store, context.temp_allocator)
	if !run_ok {return fail(1, "unsafe-run-store")}

	paths := Paths{store = board_path, run_store = run_path, topic = options.topic}
	reply, outcome := submit(paths, request_of(&options, intent, sig))
	defer reply_release(&reply)
	if !succeeded(outcome) || !reply.found {return fail(1, outcome_slug(outcome))}

	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	receipt := &reply.receipt
	render(&out, View{receipt.request, receipt.task, receipt.attempt, receipt.reason, receipt.sinks, receipt.at}, options.text)
	if !write_all(1, strings.to_string(out)) {return fail(1, "output")}
	return 0
}
