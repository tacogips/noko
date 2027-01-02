#+build darwin
package main

// The receipt log of `noko events` and what every matching rule does with one
// admitted event. A writer holds the log lock from the duplicate check until the
// receipt is settled, so two processes cannot dispatch the same event.

import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import evs "../../eventsserve"
import fr "../../flowrun"
import sch "../../eventschedules"
import hookintake "../../hookintake"
import runhome "../../runhome"
import rh "../../runhost"

foreign import ees_system "system:System"
foreign ees_system {
	@(private = "file", link_name = "flock")
	ees_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

EES_LOG_NAME :: "receipts.jsonl"
// The size the reader accepts again.
EES_MAX_LOG :: evs.MAX_LOG_BYTES
// About six minutes, past the longest run without agents that may hold the
// lock. Agent runs hold it only until the child has recorded them.
@(private = "file")
EES_EMIT_WAIT :: 360 * time.Second
// A server answers busy instead, and the sender or the schedule repeats.
EES_SERVE_WAIT :: time.Second
@(private = "file")
EES_RETRY_MS :: 5

// ---------------------------------------------------------------------------
// Allocation guard
// ---------------------------------------------------------------------------

// A clone or an append deep in a call can drop a refusal, so a short list would
// look complete. Every refusal is counted here and the host asks before it acts
// on a result. A text goes through evs.Writer, which also keeps its own limit.
// lifetime: parent is borrowed. The guard outlives every value allocated through
// ees_guard_allocator, so the frame that owns the arena declares it.
Ees_Guard :: struct {
	parent:   mem.Allocator,
	failures: int,
}

ees_guard_init :: proc(g: ^Ees_Guard, parent: mem.Allocator) -> mem.Allocator {
	g^ = {parent = parent}
	return ees_guard_allocator(g)
}

ees_guard_allocator :: proc(g: ^Ees_Guard) -> mem.Allocator {
	return {procedure = ees_guard_proc, data = g}
}

@(private = "file")
ees_guard_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]u8,
	mem.Allocator_Error,
) {
	g := (^Ees_Guard)(data)
	out, err := g.parent.procedure(g.parent.data, mode, size, alignment, old_memory, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		// An unsupported resize is retried by the runtime as an allocation.
		if (err != .None && err != .Mode_Not_Implemented) || (err == .None && size > 0 && len(out) == 0) {
			g.failures += 1
		}
	}
	return out, err
}

// ---------------------------------------------------------------------------
// Receipt log
// ---------------------------------------------------------------------------

// Test only. Zero values change nothing.
Ees_Faults :: struct {
	dispatch:    bool, // a scripted rule replaces the catalog and the workflow
	launch:      bool, // the scripted rule starts an agent whose spawn fails
	fail_append: int, // the append that fails, counted from one
	short:       int, // bytes that append writes before the error
	error:       posix.Errno, // returned once after them
	truncate:    bool, // cutting an incomplete record fails
	sync:        bool, // syncing that append fails, after a cut too
	appends:     int,
	delivered:   bool,
	short_writes, write_errors, cuts, failed_syncs: int, // observed injections and cut attempts
	executed:    int, // workflows run in this process
	spawned:     int, // agent spawns attempted
}

when ODIN_TEST {
	Ees_Projection_Test :: struct {
		receipt_id: string, // borrowed from the fixture through projection
		sync: Ees_Projection_Sync,
		hits: int,
	}
} else {
	Ees_Projection_Test :: struct {}
}

Ees_Projection_Sync :: enum u8 { None, Reuse_Log, Directory }

// The result of one append.
Ees_Append :: enum u8 {
	Ok,
	Full, // nothing was written: the log would pass its limit
	Failed, // the record is not in the log, which ends where it did
	Torn, // a write stopped part way and could not be cut; the tail may still parse
	Cut_Unconfirmed, // an incomplete record was cut but the cut was not synced
	Uncertain, // the whole record is in the log but was not synced
}

// What the lock wait observes and does. The tests replace all of it.
Ees_Lock_Ops :: struct {
	// lifetime: borrowed from the caller of ees_lock_wait for that call.
	user:    rawptr,
	try:     proc(user: rawptr) -> posix.Errno, // .NONE when the lock is held now
	elapsed: proc(user: rawptr) -> time.Duration,
	stopped: proc(user: rawptr) -> bool,
	service: proc(user: rawptr), // looks after the children, then waits briefly
}

// Retries only contention and interruption, for at most budget. Any other
// error is final after one attempt.
ees_lock_wait :: proc(ops: Ees_Lock_Ops, budget: time.Duration) -> Ees_Done {
	for {
		errno := ops.try(ops.user)
		#partial switch errno {
		case .NONE:
			return .Ok
		case .EWOULDBLOCK, .EINTR:
		case:
			return .Log_Failed
		}
		if ops.stopped(ops.user) {
			return .Stopped
		}
		if ops.elapsed(ops.user) >= budget {
			return .Contended
		}
		ops.service(ops.user)
	}
}

Ees_Flock :: struct {
	fd, operation: i32,
	start:         time.Tick,
	agents:        ^Ees_Agents, // nil when there are none to look after
}

ees_flock_ops :: proc(wait: ^Ees_Flock) -> Ees_Lock_Ops {
	return {
		user = wait,
		try = proc(user: rawptr) -> posix.Errno {
			wait := (^Ees_Flock)(user)
			if ees_flock(wait.fd, wait.operation) == 0 {
				return .NONE
			}
			errno := posix.errno()
			return errno if errno != .NONE else .EIO
		},
		elapsed = proc(user: rawptr) -> time.Duration {
			return time.tick_since((^Ees_Flock)(user).start)
		},
		stopped = proc(user: rawptr) -> bool {
			return hookintake.stop_requested()
		},
		// A cancelled run is still killed on time while this process waits.
		service = proc(user: rawptr) {
			wait := (^Ees_Flock)(user)
			if wait.agents != nil {
				ees_agents_reap(wait.agents)
			}
			fr.darwin_wait(nil, EES_RETRY_MS)
		},
	}
}

Ees_Log :: struct {
	fd:       i32, // negative when a read only command found no log
	needs_lf: bool,
	size:     int, // the end of the last complete record
	line:     evs.Writer, // one rendered record, reserved before any effect
	receipts: [dynamic]evs.Receipt,
	keys:     [dynamic]evs.Key, // ordinary rows only, in physical order
	physical: [dynamic]int, // receipt index for each ordinary key
	snapshot: posix.stat_t,
	fault:    ^Ees_Faults,
	test_projection: Ees_Projection_Test,
}

ees_log_close :: proc(log: ^Ees_Log) -> bool {
	if log.fd >= 0 {
		fd := log.fd
		log.fd = -1
		return posix.close(posix.FD(fd)) == .OK
	}
	return true
}

// A writer holds the exclusive lock from the duplicate check to the append, so
// two processes cannot dispatch the same event. The list is complete or the
// open fails.
ees_log_open :: proc(
	log: ^Ees_Log,
	root_fd: i32,
	writer: bool,
	mode: evs.Mode,
	agents: ^Ees_Agents,
	guard: ^Ees_Guard,
	extra := 0, // receipts the caller is about to add
	existing_only := false,
	try_once := false,
) -> Ees_Done {
	allocator := ees_guard_allocator(guard)
	failures := guard.failures
	log.line = evs.writer(allocator)
	log.fd = -1
	log.receipts = make([dynamic]evs.Receipt, allocator)
	log.keys = make([dynamic]evs.Key, allocator)
	log.physical = make([dynamic]int, allocator)
	flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}
	if writer {
		flags += {.RDWR, .APPEND}
		if !existing_only do flags += {.CREAT}
	}
	fd := i32(posix.openat(posix.FD(root_fd), EES_LOG_NAME, flags, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {
		if writer || posix.errno() != .ENOENT {
			return .Log_Failed
		}
		return .Ok if ees_log_reserve(log, extra) else .Memory
	}
	log.fd = fd
	operation := i32(2 | 4) if writer else i32(1 | 4) // LOCK_EX or LOCK_SH with LOCK_NB
	wait := Ees_Flock{fd = fd, operation = operation, start = time.tick_now(), agents = agents}
	budget := EES_SERVE_WAIT if mode == .Serve else EES_EMIT_WAIT
	if try_once do budget = 0
	if held := ees_lock_wait(ees_flock_ops(&wait), budget); held != .Ok {
		// A manual command does not repeat itself.
		return .Log_Failed if held == .Contended && mode == .Emit else held
	}
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !sch.file_admitted(ees_meta(st)) {
		return .Log_Failed
	}
	log.snapshot = st
	if existing_only && !ees_log_stable(log, root_fd) {
		return .Log_Failed
	}
	size := i64(st.st_size)
	if size < 0 || size > evs.MAX_LOG_BYTES {
		return .Log_Failed
	}
	data, err := make([]u8, int(size), allocator)
	if err != nil {
		return .Memory
	}
	done := 0
	for done < len(data) {
		remaining: int = len(data) - done // positive by the loop condition
		n := posix.read(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			return .Log_Failed
		}
		done += int(n)
	}
	if existing_only && (!ees_file_eof(fd) || !ees_log_stable(log, root_fd)) {
		return .Log_Failed
	}
	log.size = len(data)
	log.needs_lf = len(data) > 0 && data[len(data) - 1] != '\n'
	receipts, parsed := evs.parse_log(data, allocator)
	// A dropped record or key would let its event run again.
	if !parsed || guard.failures != failures {
		return .Memory if guard.failures != failures else .Log_Failed
	}
	log.receipts = receipts
	if !ees_log_reserve(log, extra) {
		return .Memory
	}
	for r, i in log.receipts {
		if r.original_receipt_id == "" && !ees_log_index(log, r, i) {
			return .Memory
		}
	}
	return .Ok
}

// Room for the receipts read and extra more, with their keys, taken once, so
// that no list grows while rules run.
@(private = "file")
ees_log_reserve :: proc(log: ^Ees_Log, extra: int) -> bool {
	if extra < 0 || extra > max(int) - len(log.receipts) {
		return false
	}
	total := len(log.receipts) + extra
	return reserve(&log.receipts, total) == nil && reserve(&log.keys, total) == nil &&
	       reserve(&log.physical, total) == nil
}

@(private = "file")
ees_log_index :: proc(log: ^Ees_Log, r: evs.Receipt, index: int) -> bool {
	// Both destinations were reserved before recording any receipt.
	_, key_error := append(&log.keys, evs.receipt_key(r))
	_, index_error := append(&log.physical, index)
	return key_error == nil && index_error == nil
}

ees_log_stable :: proc(log: ^Ees_Log, root_fd: i32) -> bool {
	return ees_file_stable(root_fd, EES_LOG_NAME, log.fd, log.snapshot)
}

ees_log_refresh :: proc(log: ^Ees_Log, root_fd: i32) -> bool {
	next: posix.stat_t
	if posix.fstat(posix.FD(log.fd), &next) != .OK || !ees_same_file(next, log.snapshot) ||
	   i64(next.st_size) != i64(log.size) {
		return false
	}
	log.snapshot = next
	return ees_log_stable(log, root_fd)
}

@(private = "file")
ees_line_clear :: proc(log: ^Ees_Log) {
	clear(&log.line.bytes)
	log.line.failed = false
}

// Whether the log can take all of these records, and room to render the largest
// of them. Asked under the lock and before the effect they will describe.
ees_log_room :: proc(log: ^Ees_Log, guard: ^Ees_Guard, records: ..evs.Receipt) -> Ees_Done {
	failures := guard.failures
	total := 1 if log.needs_lf else 0
	largest := 0
	for r in records {
		ees_line_clear(log)
		evs.render_receipt(&log.line, r)
		if log.line.failed {
			return .Memory
		}
		total += len(log.line.bytes) + 1
		largest = max(largest, len(log.line.bytes))
	}
	// The separator and the final line feed.
	if reserve(&log.line.bytes, largest + 2) != nil || guard.failures != failures {
		return .Memory
	}
	return .Ok if evs.log_fits(log.size, total) else .Full
}

@(private = "file")
ees_log_put :: proc(log: ^Ees_Log, data: []u8) -> (int, posix.Errno) {
	length := len(data)
	f := log.fault
	if f != nil && f.appends == f.fail_append && !f.delivered {
		if f.short > 0 {
			length = min(f.short, length)
			f.short = 0
			f.short_writes += 1
		} else if f.error != .NONE {
			f.delivered = true
			f.write_errors += 1
			return -1, f.error
		}
	}
	n := posix.write(posix.FD(log.fd), raw_data(data), c.size_t(length))
	return int(n), posix.errno() if n < 0 else .NONE
}

ees_reply_projection_cut :: proc(log: ^Ees_Log, receipt_id: string, sync: Ees_Projection_Sync) -> bool {
	when ODIN_TEST {
		fault := &log.test_projection
		if sync != .None && fault.hits == 0 && fault.receipt_id == receipt_id && fault.sync == sync {
			fault.hits += 1
			return true
		}
	}
	return false
}

ees_log_sync :: proc(log: ^Ees_Log, projection: Ees_Projection_Sync = .None, receipt_id := "") -> bool {
	if ees_reply_projection_cut(log, receipt_id, projection) do return false
	f := log.fault
	if f != nil && f.sync && f.appends == f.fail_append {
		f.failed_syncs += 1
		return false
	}
	for posix.fsync(posix.FD(log.fd)) != .OK {
		if posix.errno() != .EINTR {
			return false
		}
	}
	return true
}

// Cuts an incomplete record. size is the end of the last complete one, so a
// written record is never removed. The result says how far recovery got.
@(private = "file")
ees_log_restore :: proc(log: ^Ees_Log) -> Ees_Append {
	if f := log.fault; f != nil {
		f.cuts += 1
		if f.truncate {
			return .Torn
		}
	}
	for posix.ftruncate(posix.FD(log.fd), posix.off_t(log.size)) != .OK {
		if posix.errno() != .EINTR {
			return .Torn
		}
	}
	return .Failed if ees_log_sync(log) else .Cut_Unconfirmed
}

// Renders the whole line of r as it goes into the log, with the line feed that
// the file lacks. Nothing is written unless it is Ok.
ees_log_line :: proc(log: ^Ees_Log, guard: ^Ees_Guard, r: evs.Receipt) -> Ees_Append {
	failures := guard.failures
	ees_line_clear(log)
	if log.needs_lf {
		evs.put(&log.line, "\n")
	}
	evs.render_receipt(&log.line, r)
	evs.put(&log.line, "\n")
	// A record that was not rendered whole is never written.
	if log.line.failed || guard.failures != failures {
		return .Failed
	}
	return .Ok if evs.log_fits(log.size, len(log.line.bytes)) else .Full
}

// Writes the line of ees_log_line and syncs it. A line that could not be synced
// stays, so its event is never repeated.
ees_log_write :: proc(log: ^Ees_Log) -> Ees_Append {
	if log.fault != nil {
		log.fault.appends += 1
	}
	line := log.line.bytes[:]
	done := 0
	for done < len(line) {
		n, why := ees_log_put(log, line[done:])
		if n > 0 {
			done += n
			continue
		}
		if n < 0 && why == .EINTR {
			continue
		}
		if done == 0 {
			return .Failed
		}
		return ees_log_restore(log)
	}
	log.size += done
	log.needs_lf = false
	return .Ok if ees_log_sync(log) else .Uncertain
}

ees_log_append :: proc(log: ^Ees_Log, guard: ^Ees_Guard, r: evs.Receipt) -> Ees_Append {
	if result := ees_log_line(log, guard, r); result != .Ok {
		return result
	}
	return ees_log_write(log)
}

Ees_Done :: enum u8 {
	Ok,
	Log_Failed,
	Memory, // an allocation was refused before this rule did anything
	Full, // this rule would pass the log limit: it started nothing
	Torn, // part of a record could not be removed; the log may or may not still read
	Torn_After_Run, // the same, and a workflow ran in this process
	Cut_Unconfirmed, // an incomplete record was removed, not confirmed durable
	Cut_Unconfirmed_After_Run, // the same, and a workflow ran in this process
	Uncertain, // a whole receipt was written but not synced: it started no agent
	Unrecorded, // a workflow ran in this process and its receipt is not in the log
	Uncorrected, // a failed agent run stays recorded as dispatched
	Too_Large, // the receipt of this event could not be read back: nothing was done
	Busy, // no free run slot: this rule has no receipt and started nothing
	Contended, // another writer held the log: nothing was looked at or started
	Stopped, // a stop arrived first: this rule has no receipt and started nothing
}

// Why a rule was not settled. Empty for Ok, Busy, Contended and Stopped.
ees_done_reason :: proc "contextless" (done: Ees_Done) -> (text, code: string) {
	switch done {
	case .Ok, .Busy, .Contended, .Stopped:
		return "", ""
	case .Log_Failed:
		return "receipt log unavailable", "receipt_log_unavailable"
	case .Memory:
		return "out of memory", "out_of_memory"
	case .Full:
		return "receipt log full; see noko events --skill", "receipt_log_full"
	case .Torn:
		return "receipt log may be damaged: an incomplete record could not be removed; check its last line before anything is sent again",
			"receipt_log_damaged"
	case .Torn_After_Run:
		return "a workflow ran and the receipt log may be damaged: an incomplete record could not be removed; sending the event again, even at once, may run it again",
			"effect_unrecorded_log_damaged"
	case .Cut_Unconfirmed:
		return "an incomplete receipt was removed but the removal is not confirmed durable",
			"receipt_recovery_unconfirmed"
	case .Cut_Unconfirmed_After_Run:
		return "a workflow ran without a receipt and removing its incomplete record is not confirmed durable; sending the event again may run it again",
			"effect_unrecorded_recovery_unconfirmed"
	case .Uncertain:
		return "a receipt was written but is not confirmed durable", "receipt_uncertain"
	case .Unrecorded:
		return "a workflow ran but its receipt was not recorded; sending the event again may run it again",
			"effect_unrecorded"
	case .Uncorrected:
		return "a failed agent run could not be corrected and stays recorded as dispatched",
			"correction_unrecorded"
	case .Too_Large:
		return evs.ADMIT_MESSAGES[.Too_Large], "payload_too_large"
	}
	return "receipt log unavailable", "receipt_log_unavailable"
}

// ran is true when a workflow has already run in this process.
@(private)
ees_unsettled :: proc "contextless" (result: Ees_Append, ran: bool) -> Ees_Done {
	switch result {
	case .Ok:
		return .Ok
	case .Full:
		return .Unrecorded if ran else .Full
	case .Failed:
		return .Unrecorded if ran else .Log_Failed
	case .Torn:
		return .Torn_After_Run if ran else .Torn
	case .Cut_Unconfirmed:
		return .Cut_Unconfirmed_After_Run if ran else .Cut_Unconfirmed
	case .Uncertain:
		return .Uncertain
	}
	return .Log_Failed
}

@(private = "file")
EES_UNRECORDED_RUN :: evs.UNRECORDED_AGENT

// The records a launch may write: the dispatch with the longest run number and
// its correction. Both fit before anything is started.
ees_launch_room :: proc(
	log: ^Ees_Log,
	guard: ^Ees_Guard,
	receipt: evs.Receipt,
	access: evs.Agent_Access,
) -> Ees_Done {
	digits: [runhome.MAX_NAME]u8
	for &b in digits {
		b = '9'
	}
	dispatched := receipt
	dispatched.outcome, dispatched.detail, dispatched.agent_access = .Dispatched, string(digits[:]), access
	correction := receipt
	correction.outcome, correction.detail, correction.agent_access = .Failed, EES_UNRECORDED_RUN, .None
	return ees_log_room(log, guard, dispatched, correction)
}

// Records the receipt, then starts the child. The log lock is held by the
// caller throughout. receipt becomes the state of the rule.
ees_launch :: proc(
	run: ^Ees_Run,
	log: ^Ees_Log,
	receipt: ^evs.Receipt,
	d: Ees_Dispatch,
	guard: ^Ees_Guard,
) -> Ees_Done {
	allocator := ees_guard_allocator(guard)
	// Before a slot or a run folder is taken.
	if hookintake.stop_requested() {
		return .Stopped
	}
	// The dispatched line and a correction of it.
	if room := ees_launch_room(log, guard, receipt^, d.access); room != .Ok {
		return room
	}
	agents := &run.agents
	ees_agents_reap(agents)
	slot := ees_agents_free(agents)
	if slot < 0 {
		return .Busy
	}
	number, failure := runhome.reserve(agents.home)
	path_buf: [approot.MAX_PATH]u8
	path, named := runhome.root(agents.home, number, path_buf[:])
	ees_launch_point(agents, .Reserved)
	phase := evs.Launch_Phase.Idle
	// The number stays taken and unused.
	if !evs.launch_may_record(phase, hookintake.stop_requested()) {
		return .Stopped
	}
	refused := failure.reason != .None || !named
	if refused {
		receipt.outcome, receipt.detail = .Failed, "run folder unavailable"
	} else {
		digits: [runhome.MAX_NAME]u8
		session, err := strings.clone(runhome.number_text(number, &digits), allocator)
		if err != nil {
			return .Memory
		}
		receipt.outcome, receipt.detail, receipt.agent_access = .Dispatched, session, d.access
	}
	if prepared := ees_log_line(log, guard, receipt^); prepared != .Ok {
		return .Memory if guard.failures != 0 else ees_unsettled(prepared, false)
	}
	ees_launch_point(agents, .Prepared)
	if run.source_offer != nil && !rd_sync(run.config.root_fd) do return .Uncertain
	// The last look for a stop. Once a byte is written, the line, the start and
	// any correction are finished.
	if !evs.launch_may_record(phase, hookintake.stop_requested()) {
		return .Stopped
	}
	if !ees_source_effect(run, log) do return .Stopped
	// Durable before the child exists, so a redelivery never starts it again.
	if result := ees_log_write(log); result != .Ok {
		return ees_unsettled(result, false)
	}
	if refused {
		return .Ok
	}
	ees_launch_point(agents, .Published)
	if !evs.launch_step(&phase, .Recorded) {
		return .Log_Failed
	}
	request := d.request
	request.store, request.run_id = path, number
	spawned := false
	if f := run.fault; f != nil && f.launch {
		f.spawned += 1
	} else {
		spawned = ees_agents_spawn(agents, slot, run.config.root_fd, request, allocator)
	}
	_ = evs.launch_step(&phase, .Spawned if spawned else .Spawn_Failed)
	if phase == .Started {
		_ = evs.launch_step(&phase, ees_agents_confirm(agents, slot))
	}
	if phase == .Corrected {
		receipt.outcome, receipt.detail, receipt.agent_access = .Failed, EES_UNRECORDED_RUN, .None
		// On failure the log keeps "dispatched", which is never repeated. Only the
		// correction's own bytes can be cut, and no workflow ran here.
		switch ees_log_append(log, guard, receipt^) {
		case .Ok:
		case .Torn:
			return .Torn
		case .Cut_Unconfirmed:
			return .Cut_Unconfirmed
		case .Uncertain:
			return .Uncertain
		case .Full, .Failed:
			return .Uncorrected
		}
	}
	return .Ok
}

// The values a receipt line adds around its payload: the record, agent_access,
// the envelope with its event_id, occurred_at and source_id, event_id, the
// outcome with its kind and its session or reason, receipt_id and rule_id.
EES_ROW_NODES :: evs.ENVELOPE_NODES + evs.RECEIPT_NODES

ees_count_nodes :: proc(d: ^evs.Doc, at: int) -> int {
	count := 1
	// The reader bounds the depth of a document, and so of this walk.
	for child := d.nodes[at].first; child != 0; child = d.nodes[child].sibling {
		count += ees_count_nodes(d, child)
	}
	return count
}

// Whether a receipt holding this payload stays within the node limit of the log
// reader. The byte limit of the log does not say that: a line past the node limit
// is written and then refuses the whole log. The reader takes every payload that
// evs.parse admits from outside, so only a document read under a larger limit is
// refused here.
ees_payload_readable :: proc(d: ^evs.Doc, payload: int) -> bool {
	return ees_count_nodes(d, payload) <= evs.MAX_RECEIPT_NODES - EES_ROW_NODES
}

Ees_Item :: struct {
	receipt:   evs.Receipt,
	duplicate: bool,
}

// Applies every matching rule to one admitted envelope. Strings of the items
// borrow from the arena behind guard. A refused allocation through guard, here
// or earlier in the request, stops before the next effect.
ees_process :: proc(
	run: ^Ees_Run,
	rules: []Ees_Rule,
	events: ^evs.Doc,
	envelope: evs.Envelope,
	rendered: string,
	guard: ^Ees_Guard,
) -> (
	items: [dynamic]Ees_Item,
	suppressed: bool,
	done: Ees_Done,
) {
	allocator := ees_guard_allocator(guard)
	items = make([dynamic]Ees_Item, allocator)
	suppressed = true
	if guard.failures != 0 {
		return items, suppressed, .Memory
	}
	matching := 0
	for rule in rules {
		matching += 1 if rule.source == envelope.source_id else 0
	}
	if matching == 0 {
		return items, suppressed, .Ok
	}
	// Room for every result is made once, before any effect, so that nothing
	// that ran goes unreported.
	if reserve(&items, matching) != nil {
		return items, suppressed, .Memory
	}
	log: Ees_Log
	writer := run.mode == .Emit || !run.opts.read_only
	opened := ees_log_open(&log, run.config.root_fd, writer, run.mode, &run.agents, guard, matching, try_once = run.source_offer != nil)
	log.fault = run.fault
	defer ees_log_close(&log)
	if opened != .Ok {
		// The wait for the log lock also ends on a stop.
		return items, suppressed, .Stopped if hookintake.stop_requested() else opened
	}
	if checked := ees_source_preflight(run, &log, rules, events, envelope, allocator); checked != .Ok {
		return items, suppressed, checked
	}
	reply_head: Ees_Reply_Head
	defer if reply_head.db_open do _ = rh.inbound_close(&reply_head.store)
	if reply_open := ees_reply_head(&reply_head, run, allocator); reply_open != .Ok {
		return items, suppressed, .Memory if guard.failures != 0 else reply_open
	}
	if ready := ees_reply_preflight(&reply_head, &log, rules, events, envelope, rendered, guard); ready != .Ok {
		return items, suppressed, ready
	}
	readable := false
	for rule in rules {
		if rule.source != envelope.source_id {
			continue
		}
		key := evs.Key{envelope.source_id, envelope.event_id, rule.id}
		plan := evs.match_and_deduplicate(log.keys[:], key, run.mode, run.opts.read_only)
		grant, reply_worker := ees_reply_grant_for(&reply_head, rule)
		if plan.step == .Duplicate && !reply_worker {
			append(&items, Ees_Item{log.receipts[log.physical[plan.existing]], true})
			continue
		}
		// A recorded event answers above whatever its size. Every rule carries
		// the same payload, so it is measured once, before the first record or
		// effect. A read only server writes nothing and measures nothing.
		if !readable && (reply_worker || plan.append || plan.step == .Dispatch) {
			if !ees_payload_readable(events, envelope.payload) {
				return items, suppressed, .Too_Large
			}
			readable = true
		}
		id := evs.receipt_id(key.source, key.event, key.rule)
		receipt := evs.Receipt {
			receipt_id = strings.clone(string(id[:]), allocator),
			event_id   = strings.clone(key.event, allocator),
			rule_id    = rule.id,
			source_id  = strings.clone(key.source, allocator),
			envelope   = rendered,
			outcome    = .Skipped,
			detail     = evs.READ_ONLY_REASON,
			agent_access = .None,
		}
		if guard.failures != 0 {
			return items, suppressed, .Memory
		}
		if reply_worker {
			item, result := ees_reply_dispatch(&reply_head, grant, &log, receipt, guard, matching)
			if result != .Ok do return items, suppressed, result
			suppressed = false
			append(&items, item)
			continue
		}
		launched, ran := false, false
		if plan.step == .Dispatch {
			suppressed = false
			d: Ees_Dispatch
			if run.stand_in != nil {
				d = run.stand_in(run.stand_in_user, rule)
			} else {
				d = ees_dispatch(run, rule, events, envelope, &log, receipt, guard)
			}
			if d.stopped {
				return items, suppressed, .Stopped
			}
			if d.held != .Ok {
				return items, suppressed, d.held
			}
			ran = d.ran
			// A refusal built from partial input would suppress this event for good.
			if !ran && guard.failures != 0 {
				return items, suppressed, .Memory
			}
			if d.launch {
				launched = true
				if settled := ees_launch(run, &log, &receipt, d, guard); settled != .Ok {
					return items, suppressed, settled
				}
			} else {
				receipt.outcome, receipt.detail = d.outcome, d.detail
			}
		}
		// A launch appended its own lines.
		if !launched && plan.append {
			if !ran && !ees_source_effect(run, &log) do return items, suppressed, .Stopped
			if result := ees_log_append(&log, guard, receipt); result != .Ok {
				if !ran && guard.failures != 0 {
					return items, suppressed, .Memory
				}
				return items, suppressed, ees_unsettled(result, ran)
			}
		}
		if run.source_offer != nil && run.source_offer.cp.marker != "" &&
		   !ees_source_mark(run, receipt.receipt_id, false, allocator) {
		   return items, suppressed, .Uncertain
		}
		append(&log.receipts, receipt)
		if !ees_log_index(&log, receipt, len(log.receipts) - 1) {
			return items, suppressed, .Memory
		}
		append(&items, Ees_Item{receipt, false})
	}
	if reply_head.db_open {
		reply_head.db_open = false
		if !rh.inbound_close(&reply_head.store) do return items, suppressed, .Uncertain
	}
	return items, suppressed, .Ok
}

ees_render_items :: proc(out: ^evs.Writer, items: []Ees_Item, lines: bool) {
	if !lines {
		evs.put(out, "[")
	}
	for item, i in items {
		if i != 0 && !lines {
			evs.put(out, ",")
		}
		evs.render_receipt(out, item.receipt, item.duplicate)
		if lines {
			evs.put(out, "\n")
		}
	}
	if !lines {
		evs.put(out, "]")
	}
}
