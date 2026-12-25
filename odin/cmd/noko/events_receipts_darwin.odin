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
EES_MAX_LOG :: 64 * 1024 * 1024
// About six minutes, past the longest run without agents that may hold the
// lock. Agent runs hold it only until the child has recorded them.
@(private = "file")
EES_LOCK_TRIES :: 72000

// ---------------------------------------------------------------------------
// Allocation guard
// ---------------------------------------------------------------------------

// The event library appends and clones without reporting a refusal, so a short
// list or a short rendering would look complete. Every refusal is counted here
// and the host asks before it acts on a result.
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

// The result of one append.
Ees_Append :: enum u8 {
	Ok,
	Full, // nothing was written: the log would pass its limit
	Failed, // the record is not in the log, which ends where it did
	Torn, // a write stopped part way and could not be cut; the tail may still parse
	Cut_Unconfirmed, // an incomplete record was cut but the cut was not synced
	Uncertain, // the whole record is in the log but was not synced
}

Ees_Log :: struct {
	fd:       i32, // negative when a read only command found no log
	needs_lf: bool,
	size:     int, // the end of the last complete record
	line:     [dynamic]u8, // one rendered record, reserved before any effect
	receipts: [dynamic]evs.Receipt,
	keys:     [dynamic]evs.Key,
	fault:    ^Ees_Faults,
}

ees_log_close :: proc(log: ^Ees_Log) {
	if log.fd >= 0 {
		_ = posix.close(posix.FD(log.fd)) // releases the lock
		log.fd = -1
	}
}

// A writer holds the exclusive lock from the duplicate check to the append, so
// two processes cannot dispatch the same event.
ees_log_open :: proc(log: ^Ees_Log, root_fd: i32, writer: bool, guard: ^Ees_Guard) -> bool {
	allocator := ees_guard_allocator(guard)
	failures := guard.failures
	log.fd = -1
	log.line = make([dynamic]u8, allocator)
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
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			return false
		}
		done += int(n)
	}
	log.size = len(data)
	log.needs_lf = len(data) > 0 && data[len(data) - 1] != '\n'
	receipts := evs.parse_log(data, allocator) or_return
	log.receipts = receipts
	// A dropped record or key would let its event run again.
	if reserve(&log.keys, len(receipts)) != nil || guard.failures != failures {
		return false
	}
	for r in log.receipts {
		append(&log.keys, evs.receipt_key(r))
	}
	return true
}

// Whether the log can take all of these records, and room to render the largest
// of them. Asked under the lock and before the effect they will describe.
ees_log_room :: proc(log: ^Ees_Log, guard: ^Ees_Guard, records: ..evs.Receipt) -> Ees_Done {
	failures := guard.failures
	total := 1 if log.needs_lf else 0
	largest := 0
	for r in records {
		clear(&log.line)
		evs.render_receipt(&log.line, r)
		total += len(log.line) + 1
		largest = max(largest, len(log.line))
	}
	// The separator and the final line feed.
	if reserve(&log.line, largest + 2) != nil || guard.failures != failures {
		return .Memory
	}
	return .Ok if total <= EES_MAX_LOG - log.size else .Full
}

@(private = "file")
ees_log_write :: proc(log: ^Ees_Log, data: []u8) -> (int, posix.Errno) {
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

@(private = "file")
ees_log_sync :: proc(log: ^Ees_Log) -> bool {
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

ees_log_append :: proc(log: ^Ees_Log, guard: ^Ees_Guard, r: evs.Receipt) -> Ees_Append {
	failures := guard.failures
	clear(&log.line)
	if log.needs_lf {
		evs.put(&log.line, "\n")
	}
	evs.render_receipt(&log.line, r)
	evs.put(&log.line, "\n")
	// A record that was not rendered whole is never written.
	if guard.failures != failures {
		return .Failed
	}
	if len(log.line) > EES_MAX_LOG - log.size {
		return .Full
	}
	if log.fault != nil {
		log.fault.appends += 1
	}
	line := log.line[:]
	done := 0
	for done < len(line) {
		n, why := ees_log_write(log, line[done:])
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
	Busy, // no free slot: this rule has no receipt and started nothing
	Stopped, // a stop arrived first: this rule has no receipt and started nothing
}

// Why a rule was not settled. Empty for Ok, Busy and Stopped.
ees_done_reason :: proc "contextless" (done: Ees_Done) -> (text, code: string) {
	switch done {
	case .Ok, .Busy, .Stopped:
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
@(private = "file")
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
EES_UNRECORDED_RUN :: "agent run was not recorded"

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
@(private = "file")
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
		return ees_unsettled(ees_log_append(log, guard, receipt^), false)
	}
	digits: [runhome.MAX_NAME]u8
	session, err := strings.clone(runhome.number_text(number, &digits), allocator)
	if err != nil {
		return .Memory
	}
	receipt.outcome, receipt.detail, receipt.agent_access = .Dispatched, session, d.access
	phase := evs.Launch_Phase.Idle
	// Durable before the child exists, so a redelivery never starts it again.
	if result := ees_log_append(log, guard, receipt^); result != .Ok {
		return ees_unsettled(result, false)
	}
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
@(private = "file")
EES_ROW_NODES :: 12

@(private = "file")
ees_count_nodes :: proc(d: ^evs.Doc, at: int) -> int {
	count := 1
	// The reader bounds the depth of a document, and so of this walk.
	for child := d.nodes[at].first; child != 0; child = d.nodes[child].sibling {
		count += ees_count_nodes(d, child)
	}
	return count
}

// Whether a receipt holding this payload stays within the reader's node limit.
// The byte limit of the log does not say that: a line past the node limit is
// written and then refuses the whole log.
@(private = "file")
ees_payload_readable :: proc(d: ^evs.Doc, payload: int) -> bool {
	return ees_count_nodes(d, payload) <= evs.MAX_NODES - EES_ROW_NODES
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
	log: Ees_Log
	writer := run.mode == .Emit || !run.opts.read_only
	opened := ees_log_open(&log, run.config.root_fd, writer, guard)
	log.fault = run.fault
	defer ees_log_close(&log)
	if !opened {
		// The wait for the log lock also ends on a stop.
		if hookintake.stop_requested() {
			return items, suppressed, .Stopped
		}
		return items, suppressed, .Memory if guard.failures != 0 else .Log_Failed
	}
	// Room for every result, so that nothing is lost after an effect.
	if reserve(&items, matching) != nil || reserve(&log.receipts, len(log.receipts) + matching) != nil ||
	   reserve(&log.keys, len(log.keys) + matching) != nil {
		return items, suppressed, .Memory
	}
	readable := false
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
		// A recorded event answers above whatever its size. Every rule carries
		// the same payload, so it is measured once, before the first record or
		// effect. A read only server writes nothing and measures nothing.
		if !readable && (plan.append || plan.step == .Dispatch) {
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
		launched, ran := false, false
		if plan.step == .Dispatch {
			suppressed = false
			d := ees_dispatch(run, rule, events, envelope, &log, receipt, guard)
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
			if result := ees_log_append(&log, guard, receipt); result != .Ok {
				return items, suppressed, ees_unsettled(result, ran)
			}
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
