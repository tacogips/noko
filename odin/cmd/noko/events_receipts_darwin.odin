#+build darwin
package main

// The receipt log of `noko events` and what every matching rule does with one
// admitted event. A writer holds the log lock from the duplicate check until the
// receipt is settled, so two processes cannot dispatch the same event.

import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"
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
@(private = "file")
EES_MAX_LOG :: 64 * 1024 * 1024
// About six minutes, past the longest run without agents that may hold the
// lock. Agent runs hold it only until the child has recorded them.
@(private = "file")
EES_LOCK_TRIES :: 72000

// ---------------------------------------------------------------------------
// Receipt log
// ---------------------------------------------------------------------------

Ees_Log :: struct {
	fd:       i32, // negative when a read only command found no log
	needs_lf: bool,
	receipts: [dynamic]evs.Receipt,
	keys:     [dynamic]evs.Key,
}

ees_log_close :: proc(log: ^Ees_Log) {
	if log.fd >= 0 {
		_ = posix.close(posix.FD(log.fd)) // releases the lock
		log.fd = -1
	}
}

// A writer holds the exclusive lock from the duplicate check to the append, so
// two processes cannot dispatch the same event.
ees_log_open :: proc(log: ^Ees_Log, root_fd: i32, writer: bool, allocator: mem.Allocator) -> bool {
	log.fd = -1
	log.receipts = make([dynamic]evs.Receipt, allocator)
	log.keys = make([dynamic]evs.Key, allocator)
	flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}
	if writer {
		flags += {.RDWR, .CREAT, .APPEND}
	}
	fd := i32(posix.openat(posix.FD(root_fd), EES_LOG_NAME, flags, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {
		return !writer && posix.errno() == .ENOENT
	}
	log.fd = fd
	operation := i32(2 | 4) if writer else i32(1 | 4) // LOCK_EX or LOCK_SH with LOCK_NB
	locked := false
	for _ in 0 ..< EES_LOCK_TRIES {
		if ees_flock(fd, operation) == 0 {
			locked = true
			break
		}
		if hookintake.stop_requested() {
			break
		}
		fr.darwin_wait(nil, 5)
	}
	st: posix.stat_t
	if !locked || posix.fstat(posix.FD(fd), &st) != .OK || !sch.file_admitted(ees_meta(st)) {
		return false
	}
	size := i64(st.st_size)
	if size < 0 || size > EES_MAX_LOG {
		return false
	}
	data, err := make([]u8, int(size), allocator)
	if err != nil {
		return false
	}
	done := 0
	for done < len(data) {
		remaining: int = len(data) - done // positive by the loop condition
		n := posix.read(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n <= 0 {
			return false
		}
		done += int(n)
	}
	log.needs_lf = len(data) > 0 && data[len(data) - 1] != '\n'
	receipts := evs.parse_log(data, allocator) or_return
	log.receipts = receipts
	for r in log.receipts {
		append(&log.keys, evs.receipt_key(r))
	}
	return true
}

@(private = "file")
ees_log_append :: proc(log: ^Ees_Log, r: evs.Receipt, allocator: mem.Allocator) -> bool {
	line := make([dynamic]u8, allocator)
	if log.needs_lf {
		evs.put(&line, "\n")
	}
	evs.render_receipt(&line, r)
	evs.put(&line, "\n")
	done := 0
	for done < len(line) {
		remaining: int = len(line) - done // positive by the loop condition
		n := posix.write(posix.FD(log.fd), raw_data(line[done:]), c.size_t(remaining))
		if n <= 0 {
			return false
		}
		done += int(n)
	}
	log.needs_lf = false
	return posix.fsync(posix.FD(log.fd)) == .OK
}

Ees_Done :: enum u8 {
	Ok,
	Log_Failed,
	Busy, // no free slot: this rule has no receipt and started nothing
	Stopped, // a stop arrived first: this rule has no receipt and started nothing
}

// Records the receipt, then starts the child. The log lock is held by the
// caller throughout. receipt becomes the state of the rule.
@(private = "file")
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
	number, failure := runhome.reserve(agents.home)
	path_buf: [approot.MAX_PATH]u8
	path, named := runhome.root(agents.home, number, path_buf[:])
	if failure.reason != .None || !named {
		receipt.outcome, receipt.detail = .Failed, "run folder unavailable"
		return .Ok if ees_log_append(log, receipt^, allocator) else .Log_Failed
	}
	digits: [runhome.MAX_NAME]u8
	session, err := strings.clone(runhome.number_text(number, &digits), allocator)
	if err != nil {
		return .Log_Failed
	}
	receipt.outcome, receipt.detail, receipt.agent_access = .Dispatched, session, d.access
	phase := evs.Launch_Phase.Idle
	// Durable before the child exists, so a redelivery never starts it again.
	if !ees_log_append(log, receipt^, allocator) || !evs.launch_step(&phase, .Recorded) {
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
	matching := false
	for rule in run.config.rules {
		matching ||= rule.source == envelope.source_id
	}
	if !matching {
		return items, suppressed, .Ok
	}
	log: Ees_Log
	writer := run.mode == .Emit || !run.opts.read_only
	opened := ees_log_open(&log, run.config.root_fd, writer, allocator)
	defer ees_log_close(&log)
	if !opened {
		// The wait for the log lock also ends on a stop.
		return items, suppressed, .Stopped if hookintake.stop_requested() else .Log_Failed
	}
	for rule in run.config.rules {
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
		launched := false
		if plan.step == .Dispatch {
			suppressed = false
			d := ees_dispatch(run, rule, events, envelope, receipt.receipt_id, allocator)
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

ees_render_items :: proc(out: ^[dynamic]u8, items: []Ees_Item, lines: bool) {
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
