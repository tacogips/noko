package runstate

import fc "../flowcore"

MAX_REVISION :: 4096

Identity :: struct {
	run_id: u64,
	definition, policy: [32]u8,
}

Watch_Mode :: enum u8 {Off, Normal, Window}

// A monitored header is a separate activation mode sealed in the header bytes.
// Stall handling then belongs to the recovery watchdog and Replace_Reserve is
// admitted. Legacy headers leave it clear and keep the Stalled freeze.
Header :: struct {
	identity: Identity,
	limit: u32,
	start_ms, deadline_ms, stall_ms: u64,
	monitored: bool,
	watch: Watch_Mode,
	// The explicit one-repair opt-in of a monitored run. It admits Prompt_Reject
	// and Prompt_Retry and refuses Replace_Reserve.
	prompt_retry: bool,
	// A run whose plan has a versioned step kind: command, sleep or data (journal
	// header version 4; see flowcore.plan_versioned), or a dynamic fan-out (header
	// version 5). The name is kept so that sibling slices do not conflict. It
	// never combines with the monitored, prompt repair or stall modes.
	commands: bool,
	// The plan fans out over items of a step result (journal header version 5,
	// dynamic.odin). Only together with commands.
	dynamic_items: bool,
}

// Replacement attempts a monitored run may add beyond one attempt per ticket.
MAX_REPLACEMENTS :: 32

Key :: struct {
	identity: Identity,
	ticket: fc.Ticket,
	attempt: u64,
}

// Rejected is a joined, parked attempt with no launch right and no open effect.
Active_Phase :: enum u8 {Reserved, Dispatched, Rejected}

Active :: struct {
	key: Key,
	phase: Active_Phase,
	reservation_revision, dispatch_revision, last_progress_ms: u64,
	lost: bool, // a live Loss event was committed for this open dispatch
	// The prior dispatch of a watch-window worker whose cursor slot remains
	// started across replacement. Only a reserved replacement carries this.
	retained_dispatch_revision: u64,
}

Sample :: struct {
	now_ms: u64,
	cancel: bool,
}

Priority :: enum u8 {Proceed, Cancelled, Timeout, Stalled, Ambiguous}

Guard_Result :: struct {
	priority: Priority,
	decisive: Key, // present only on Stalled
}

header_valid :: proc "contextless" (h: Header) -> bool {
	return h.identity.run_id != 0 && h.identity.definition != [32]u8{} &&
	       h.identity.policy != [32]u8{} && h.limit > 0 && h.limit <= fc.MAX_BUDGET &&
	       h.deadline_ms > 0 && h.deadline_ms <= fc.MAX_DEADLINE_MS &&
	       h.stall_ms <= fc.MAX_DEADLINE_MS && (!h.monitored || h.stall_ms != 0) &&
	       (!h.prompt_retry || h.monitored) &&
	       (h.watch == .Off || (h.watch == .Normal || h.watch == .Window) && h.monitored &&
	        !h.prompt_retry && h.stall_ms < h.deadline_ms) &&
	       (!h.commands || !h.monitored && !h.prompt_retry && h.stall_ms == 0) &&
	       (!h.dynamic_items || h.commands)
}

// Shape checks alone confer no authority. The scheduler and the committed
// reservation must independently agree with the worker's complete key.
worker_slot :: proc "contextless" (
	h: Header, scheduler: ^fc.Sched, entries: []Active, key: Key, phase: Active_Phase,
) -> (index: int, ok: bool) {
	bound := u32(fc.WINDOW_MAX_ITEMS) if h.watch == .Window else item_limit(h)
	return worker_slot_with_bound(h, scheduler, entries, key, phase, bound)
}

@(private)
worker_slot_with_bound :: proc "contextless" (
	h: Header, scheduler: ^fc.Sched, entries: []Active, key: Key, phase: Active_Phase, bound: u32,
) -> (index: int, ok: bool) {
	t := key.ticket
	if scheduler == nil || !scheduler.admitted || scheduler.phase != .Running ||
	   scheduler.run_id != h.identity.run_id || scheduler.limit != h.limit ||
	   scheduler.live_n > fc.MAX_CONCURRENCY || len(entries) != int(scheduler.live_n) ||
	   key.identity != h.identity || t.run_id != h.identity.run_id || key.attempt == 0 ||
	   t.serial == 0 || t.serial > h.limit || t.serial > scheduler.used ||
	   t.step >= fc.MAX_STEPS || t.wave >= t.serial || t.item >= bound ||
	   (t.wave == 0 && t.item != 0) || !fc.sched_is_live(scheduler, t) {
		return 0, false
	}
	for entry, i in entries {
		if entry.key == key && entry.phase == phase {return i, true}
	}
	return 0, false
}

// Runstate.decidePriority. Call after identity, revision, terminal, command
// and worker checks. Fold explicit Stop(Cancel) into sample.cancel. Only a
// recovery with no dispatched work can proceed to replace reservations.
decide_priority :: proc "contextless" (
	h: Header, last_ms: u64, entries: []Active, sample: Sample, clock_lost, recovering: bool,
) -> Guard_Result {
	if sample.cancel {return {priority = .Cancelled}}
	now := sample.now_ms
	_, remaining := fc.remaining_ms(h.start_ms, now, h.deadline_ms)
	if clock_lost || now < last_ms || !remaining {return {priority = .Timeout}}

	result: Guard_Result
	for entry in entries {
		if entry.phase != .Dispatched {continue}
		if recovering && result.priority == .Proceed {result.priority = .Ambiguous}
		if h.stall_ms == 0 || h.monitored || now < entry.last_progress_ms ||
		   now - entry.last_progress_ms < h.stall_ms {continue}
		if result.priority != .Stalled || entry.key.ticket.serial < result.decisive.ticket.serial {
			result = {priority = .Stalled, decisive = entry.key}
		}
	}
	return result
}

// Caller supplies a valid running head. Allocate a whole recovery wave in
// serial order. Never expose a partially fenced wave to a losing coordinator.
replacement_wave :: proc "contextless" (
	entries: []Active, revision, highest_attempt: u64,
) -> (next: [fc.MAX_CONCURRENCY]Active, high: u64, ok: bool) {
	if revision == 0 || revision >= MAX_REVISION-1 || highest_attempt > 2*(revision-1) ||
	   len(entries) == 0 || len(entries) > fc.MAX_CONCURRENCY {
		return {}, highest_attempt, false
	}
	for entry, i in entries {
		if entry.phase != .Reserved || entry.key.attempt == 0 ||
		   entry.key.attempt > highest_attempt || entry.key.ticket.serial == 0 ||
		   entry.dispatch_revision != 0 || entry.last_progress_ms != 0 {
			return {}, highest_attempt, false
		}
		next[i] = entry
	}
	if len(entries) == 2 {
		if next[0].key.ticket.serial == next[1].key.ticket.serial ||
		   next[0].key.attempt == next[1].key.attempt {return {}, highest_attempt, false}
		if next[0].key.ticket.serial > next[1].key.ticket.serial {
			next[0], next[1] = next[1], next[0]
		}
	}
	high = highest_attempt
	for &entry in next[:len(entries)] {
		high += 1
		entry.key.attempt = high
		entry.reservation_revision = revision + 1
	}
	return next, high, true
}
