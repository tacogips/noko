#+build darwin
package main

// The clock of `noko events serve`: cron sources of events.json and the active
// routines of one routine store. odin/schedulefire decides when a schedule
// fires and applies its overlap rule; this file reads the clock and the store,
// takes the folder locks and hands one occurrence at a time to ees_process
// (docs/migration/noko-schedules.md).

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import sch "../../eventschedules"
import evs "../../eventsserve"
import hookintake "../../hookintake"
import oc "../../occurrence"
import routine "../../routine"
import routinestore "../../routine/store"
import sf "../../schedulefire"

foreign import ees_schedule_system "system:System"
foreign ees_schedule_system {
	@(private = "file", link_name = "flock")
	ees_schedule_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

EES_REFRESH :: 5 * time.Second
@(private = "file")
EES_LOCK_EXCLUSIVE_NOW :: i32(2 | 4) // LOCK_EX with LOCK_NB

Ees_Notice :: enum u8 {
	Events_Locked,
	Store_Locked,
	Store_Unreadable,
	Too_Many,
	Shadowed,
	Queue_Clamped,
}

Ees_Schedule :: struct {
	tag:     u32, // never zero and never reused
	source:  int, // index in config.sources, -1 for a routine
	routine: routinestore.Snapshot, // owned; empty for a cron source
	spec:    sf.Spec,
	state:   sf.State,
	fired:   u64, // occurrences settled with at least one new item
}

// A directory by identity, zero when a path names none.
Ees_Directory :: struct {
	device, inode: u64,
}

// lifetime: owned by ees_serve. rows and routine snapshots use context.allocator
// and are released by ees_schedules_close before the command arena ends.
Ees_Schedules :: struct {
	rows:                [dynamic]Ees_Schedule,
	topic_job:            Topic_Job_Slot,
	store:               string, // borrows argv, empty without --routine-store
	store_fd:            i32, // -1 when closed, open only while its lock is held
	bound:               Ees_Directory, // the routine rows were read from this store
	last_tag:            u32,
	cursor:              int,
	events_held:         bool, // this server fires the cron sources
	store_held:          bool, // this server fires the routines
	readable:            bool, // the last read of the routine store worked
	watched:             i64, // a new routine row starts no earlier than this
	lock_tried:          time.Tick,
	refreshed:           time.Tick,
	said:                bit_set[Ees_Notice], // each line is printed once until its cause ends
	// Only tests set these: a fixed clock.
	// lifetime: clock_user is owned by the test and outlives the schedules.
	clock:               proc(user: rawptr) -> i64,
	clock_user:          rawptr,
	// Only tests set these: it runs before and after the listing of the store.
	// lifetime: listing_user is owned by the test and outlives the schedules.
	listing:             proc(user: rawptr, after: bool),
	listing_user:        rawptr,
}

@(private = "file")
ees_now_second :: proc(s: ^Ees_Schedules) -> i64 {
	if s.clock != nil {
		return s.clock(s.clock_user)
	}
	return time.to_unix_nanoseconds(time.now()) / 1_000_000_000
}

@(private = "file")
ees_schedule_say :: proc(parts: ..string) {
	_ = ees_write(.Err, "noko: events serve: ")
	for part in parts {
		_ = ees_write(.Err, part)
	}
	_ = ees_write(.Err, "\n")
}

// Prints the line unless it was printed and its cause has not ended since.
@(private = "file")
ees_schedule_notice :: proc(s: ^Ees_Schedules, notice: Ees_Notice, parts: ..string) {
	if notice in s.said {
		return
	}
	s.said += {notice}
	ees_schedule_say(..parts)
}

// The two enums are ordered differently, so this never casts by number.
ees_overlap_policy :: proc "contextless" (overlap: sch.Overlap) -> oc.Policy {
	switch overlap {
	case .Skip:
		return .Skip
	case .Queue:
		return .Queue
	case .Cancel_Running:
		return .Cancel_Running
	case .Concurrent:
		return .Concurrent
	}
	return .Skip
}

@(private = "file")
ees_routine_policy :: proc "contextless" (policy: routine.Policy) -> oc.Policy {
	switch policy {
	case .None, .Skip:
		return .Skip
	case .Cancel_Running:
		return .Cancel_Running
	case .Queue:
		return .Queue
	case .Concurrent:
		return .Concurrent
	}
	return .Skip
}

// The minute steps of a routine as a six field schedule in UTC.
ees_routine_spec :: proc(s: ^Ees_Schedules, r: routine.Record) -> (spec: sf.Spec, ok: bool) {
	text: [32]u8
	schedule := sch.parse(fmt.bprintf(text[:], "0 */%d * * * *", r.step_minutes)) or_return
	clamped: bool
	spec, clamped = sf.spec_make(schedule, ees_routine_policy(r.policy), r.cap)
	if clamped {
		ees_schedule_notice(s, .Queue_Clamped, "a queue cap above 16 acts as 16")
	}
	return spec, true
}

// Nothing fires for a time before the routine became active.
ees_routine_start :: proc "contextless" (watched: i64, r: routine.Record) -> i64 {
	return max(watched, r.anchor_ms / 1000)
}

ees_next_tag :: proc(s: ^Ees_Schedules) -> u32 {
	s.last_tag += 1
	return s.last_tag
}

// One row for every cron source that fires and has a rule.
@(private = "file")
ees_cron_rows :: proc(s: ^Ees_Schedules, config: ^Ees_Config, now: i64) -> bool {
	for source, i in config.sources {
		if !source.fires {
			continue
		}
		ruled := false
		for rule in config.rules {
			ruled ||= rule.source == source.id
		}
		if !ruled {
			continue
		}
		spec, _ := sf.spec_make(source.schedule, ees_overlap_policy(source.overlap), 0)
		row := Ees_Schedule{tag = ees_next_tag(s), source = i, spec = spec}
		row.state = sf.init(&row.spec, now - 1)
		if _, err := append(&s.rows, row); err != nil {
			return false
		}
	}
	return true
}

// The source id ID-cron of a routine row, which events.json may also use.
@(private = "file")
ees_shadowed :: proc(config: ^Ees_Config, id: string) -> bool {
	for source in config.sources {
		if len(source.id) == len(id) + len("-cron") && strings.has_prefix(source.id, id) &&
		   strings.has_suffix(source.id, "-cron") {
			return true
		}
	}
	return false
}

// Index of the routine with this id in a page ordered by binary id, or -1.
@(private = "file")
ees_page_find :: proc(items: []routinestore.Snapshot, id: string) -> int {
	low, high := 0, len(items)
	for low < high {
		middle := low + (high - low) / 2
		if items[middle].record.id < id {
			low = middle + 1
		} else {
			high = middle
		}
	}
	return low if low < len(items) && items[low].record.id == id else -1
}

// The directory the routine store path names now. ok is false when that cannot
// be told.
@(private = "file")
ees_store_named :: proc(s: ^Ees_Schedules, allocator: mem.Allocator) -> (at: Ees_Directory, ok: bool) {
	name, err := strings.clone_to_cstring(s.store, allocator)
	if err != nil {
		return {}, false
	}
	st: posix.stat_t
	if posix.stat(name, &st) != .OK {
		return {}, posix.errno() == .ENOENT
	}
	return {u64(st.st_dev), u64(st.st_ino)}, true
}

// Removes every routine row. Cron rows stay. A running agent keeps its tag,
// which no later row gets. Cron rows are appended first and only once, so the
// routine rows are one suffix: it is released from the end and cut off, and no
// row moves.
@(private = "file")
ees_store_drop_rows :: proc(s: ^Ees_Schedules) {
	first := len(s.rows)
	for first > 0 && s.rows[first - 1].source < 0 {
		first -= 1
		routinestore.destroy(&s.rows[first].routine)
	}
	_ = resize(&s.rows, first) // shrinking does not allocate
	s.cursor = min(s.cursor, first)
}

// Gives up everything that belongs to a directory the path no longer names:
// the rows with their authority and the lock.
@(private = "file")
ees_store_forget :: proc(s: ^Ees_Schedules) {
	ees_store_drop_rows(s)
	if s.store_fd >= 0 {
		_ = posix.close(posix.FD(s.store_fd))
	}
	s.store_fd, s.store_held = -1, false
}

// Drops what may rest on another directory than the bound one. Nothing fires
// until a later read matches, and then from that second on.
@(private = "file")
ees_store_distrust :: proc(s: ^Ees_Schedules, now: i64) {
	ees_store_forget(s)
	s.readable, s.refreshed, s.watched = false, {}, now - 1
}

// Reads the active routines and brings the routine rows up to date. .None also
// covers a store that does not exist yet. On any other error no routine fires
// until a later read works.
@(private = "file")
ees_refresh :: proc(server: ^Ees_Server, now: i64, allocator: mem.Allocator) -> routine.Error {
	s := &server.schedules
	s.refreshed = time.tick_now()
	// Rows are matched by id and revision only within one directory.
	named, told := ees_store_named(s, allocator)
	if !told || named != s.bound {
		ees_store_forget(s)
		s.bound, s.watched = named, now - 1
	}
	if !told {
		s.readable = false
		ees_schedule_notice(s, .Store_Unreadable, "routine store refused: cannot identify the folder")
		return .Unsafe
	}
	when ODIN_TEST {
		if s.listing != nil { s.listing(s.listing_user, false) }
	}
	page, err := routinestore.list(s.store, ROUTINE_PRINCIPAL,
		{has_status = true, status = .Active, limit = routine.LIST_MAX})
	when ODIN_TEST {
		if s.listing != nil { s.listing(s.listing_user, true) }
	}
	if err != .None && err != .Missing_Store {
		s.readable = false
		ees_schedule_notice(s, .Store_Unreadable, "routine store refused: ", routine_error_name(err))
		return err
	}
	defer routinestore.destroy_page(&page)
	// The path may have named another folder while the listing ran and the bound
	// one again since, so the page says which folder it read. A missing store has
	// no page and no identity: its empty result only removes rows.
	listed := Ees_Directory{page.bound_device, page.bound_inode}
	after, still := ees_store_named(s, allocator)
	if !still || after != s.bound || (err == .None && listed != s.bound) {
		ees_store_distrust(s, now)
		return .None
	}
	if len(page.items) == routine.LIST_MAX {
		ees_schedule_notice(s, .Too_Many, "only the first 1000 routines fire")
	}
	// Before any change, so that a failure keeps the old rows.
	if reserve(&s.rows, len(s.rows) + len(page.items)) != nil {
		s.readable = false
		ees_schedule_notice(s, .Store_Unreadable, "out of memory reading the routine store")
		return .Out_Of_Memory
	}
	seen: [routine.LIST_MAX]bool
	// The rows that stay close up in order, each moved at most once.
	kept, before_cursor := 0, 0
	for i in 0 ..< len(s.rows) {
		row := &s.rows[i]
		if row.source < 0 {
			at := ees_page_find(page.items[:], row.routine.record.id)
			spec: sf.Spec
			usable := at >= 0
			changed := usable && page.items[at].record.revision != row.routine.record.revision
			if changed {
				spec, usable = ees_routine_spec(s, page.items[at].record)
			}
			if !usable {
				// Its running agent goes on.
				routinestore.destroy(&row.routine)
				if s.cursor > i {
					before_cursor += 1
				}
				continue
			}
			seen[at] = true
			if changed {
				last := row.state.last_checked
				// The two change owners. The page keeps the old snapshot of the same
				// id, so it stays ordered for the search, and frees it.
				row.routine, page.items[at] = page.items[at], row.routine
				row.spec = spec
				row.state = sf.init(&row.spec, ees_routine_start(last, row.routine.record))
			}
		}
		if kept != i {
			// The snapshot moves with the row. The old slot is cut off below.
			s.rows[kept] = row^
		}
		kept += 1
	}
	_ = resize(&s.rows, kept) // shrinking does not allocate
	s.cursor -= before_cursor
	shadowed := false
	for &item, at in page.items {
		if seen[at] || item.backing == nil {
			continue
		}
		if ees_shadowed(server.run.config, item.record.id) {
			shadowed = true
			ees_schedule_notice(s, .Shadowed, "a routine whose source id is in events.json does not fire")
			continue
		}
		spec, parsed := ees_routine_spec(s, item.record)
		if !parsed {
			continue
		}
		row := Ees_Schedule{tag = ees_next_tag(s), source = -1, routine = item, spec = spec}
		row.state = sf.init(&row.spec, ees_routine_start(s.watched, item.record))
		_, _ = append(&s.rows, row) // capacity was reserved above
		item = {}
	}
	if !shadowed {
		s.said -= {.Shadowed}
	}
	s.said -= {.Store_Unreadable}
	s.readable = true
	s.watched = now - 1
	return .None
}

@(private = "file")
ees_open_store :: proc(path: string, allocator: mem.Allocator) -> i32 {
	name, err := strings.clone_to_cstring(path, allocator)
	if err != nil {
		return -1
	}
	return i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
}

// Takes one folder lock without waiting. The kernel releases it when this
// process ends and children do not inherit the descriptor.
@(private = "file")
ees_lock :: proc(s: ^Ees_Schedules, fd: i32, notice: Ees_Notice) -> bool {
	if ees_schedule_flock(fd, EES_LOCK_EXCLUSIVE_NOW) == 0 {
		s.said -= {notice}
		return true
	}
	if posix.errno() == .EWOULDBLOCK {
		ees_schedule_notice(s, notice, "another server fires these schedules")
	} else {
		ees_schedule_notice(s, notice, "cannot lock the schedule folder")
	}
	return false
}

// Tries every lock this server lacks. A row whose lock is taken now starts
// from the current time, so nothing is caught up.
@(private = "file")
ees_locks :: proc(server: ^Ees_Server, now: i64, allocator: mem.Allocator) {
	s := &server.schedules
	s.lock_tried = time.tick_now()
	if server.run.opts.read_only {
		return
	}
	cron := false
	for row in s.rows {
		cron ||= row.source >= 0
	}
	if cron && !s.events_held && ees_lock(s, server.run.config.root_fd, .Events_Locked) {
		s.events_held = true
		for &row in s.rows {
			if row.source >= 0 {
				row.state = sf.init(&row.spec, now - 1)
			}
		}
	}
	if s.store == "" || s.store_held {
		return
	}
	// A folder that did not exist at the start may exist now.
	if s.store_fd < 0 {
		s.store_fd = ees_open_store(s.store, allocator)
	}
	if s.store_fd < 0 {
		return
	}
	// An unheld descriptor is never kept: the path may name another folder at the
	// next try.
	if !ees_lock(s, s.store_fd, .Store_Locked) {
		_ = posix.close(posix.FD(s.store_fd))
		s.store_fd = -1
		return
	}
	held: posix.stat_t
	if posix.fstat(posix.FD(s.store_fd), &held) != .OK {
		ees_store_forget(s)
		return
	}
	// Rows read before this lock may be of another directory. A fresh page is
	// bound to the held one before anything of it fires, from this second on.
	ees_store_drop_rows(s)
	s.bound = {u64(held.st_dev), u64(held.st_ino)}
	s.store_held = true
	s.watched = now - 1
	_ = ees_refresh(server, now, allocator)
}

// Builds the rows, reads the routine store and takes the locks, before the
// listener is bound. exit is zero to continue.
ees_schedules_open :: proc(server: ^Ees_Server) -> (reason: string, exit: int) {
	s := &server.schedules
	opts := server.run.opts
	s.rows = make([dynamic]Ees_Schedule, context.allocator)
	now := ees_now_second(s)
	s.watched = now - 1
	if opts.routine_store != "" && !ees_absolute(opts.routine_store) {
		return "--routine-store must be an absolute path", 2
	}
	if !ees_cron_rows(s, server.run.config, now) {
		return "out of memory", 1
	}
	scratch: [8192]u8 // at most five copies of a path of 1024 bytes
	arena: mem.Arena
	mem.arena_init(&arena, scratch[:])
	allocator := mem.arena_allocator(&arena)
	if opts.routine_store != "" {
		s.store = opts.routine_store
		// A refused start is explained here, not by the line of a serving read.
		s.said += {.Store_Unreadable}
		if err := ees_refresh(server, now, allocator); err != .None {
			_ = ees_write(.Err, "noko: error: events serve: routine store refused: ")
			_ = ees_write(.Err, routine_error_name(err))
			_ = ees_write(.Err, "\n")
			return "", 1
		}
	}
	ees_locks(server, now, allocator)
	if !topic_job_scheduler_open(server, now) {return "topic job scope refused", 1}
	return "", 0
}

// Releases the rows and the store lock. store_fd must be -1 or open.
ees_schedules_close :: proc(s: ^Ees_Schedules) {
	topic_job_scheduler_close(&s.topic_job)
	for &row in s.rows {
		routinestore.destroy(&row.routine)
	}
	delete(s.rows)
	if s.store_fd >= 0 {
		_ = posix.close(posix.FD(s.store_fd))
	}
	s^ = {}
	s.store_fd = -1
}

// The members of a routine payload, in the order a workflow is offered them.
ees_routine_payload :: proc(row: ^Ees_Schedule, second, fired_at: i64, out: ^evs.Writer) {
	r := row.routine.record
	member :: proc(out: ^evs.Writer, name, value: string) {
		evs.put(out, `,"`)
		evs.put(out, name)
		evs.put(out, `":`)
		evs.put_quoted(out, value)
	}
	scheduled, previous, fired: [20]u8
	work: oc.Work
	before, found, failure := oc.previous_occurrence(&row.spec.schedule, {}, {secs = second}, &work)
	offer := routine_offer(r.criteria, r.instruction)
	evs.put(out, `{"routineId":`)
	evs.put_quoted(out, r.id)
	member(out, "routineName", r.name)
	member(out, "task", r.task)
	if offer.criteria {
		member(out, "completionCriteria", r.criteria)
	}
	if offer.instruction {
		member(out, "instruction", r.instruction)
	}
	at := oc.format_second(second, scheduled[:])
	member(out, "scheduledAt", at)
	member(out, "scheduledLocalTime", at)
	// Every routine schedule has an earlier match.
	earlier := oc.format_second(before, previous[:]) if found && failure == .None else ""
	member(out, "previousScheduledAt", earlier)
	member(out, "previousScheduledLocalTime", earlier)
	member(out, "firedAt", oc.format_second(fired_at, fired[:]))
	member(out, "timezone", "UTC")
	evs.put(out, "}")
}

// The result of one hand-over, or ok false for a fault of this host.
@(private = "file")
ees_offer_event :: proc(
	server: ^Ees_Server,
	row: ^Ees_Schedule,
	second: i64,
	parent: mem.Allocator,
) -> (
	done: Ees_Done,
	fresh: bool,
	source_id, event_id: string,
	ok: bool,
) {
	// lifetime: the returned ids borrow parent; guard is used only in this call.
	guard: Ees_Guard
	allocator := ees_guard_init(&guard, parent)
	config := server.run.config
	rules := config.rules[:]
	payload := evs.writer(allocator)
	if row.source >= 0 {
		source_id = config.sources[row.source].id
		evs.put(&payload, "{}")
	} else {
		r := row.routine.record
		source_id = ees_join({r.id, "-cron"}, allocator)
		rule := make([]Ees_Rule, 1, allocator)
		if len(rule) != 1 || source_id == "" {
			return
		}
		rule[0] = {
			id = ees_join({r.id, "-binding"}, allocator),
			source = source_id,
			workflow = strings.clone(r.workflow, allocator),
			routine = true,
			authority = r.link.authority,
			sequence = r.link.sequence,
		}
		if rule[0].id == "" || rule[0].workflow == "" {
			return
		}
		rules = rule
		ees_routine_payload(row, second, ees_now_second(&server.schedules), &payload)
	}
	key: [32]u8
	text, keyed := oc.event_key(second, key[:])
	if !keyed {
		return
	}
	event_id = strings.clone(text, allocator)
	events, parsed := evs.parse(payload.bytes[:], allocator)
	if payload.failed || !parsed || event_id == "" {
		return
	}
	envelope := evs.Envelope{source_id = source_id, event_id = event_id, occurred_at = second, payload = 0}
	rendered := evs.writer(allocator)
	evs.render_envelope(&events, envelope, &rendered)
	if rendered.failed || evs.admit_envelope(envelope, source_id, len(rendered.bytes)) != .Ok {
		return
	}
	// Runs started while this is set belong to the schedule.
	server.run.agents.tag = row.tag
	items, _, result := ees_process(&server.run, rules, &events, envelope, string(rendered.bytes[:]), &guard)
	server.run.agents.tag = 0
	for item in items {
		fresh ||= !item.duplicate
	}
	return result, fresh, source_id, event_id, true
}

ees_hand_over :: proc(server: ^Ees_Server, at: int, second: i64, allocator: mem.Allocator) {
	// rows do not move until the next refresh.
	row := &server.schedules.rows[at]
	done, fresh, source_id, event_id, ok := ees_offer_event(server, row, second, allocator)
	now := ees_now_second(&server.schedules)
	if !ok {
		ees_schedule_say("a scheduled occurrence could not be built and was dropped")
		sf.settle(&row.state, &row.spec, now, false)
		return
	}
	switch done {
	case .Ok:
		sf.settle(&row.state, &row.spec, now, false)
		if fresh {
			row.fired += 1
			_ = evs.limit_step(&server.tracker)
		}
	case .Busy:
		sf.settle(&row.state, &row.spec, now, true)
	case .Contended:
	// Another writer held the log. The occurrence stays current without waiting
	// for a slot, and a later pass offers it again.
	case .Stopped:
	// No receipt was written and the loop ends.
	case .Log_Failed, .Memory, .Full, .Torn, .Torn_After_Run, .Cut_Unconfirmed, .Cut_Unconfirmed_After_Run,
	     .Uncertain, .Unrecorded, .Uncorrected, .Too_Large:
		// Settled once: no requeue, no fired count and no limit step. A manual
		// redelivery is a different matter, which the reason states.
		sf.settle(&row.state, &row.spec, now, false)
		reason, _ := ees_done_reason(done)
		ees_schedule_say(reason, "; the scheduler does not offer it again: ", source_id, " ", event_id)
	}
}

@(private = "file")
ees_row_ticks :: proc(server: ^Ees_Server, row: ^Ees_Schedule) -> bool {
	s := &server.schedules
	read_only := server.run.opts.read_only
	if row.source >= 0 {
		return s.events_held || read_only
	}
	return (s.store_held || read_only) && s.readable
}

// True when a routine row would now fire, or cancel a run that was not asked to
// stop yet. tick changes only the state it is given, so looking at a copy
// changes nothing.
@(private = "file")
ees_routine_due :: proc(server: ^Ees_Server, now: i64) -> bool {
	room := ees_agents_free(&server.run.agents) >= 0
	for &row in server.schedules.rows {
		if row.source >= 0 || !ees_row_ticks(server, &row) {
			continue
		}
		state := row.state
		act, _ := sf.tick(&state, &row.spec, now, ees_agents_tagged(&server.run.agents, row.tag), room)
		if act == .Fire || act == .Cancel && ees_agents_uncancelled(&server.run.agents, row.tag) {
			return true
		}
	}
	return false
}

// One pass of the clock, at most one hand-over. allocator is the request arena
// of the loop, which the caller has just freed.
ees_schedules_pass :: proc(server: ^Ees_Server, allocator: mem.Allocator) {
	s := &server.schedules
	if server.tracker.stopped || hookintake.stop_requested() || (len(s.rows) == 0 && s.store == "" && !s.topic_job.lock.held) {
		return
	}
	now := ees_now_second(s)
	if time.tick_since(s.lock_tried) >= EES_REFRESH {
		ees_locks(server, now, allocator)
	}
	if s.store != "" && (s.store_held || server.run.opts.read_only) &&
	   (time.tick_since(s.refreshed) >= EES_REFRESH || ees_routine_due(server, now)) {
		_ = ees_refresh(server, now, allocator)
	}
	count := len(s.rows) + (1 if s.topic_job.lock.held else 0)
	if count == 0 {
		return
	}
	start := s.cursor % count
	for step in 0 ..< count {
		at := (start + step) % count
		if at == len(s.rows) {
			if topic_job_scheduler_pass(server, now, allocator) {
				s.cursor = (at + 1) % count
				return
			}
			continue
		}
		row := &s.rows[at]
		if !ees_row_ticks(server, row) {
			continue
		}
		room := ees_agents_free(&server.run.agents) >= 0
		act, second := sf.tick(&row.state, &row.spec, now, ees_agents_tagged(&server.run.agents, row.tag), room)
		switch act {
		case .None:
		case .Cancel:
			ees_agents_cancel(&server.run.agents, row.tag)
		case .Fire:
			ees_hand_over(server, at, second, allocator)
			s.cursor = (at + 1) % count
			return
		}
	}
}

// Bypasses registry intake and hands exactly one pinned synthetic rule to the
// same receipt writer used for the ordinary schedules.
ees_offer_topic_job :: proc(server: ^Ees_Server, attempt: ^Topic_Job_Attempt,
                            event: ^Topic_Job_Event, allocator: mem.Allocator) -> (Ees_Done, bool) {
	run := &server.run
	guard: Ees_Guard
	_ = ees_guard_init(&guard, allocator)
	run.job_attempt = attempt
	run.agents.job_attempt = attempt
	run.agents.tag = attempt.slot.tag
	defer {
		run.job_attempt = nil
		run.agents.job_attempt = nil
		run.agents.tag = 0
	}
	items, _, done := ees_process(run, {event.rule}, &event.doc, event.envelope, event.raw, &guard)
	if done != .Ok {return done, false}
	if len(items) != 1 || !topic_job_receipt_matches(items[0].receipt, event) {return .Uncertain, false}
	return .Ok, !items[0].duplicate
}
