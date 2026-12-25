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

foreign import ees_system "system:System"
foreign ees_system {
	@(private = "file", link_name = "flock")
	ees_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private = "file")
EES_LOG_NAME :: "receipts.jsonl"
// About six minutes, past the longest run without agents that may hold the
// lock. Agent runs hold it only until the child has recorded them.
@(private = "file")
EES_EMIT_WAIT :: 360 * time.Second
// A server answers busy instead, and the sender or the schedule repeats.
EES_SERVE_WAIT :: time.Second
@(private = "file")
EES_RETRY_MS :: 5

// ---------------------------------------------------------------------------
// Receipt log
// ---------------------------------------------------------------------------

Ees_Done :: enum u8 {
	Ok,
	Log_Failed,
	Busy, // no free run slot: this rule has no receipt and started nothing
	Contended, // another writer held the log: nothing was looked at or started
	Stopped, // a stop arrived first: this rule has no receipt and started nothing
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
	size:     int, // bytes of the file, never above evs.MAX_LOG_BYTES
	receipts: [dynamic]evs.Receipt,
	keys:     [dynamic]evs.Key, // one for each receipt, in the same order
}

ees_log_close :: proc(log: ^Ees_Log) {
	if log.fd >= 0 {
		_ = posix.close(posix.FD(log.fd)) // releases the lock
		log.fd = -1
	}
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
	allocator: mem.Allocator,
	extra := 0, // receipts the caller is about to add
) -> Ees_Done {
	log.fd = -1
	log.receipts = make([dynamic]evs.Receipt, allocator)
	log.keys = make([dynamic]evs.Key, allocator)
	flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}
	if writer {
		flags += {.RDWR, .CREAT, .APPEND}
	}
	fd := i32(posix.openat(posix.FD(root_fd), EES_LOG_NAME, flags, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {
		if writer || posix.errno() != .ENOENT {
			return .Log_Failed
		}
		return .Ok if ees_log_reserve(log, extra) else .Log_Failed
	}
	log.fd = fd
	operation := i32(2 | 4) if writer else i32(1 | 4) // LOCK_EX or LOCK_SH with LOCK_NB
	wait := Ees_Flock{fd = fd, operation = operation, start = time.tick_now(), agents = agents}
	budget := EES_SERVE_WAIT if mode == .Serve else EES_EMIT_WAIT
	if held := ees_lock_wait(ees_flock_ops(&wait), budget); held != .Ok {
		// A manual command does not repeat itself.
		return .Log_Failed if held == .Contended && mode == .Emit else held
	}
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !sch.file_admitted(ees_meta(st)) {
		return .Log_Failed
	}
	size := i64(st.st_size)
	if size < 0 || size > evs.MAX_LOG_BYTES {
		return .Log_Failed
	}
	data, err := make([]u8, int(size), allocator)
	if err != nil {
		return .Log_Failed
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
	log.size = len(data)
	log.needs_lf = len(data) > 0 && data[len(data) - 1] != '\n'
	receipts, parsed := evs.parse_log(data, allocator)
	if !parsed {
		return .Log_Failed
	}
	log.receipts = receipts
	if !ees_log_reserve(log, extra) {
		return .Log_Failed
	}
	for r in log.receipts {
		append(&log.keys, evs.receipt_key(r))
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
	return reserve(&log.receipts, total) == nil && reserve(&log.keys, total) == nil
}

// True when lines lines of this receipt still fit, whatever its outcome.
ees_log_room :: proc(log: ^Ees_Log, r: evs.Receipt, lines: int, allocator: mem.Allocator) -> bool {
	bound, ok := evs.receipt_line_bound(r, allocator)
	return ok && bound <= evs.MAX_LOG_BYTES / lines && evs.log_fits(log.size, lines * bound)
}

// Puts into line the whole line of r as it goes into the log, with the line
// feed that the file lacks. False when it is not whole or would make the log too
// large to be read again.
ees_log_line :: proc(log: ^Ees_Log, r: evs.Receipt, line: ^evs.Writer) -> bool {
	if log.needs_lf {
		evs.put(line, "\n")
	}
	evs.render_receipt(line, r)
	evs.put(line, "\n")
	return !line.failed && evs.log_fits(log.size, len(line.bytes))
}

// Writes a line of ees_log_line and syncs it, or leaves the file as it was. A
// line that could not be synced stays, so its event is never repeated.
ees_log_write :: proc(log: ^Ees_Log, line: []u8) -> bool {
	done := 0
	for done < len(line) {
		remaining: int = len(line) - done // positive by the loop condition
		n := posix.write(posix.FD(log.fd), raw_data(line[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			_ = posix.ftruncate(posix.FD(log.fd), posix.off_t(log.size))
			return false
		}
		done += int(n)
	}
	log.size += len(line)
	log.needs_lf = false
	return posix.fsync(posix.FD(log.fd)) == .OK
}

ees_log_append :: proc(log: ^Ees_Log, r: evs.Receipt, allocator: mem.Allocator) -> bool {
	line := evs.writer(allocator)
	defer delete(line.bytes)
	return ees_log_line(log, r, &line) && ees_log_write(log, line.bytes[:])
}

// Records the receipt, then starts the child. The log lock is held by the
// caller throughout. receipt becomes the state of the rule.
ees_launch :: proc(
	run: ^Ees_Run,
	log: ^Ees_Log,
	receipt: ^evs.Receipt,
	d: Ees_Dispatch,
	allocator: mem.Allocator,
) -> Ees_Done {
	// Before a slot or a run folder is taken.
	if hookintake.stop_requested() {
		return .Stopped
	}
	agents := &run.agents
	ees_agents_reap(agents)
	slot := ees_agents_free(agents)
	if slot < 0 {
		return .Busy
	}
	// The dispatched line and a correction of it.
	if !ees_log_room(log, receipt^, 2, allocator) {
		return .Log_Failed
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
			return .Log_Failed
		}
		receipt.outcome, receipt.detail, receipt.agent_access = .Dispatched, session, d.access
	}
	line := evs.writer(allocator)
	defer delete(line.bytes)
	if !ees_log_line(log, receipt^, &line) {
		return .Log_Failed
	}
	ees_launch_point(agents, .Prepared)
	// The last look for a stop. Once a byte is written, the line, the start and
	// any correction are finished.
	if !evs.launch_may_record(phase, hookintake.stop_requested()) {
		return .Stopped
	}
	// Durable before the child exists, so a redelivery never starts it again.
	if !ees_log_write(log, line.bytes[:]) {
		return .Log_Failed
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
	spawned := ees_agents_spawn(agents, slot, run.config.root_fd, request, allocator)
	_ = evs.launch_step(&phase, .Spawned if spawned else .Spawn_Failed)
	if phase == .Started {
		_ = evs.launch_step(&phase, ees_agents_confirm(agents, slot))
	}
	if phase == .Corrected {
		receipt.outcome, receipt.detail, receipt.agent_access = .Failed, "agent run was not recorded", .None
		// On failure the log keeps "dispatched", which is never repeated.
		if !ees_log_append(log, receipt^, allocator) {
			return .Log_Failed
		}
	}
	return .Ok
}

Ees_Item :: struct {
	receipt:   evs.Receipt,
	duplicate: bool,
}

// Applies every matching rule to one admitted envelope. Strings of the items
// borrow from allocator.
ees_process :: proc(
	run: ^Ees_Run,
	rules: []Ees_Rule,
	events: ^evs.Doc,
	envelope: evs.Envelope,
	rendered: string,
	allocator: mem.Allocator,
) -> (
	items: [dynamic]Ees_Item,
	suppressed: bool,
	done: Ees_Done,
) {
	items = make([dynamic]Ees_Item, allocator)
	suppressed = true
	matches := 0
	for rule in rules {
		if rule.source == envelope.source_id {
			matches += 1
		}
	}
	if matches == 0 {
		return items, suppressed, .Ok
	}
	// Room for every result is made once, before any effect, so that nothing
	// that ran goes unreported.
	if reserve(&items, matches) != nil {
		return items, suppressed, .Log_Failed
	}
	log: Ees_Log
	writer := run.mode == .Emit || !run.opts.read_only
	opened := ees_log_open(&log, run.config.root_fd, writer, run.mode, &run.agents, allocator, matches)
	defer ees_log_close(&log)
	if opened != .Ok {
		// The wait for the log lock also ends on a stop.
		return items, suppressed, .Stopped if hookintake.stop_requested() else opened
	}
	for rule in rules {
		if rule.source != envelope.source_id {
			continue
		}
		key := evs.Key{envelope.source_id, envelope.event_id, rule.id}
		plan := evs.match_and_deduplicate(log.keys[:], key, run.mode, run.opts.read_only)
		if plan.step == .Duplicate {
			append(&items, Ees_Item{log.receipts[plan.existing], true})
			continue
		}
		id := evs.receipt_id(key.source, key.event, key.rule)
		receipt_id, id_err := strings.clone(string(id[:]), allocator)
		event_id, event_err := strings.clone(key.event, allocator)
		source_id, source_err := strings.clone(key.source, allocator)
		if id_err != nil || event_err != nil || source_err != nil {
			return items, suppressed, .Log_Failed
		}
		receipt := evs.Receipt {
			receipt_id   = receipt_id,
			event_id     = event_id,
			rule_id      = rule.id,
			source_id    = source_id,
			envelope     = rendered,
			outcome      = .Skipped,
			detail       = evs.READ_ONLY_REASON,
			agent_access = .None,
		}
		launched := false
		if plan.step == .Dispatch {
			suppressed = false
			// A workflow without agents runs inside ees_dispatch.
			if !ees_log_room(&log, receipt, 1, allocator) {
				return items, suppressed, .Log_Failed
			}
			d: Ees_Dispatch
			if run.stand_in != nil {
				d = run.stand_in(run.stand_in_user, rule)
			} else {
				d = ees_dispatch(run, rule, events, envelope, receipt.receipt_id, allocator)
			}
			if d.stopped {
				return items, suppressed, .Stopped
			}
			if d.launch {
				launched = true
				if settled := ees_launch(run, &log, &receipt, d, allocator); settled != .Ok {
					return items, suppressed, settled
				}
			} else {
				receipt.outcome, receipt.detail = d.outcome, d.detail
			}
		}
		// A launch appended its own lines.
		if !launched && plan.append && !ees_log_append(&log, receipt, allocator) {
			return items, suppressed, .Log_Failed
		}
		append(&log.receipts, receipt)
		append(&log.keys, evs.receipt_key(receipt))
		append(&items, Ees_Item{receipt, false})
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
