#+build darwin
package main

// `noko loop diff|promote|recover|start`. Decisions live in odin/loopops. This
// file owns file and store lifetimes, the composition of the frozen reader,
// baseline store, rerun and run entries, and process output.
// See docs/migration/noko-legacy-loop-ops.md.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import fr "../../flowrun"
import lb "../../loopbaseline"
import st "../../loopbaseline/store"
import lo "../../loopops"
import lv "../../loopviews"
import phcli "../../planhost/cli"
import runhost "../../runhost"

@(private = "file")
LOOP_OPS_ARENA_BYTES :: 8 << 20

@(private = "file")
loop_ops_report :: proc(message: string) {
	_ = fr.native_write(.Err, "noko loop: error: ")
	_ = fr.native_write(.Err, message)
	_ = fr.native_write(.Err, "\n")
}

@(private = "file")
loop_ops_usage :: proc(help: string) -> int {
	loop_ops_report("usage error")
	_ = fr.native_write(.Err, help)
	return lo.EXIT_USAGE
}

@(private = "file")
loop_ops_refused :: proc(message: string) -> int {
	loop_ops_report(message)
	return lo.EXIT_REFUSED
}

@(private = "file")
loop_ops_print :: proc(text: string, code: int) -> int {
	if !fr.native_write(.Out, text) { return loop_ops_refused("writing the result failed") }
	return code
}

// The exit of a command that did not parse to Ok.
@(private = "file")
loop_ops_unparsed :: proc(outcome: lo.Outcome, help: string) -> int {
	switch outcome.status {
	case .Help: return loop_ops_print(help, lo.EXIT_OK)
	case .Usage: return loop_ops_usage(help)
	case .Refused: return loop_ops_refused(outcome.message)
	case .Ok:
	}
	return lo.EXIT_REFUSED
}

@(private)
Loop_Ops_File :: struct {
	storage:   []u8,
	n:         int,
	allocator: mem.Allocator,
}

// Borrow the validated bytes until file is destroyed.
@(private)
loop_ops_file_bytes :: proc(file: ^Loop_Ops_File) -> []u8 {
	return file.storage[:file.n]
}

@(private)
loop_ops_file_destroy :: proc(file: ^Loop_Ops_File) {
	if file == nil { return }
	loop_ops_wipe(file.storage, file.allocator)
	file^ = {}
}

// Fill the local owner with the allocation from an open regular file.
@(private = "file")
loop_ops_read_open :: proc(fd: posix.FD, allocator: mem.Allocator, file: ^Loop_Ops_File) -> bool {
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || !posix.S_ISREG(info.st_mode) { return false }
	if info.st_size < 0 || i64(info.st_size) > i64(fr.MAX_INPUT_BYTES) { return false }
	// One spare byte detects a file that grew after fstat.
	buf, alloc_error := make([]u8, int(info.st_size) + 1, allocator)
	if alloc_error != nil { return false }
	file.storage = buf
	file.allocator = allocator
	n := 0
	for n < len(buf) {
		// Positive by the loop condition. Typed here because a `uint` cast
		// around `len` would retype it and clash with `n`.
		remaining := len(buf) - n
		got := posix.read(fd, raw_data(buf[n:]), uint(remaining))
		if got < 0 && posix.errno() == .EINTR { continue }
		if got < 0 { return false }
		// End of file. A short read before it continues the loop.
		if got == 0 { break }
		n += int(got)
	}
	if n != int(info.st_size) { return false }
	file.n = n
	return true
}

// One regular file of at most MAX_INPUT_BYTES. Symlinks, directories and
// special files are refused. The caller supplies an empty owner slot.
@(private)
loop_ops_read_file :: proc(path: string, allocator: mem.Allocator, out: ^Loop_Ops_File) -> bool {
	if out == nil { return false }
	out^ = {}
	terminated, path_error := strings.concatenate({path, "\x00"}, allocator)
	if path_error != nil { return false }
	defer delete(terminated, allocator)
	fd := posix.open(cstring(raw_data(terminated)), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {})
	if fd < 0 { return false }
	file: Loop_Ops_File
	defer loop_ops_file_destroy(&file)
	read := loop_ops_read_open(fd, allocator, &file)
	closed := posix.close(fd) == .OK
	if !read || !closed { return false }
	out^ = file
	file = {}
	return true
}

@(private = "file")
loop_ops_wipe :: proc(data: []u8, allocator: mem.Allocator) {
	if raw_data(data) == nil { return }
	mem.zero_explicit(raw_data(data), len(data))
	delete(data, allocator)
}

@(private = "file")
loop_ops_promote :: proc(tail: []string) -> int {
	command: lo.Promote_Command
	if outcome := lo.parse_promote(tail, &command); outcome.status != .Ok {
		return loop_ops_unparsed(outcome, lo.PROMOTE_HELP)
	}
	backing, backing_error := make([]u8, LOOP_OPS_ARENA_BYTES)
	if backing_error != nil { return loop_ops_refused("out of memory") }
	defer loop_ops_wipe(backing, context.allocator)
	file: Loop_Ops_File
	if !loop_ops_read_file(command.file, context.allocator, &file) { return loop_ops_refused("workflow file is unavailable") }
	defer loop_ops_file_destroy(&file)
	arena: mem.Arena
	mem.arena_init(&arena, backing)
	a := mem.arena_allocator(&arena)
	meta, err := lo.decode_loop(loop_ops_file_bytes(&file), a)
	if err != .None { return loop_ops_refused(lo.decode_message(err)) }
	report := lo.evaluate_readiness(meta)
	if report.outcome == .No_Loop_Metadata { return loop_ops_refused(lo.decode_message(.No_Loop_Metadata)) }
	out, out_error := strings.builder_make_len_cap(0, 4096, a)
	if out_error != nil { return loop_ops_refused("out of memory") }
	lo.render_readiness(&out, report)
	return loop_ops_print(strings.to_string(out), lo.readiness_exit(report))
}

// The canonical rerun argument vector in the order parse_rerun admits.
@(private = "file")
loop_ops_rerun_argv :: proc(c: ^lo.Recover_Command, run_text, session_text, step: string) -> []string {
	argv := [?]string{lo.FLAG_STORE, c.root, lo.FLAG_RUN_ID, run_text, "--from-run", session_text, lo.FLAG_FROM_STEP, step}
	out, err := make([]string, len(argv) + len(c.grant))
	if err != nil { return nil }
	copy(out, argv[:])
	copy(out[len(argv):], c.grant)
	return out
}

// Decimal text of a run ID. Canonical input spelling equals this.
@(private = "file")
loop_ops_decimal :: proc(value: u64, buf: []u8) -> string {
	i := len(buf)
	x := value
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	return string(buf[i:])
}

@(private = "file")
loop_ops_recover :: proc(tail: []string) -> int {
	command: lo.Recover_Command
	if outcome := lo.parse_recover(tail, &command); outcome.status != .Ok {
		return loop_ops_unparsed(outcome, lo.RECOVER_HELP)
	}
	if !runhost.root_spelling_ok(command.root) { return loop_ops_usage(lo.RECOVER_HELP) }
	session_buf, run_buf: [20]u8
	session_text := loop_ops_decimal(command.session, session_buf[:])
	run_text := loop_ops_decimal(command.new_id, run_buf[:])
	// The rerun parser judges the grant before any file is read.
	probe := loop_ops_rerun_argv(&command, run_text, session_text, "probe")
	if probe == nil { return loop_ops_refused("out of memory") }
	defer delete(probe)
	if _, kind := runhost.parse_rerun(probe); kind != .Ok { return loop_ops_usage(lo.RECOVER_HELP) }

	policy_file: Loop_Ops_File
	backing: []u8
	defer {
		loop_ops_file_destroy(&policy_file)
		loop_ops_wipe(backing, context.allocator)
	}
	table: []lo.Gate
	arena: mem.Arena
	if command.has_gate {
		if !loop_ops_read_file(command.policy, context.allocator, &policy_file) { return loop_ops_refused("policy file is unavailable") }
		backing_error: mem.Allocator_Error
		backing, backing_error = make([]u8, LOOP_OPS_ARENA_BYTES)
		if backing_error != nil { return loop_ops_refused("out of memory") }
		mem.arena_init(&arena, backing)
		err: lo.Decode_Error
		table, err = lo.decode_gate_policy(loop_ops_file_bytes(&policy_file), mem.arena_allocator(&arena))
		if err != .None { return loop_ops_refused(lo.decode_message(err)) }
	}
	step, reason := lo.select_recovery(command.has_step, command.step, command.has_gate, command.gate, table)
	if reason != .None { return loop_ops_refused(lo.selector_message(reason)) }
	argv := loop_ops_rerun_argv(&command, run_text, session_text, step)
	if argv == nil { return loop_ops_refused("out of memory") }
	defer delete(argv)
	return runhost.rerun_main(argv)
}

@(private = "file")
loop_ops_start :: proc(tail: []string) -> int {
	route, refusal := lo.classify_start(tail)
	switch refusal {
	case .None:
	case .Help: return loop_ops_print(lo.START_HELP, lo.start_exit(refusal))
	case .Empty:
		_ = fr.native_write(.Err, lo.START_HELP)
		return lo.start_exit(refusal)
	case .Remote_Unsupported:
		loop_ops_report("remote --endpoint is not supported")
		return lo.start_exit(refusal)
	case .Misplaced_Store:
		loop_ops_report("--store must lead the start arguments")
		return lo.start_exit(refusal)
	}
	switch route {
	case .Review: return phcli.review_main(tail)
	case .Durable: return runhost.process_main("run", tail)
	case .Standalone: return phcli.run_main(tail)
	}
	return lo.EXIT_REFUSED
}

// ---- diff ---------------------------------------------------------------------

@(private = "file")
Loop_Ops_Diff :: struct {
	command:  lo.Diff_Command,
	batch:    lv.Batch,
	store:    st.Store,
	row:      lb.Row,
	facts:    runhost.Loop_Facts,
	sessions: [lv.MAX_RUNS]lv.Session,
	evidence: lb.Evidence,
}

@(private = "file")
loop_ops_reader_text :: proc(reason: runhost.Loop_Reason) -> string {
	switch reason {
	case .None: return ""
	case .Unavailable: return "session or run store is unavailable"
	case .Busy: return "run store is busy"
	case .Invalid_Receipt: return "session receipt is invalid"
	case .Stale: return "session is not at the granted revision"
	case .Mismatch: return "session does not match the granted definition"
	case .Corrupt: return "session evidence is corrupt"
	case .Limit: return "session evidence exceeds a read limit"
	case .Ownership_Lost: return "session evidence changed during the read"
	case .Missing_Evidence: return "session review evidence is missing"
	}
	return "session or run store is unavailable"
}

// Map the closed receipts of one replayed journal onto the shared projection.
@(private = "file")
loop_ops_project :: proc(facts: ^runhost.Loop_Facts, out: ^lv.Session) -> bool {
	if facts.n < 0 || facts.n > lv.MAX_ROWS { return false }
	rows: [lv.MAX_ROWS]lv.Closed
	for row, i in facts.rows[:facts.n] {
		role: lv.Role
		switch row.role {
		case .Verify: role = .Verify
		case .Review: role = .Review
		case .Repair: role = .Repair
		case .Accept: role = .Accept
		}
		disposition: lv.Disposition
		switch row.disposition {
		case .Absent: return false
		case .Success: disposition = .Success
		case .Failure: disposition = .Failure
		case .Unlaunched: disposition = .Unlaunched
		case .Uncertain: disposition = .Uncertain
		}
		verdict: lv.Verdict
		switch row.verdict {
		case .Invalid: verdict = .None
		case .Passed: verdict = .Passed
		case .Rejected: verdict = .Rejected
		case .Repaired: verdict = .Repaired
		case .Accepted: verdict = .Accepted
		}
		rows[i] = {role, row.step, row.serial, disposition, verdict}
	}
	status: lv.Status
	switch facts.cause {
	case .None: status = .Incomplete
	case .Succeeded: status = .Succeeded
	case .Failed: status = .Failed
	case .Step_Limit: status = .Step_Limit
	case .Timeout: status = .Timeout
	case .Cancelled: status = .Cancelled
	case .Stalled: status = .Stalled
	case .Ambiguous: status = .Ambiguous
	case .Exhausted: status = .Exhausted
	case .Internal: status = .Internal
	case .Out_Of_Memory: status = .Out_Of_Memory
	}
	contract := lv.Contract{facts.definition, facts.steps, facts.verifier, facts.max_visits, facts.max_equal}
	return lv.project(out, facts.run_id, facts.revision, contract, status, facts.accepted, rows[:facts.n])
}

// Load one demanded run once at its granted revision and definition.
@(private = "file")
loop_ops_demand :: proc(w: ^Loop_Ops_Diff, reader: ^runhost.Loop_Reader, id: u64) -> (slot: int, refusal: string) {
	found, load, ok := lv.batch_demand(&w.batch, id)
	if !ok { return 0, "a referenced session has no grant" }
	if !load { return found, "" }
	c := &w.command
	if reason := runhost.loop_reader_load(reader, id, c.revisions[found], c.definition, &w.facts); reason != .None {
		lv.batch_poison(&w.batch)
		return 0, loop_ops_reader_text(reason)
	}
	if !loop_ops_project(&w.facts, &w.sessions[found]) {
		lv.batch_poison(&w.batch)
		return 0, "session evidence cannot be projected"
	}
	if !lv.batch_confirm(&w.batch, found, w.facts.revision) { return 0, "session is not at the granted revision" }
	return found, ""
}

// Decide and render under the reader lock. Nothing is printed here.
@(private = "file")
loop_ops_compare :: proc(
	w: ^Loop_Ops_Diff, reader: ^runhost.Loop_Reader, out: ^strings.Builder, a: mem.Allocator,
) -> (refusal: string) {
	c := &w.command
	stored := false
	if !c.has_baseline {
		if reason := st.open(&w.store, c.root, c.definition, false); reason != .None { return "baseline store is unavailable" }
		if reason := st.read(&w.store, &w.row); reason != .None { return "baseline store is unavailable" }
		stored = w.row.present
	}
	baseline, selection := lo.select_baseline(c.has_baseline, c.baseline, stored, w.row.evidence.id)
	if selection != .None { return "missing baseline session" }
	switch lb.demand_exact(c.ids[:c.n], baseline, c.candidate) {
	case .None:
	case .Grant_Unused: return "a grant names a session this command does not use"
	case .Grant_Missing: return "a referenced session has no grant"
	case .Invalid_Input, .No_Baseline, .No_Gates, .Exists, .Stale_State, .Stale_Grant, .Stale_Evidence,
	     .Contract_Mismatch, .Not_Confirmed, .Generation_Exhausted, .No_Match, .No_Candidate, .Ambiguous:
		return "invalid grants"
	}
	if !lv.batch_init(&w.batch, c.ids[:c.n], c.revisions[:c.n]) || !lv.batch_open(&w.batch) { return "invalid grants" }
	before, before_refusal := loop_ops_demand(w, reader, baseline)
	if before_refusal != "" { return before_refusal }
	after, after_refusal := loop_ops_demand(w, reader, c.candidate)
	if after_refusal != "" { return after_refusal }
	if !c.has_baseline {
		if !lb.evidence_from(&w.evidence, &w.sessions[before]) { return "session evidence cannot be projected" }
		if lb.evidence_current(&w.row.evidence, &w.evidence) != .None {
			return "stored baseline does not match the committed gate evidence"
		}
	}
	if w.sessions[before].contract != w.sessions[after].contract { return "sessions do not share one review contract" }
	left, left_error := lv.gates_node(&w.sessions[before], a)
	right, right_error := lv.gates_node(&w.sessions[after], a)
	if left_error != .None || right_error != .None { return "gate comparison exceeds a limit" }
	changes, diff_error := lv.diff(left, right, a)
	if diff_error != .None || !lo.render_changes(out, changes, a) { return "gate comparison exceeds a limit" }
	held := runhost.loop_reader_confirm(reader) == .None
	if !lv.batch_fence(&w.batch, held) || !lv.batch_settle(&w.batch, true) || !lv.batch_publish(&w.batch) {
		return "evidence or ownership changed before publication"
	}
	return ""
}

@(private = "file")
loop_ops_diff :: proc(tail: []string) -> int {
	w, work_error := new(Loop_Ops_Diff)
	if work_error != nil { return loop_ops_refused("out of memory") }
	defer {
		mem.zero_explicit(w, size_of(Loop_Ops_Diff))
		free(w)
	}
	if outcome := lo.parse_diff(tail, &w.command); outcome.status != .Ok {
		return loop_ops_unparsed(outcome, lo.DIFF_HELP)
	}
	if !runhost.root_spelling_ok(w.command.root) { return loop_ops_usage(lo.DIFF_HELP) }
	w.store.root_fd = -1
	backing, backing_error := make([]u8, LOOP_OPS_ARENA_BYTES)
	if backing_error != nil { return loop_ops_refused("out of memory") }
	defer loop_ops_wipe(backing, context.allocator)
	arena: mem.Arena
	mem.arena_init(&arena, backing)
	a := mem.arena_allocator(&arena)
	out, out_error := strings.builder_make_len_cap(0, 1 << 16, a)
	if out_error != nil { return loop_ops_refused("out of memory") }

	reader, open_reason := runhost.loop_reader_open(w.command.root, context.allocator)
	if open_reason != .None { return loop_ops_refused(loop_ops_reader_text(open_reason)) }
	refusal := loop_ops_compare(w, reader, &out, a)
	closed := st.close(&w.store)
	closed = runhost.loop_reader_close(reader) && closed
	if !closed { return loop_ops_refused("cleanup failed") }
	if refusal != "" { return loop_ops_refused(refusal) }
	return loop_ops_print(strings.to_string(out), lo.EXIT_OK)
}

// args starts at the word after `loop`.
loop_ops_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	if len(args) == 0 { return lo.EXIT_USAGE }
	switch args[0] {
	case "diff": return loop_ops_diff(args[1:])
	case "promote": return loop_ops_promote(args[1:])
	case "recover": return loop_ops_recover(args[1:])
	case "start": return loop_ops_start(args[1:])
	}
	return lo.EXIT_USAGE
}
