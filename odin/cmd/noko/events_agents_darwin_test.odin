#+build darwin
#+test
package main

// Grant refusals, slot bounds, the receipt log and the lock wait of events that
// start agent workflows.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import evs "../../eventsserve"
import runhome "../../runhome"
import hookintake "../../hookintake"
import oc "../../occurrence"
import sch "../../eventschedules"
import sf "../../schedulefire"

@(test)
agent_grant_refusals_open_nothing :: proc(t: ^testing.T) {
	// Refused while parsing argv, before any storage or socket access.
	testing.expect_value(t, events_emit_serve_main({"serve", "--claude", "/bin/claude"}), 2)
	testing.expect_value(t, events_emit_serve_main({"serve", "--authorize-launch", "--claude", "/bin/claude"}), 2)
	testing.expect_value(t, events_emit_serve_main({
		"emit", "hook", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h",
		"--max-agent-sandbox", "full",
	}), 2)
}

@(test)
agent_slots_are_bounded :: proc(t: ^testing.T) {
	agents: Ees_Agents
	testing.expect_value(t, ees_agents_free(&agents), 0)
	testing.expect_value(t, ees_agents_active(&agents), 0)
	for i in 0 ..< len(agents.slots) {
		agents.slots[i] = {pid = i32(100 + i), run_id = u64(i + 1)}
	}
	testing.expect_value(t, len(agents.slots), 4)
	testing.expect_value(t, ees_agents_free(&agents), -1)
	testing.expect_value(t, ees_agents_active(&agents), 4)
	agents.slots[2] = {}
	testing.expect_value(t, ees_agents_free(&agents), 2)
	testing.expect_value(t, ees_agents_active(&agents), 3)

	full_log_keeps_room_for_the_correction(t)
	failed_correction_keeps_the_dispatch(t)
}

// The dispatch and its correction fit before an agent is started.
@(private = "file")
full_log_keeps_room_for_the_correction :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	box.faults = {dispatch = true, launch = true}
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Ok)
	testing.expect_value(t, box.faults.spawned, 1)
	lines := ees_box_log(&box)
	testing.expect_value(t, strings.count(lines, "\n"), 2)
	// The session of this run is one digit and room is asked for the longest.
	room := len(lines) + runhome.MAX_NAME - 1

	ees_box_write(t, &box, EES_MAX_LOG - room + 1, "")
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Full)
	testing.expect_value(t, box.faults.spawned, 1)
	testing.expect_value(t, ees_box_size(&box), EES_MAX_LOG - room + 1)

	ees_box_write(t, &box, EES_MAX_LOG - room, "")
	shot := ees_box_emit(&box, "e2")
	testing.expect_value(t, shot.done, Ees_Done.Ok)
	testing.expect_value(t, shot.outcome[0], evs.Outcome.Failed)
	testing.expect_value(t, box.faults.spawned, 2)
	testing.expect(t, ees_box_size(&box) <= EES_MAX_LOG)
	repeat := ees_box_emit(&box, "e2")
	testing.expect(t, repeat.done == .Ok && repeat.duplicate[0])
	testing.expect_value(t, repeat.outcome[0], evs.Outcome.Failed)
	testing.expect_value(t, box.faults.spawned, 2)
}

@(private = "file")
failed_correction_keeps_the_dispatch :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) {
		return
	}
	defer ees_box_close(&box)
	// The second append is the correction.
	box.faults = {dispatch = true, launch = true, fail_append = 2, short = 10, error = .ENOSPC}
	testing.expect_value(t, ees_box_emit(&box, "e1").done, Ees_Done.Uncorrected)
	testing.expect_value(t, strings.count(ees_box_log(&box), "\n"), 1)
	repeat := ees_box_emit(&box, "e1")
	testing.expect(t, repeat.done == .Ok && repeat.duplicate[0])
	testing.expect_value(t, repeat.outcome[0], evs.Outcome.Dispatched)
	testing.expect_value(t, box.faults.spawned, 1)

	// A dispatch that is not confirmed durable starts no agent.
	box.faults = {dispatch = true, launch = true, fail_append = 1, sync = true}
	testing.expect_value(t, ees_box_emit(&box, "e2").done, Ees_Done.Uncertain)
	testing.expect(t, box.faults.failed_syncs == 1 && box.faults.write_errors == 0 && box.faults.cuts == 0)
	testing.expect_value(t, box.faults.spawned, 0)
	testing.expect_value(t, strings.count(ees_box_log(&box), "\n"), 2)
	box.faults = {dispatch = true, launch = true}
	again := ees_box_emit(&box, "e2")
	testing.expect(t, again.done == .Ok && again.duplicate[0])
	testing.expect_value(t, box.faults.spawned, 0)

	// The correction is cut but the cut is not synced. The dispatch stays whole.
	box.faults = {dispatch = true, launch = true, fail_append = 2, short = 10, error = .ENOSPC, sync = true}
	testing.expect_value(t, ees_box_emit(&box, "e3").done, Ees_Done.Cut_Unconfirmed)
	testing.expect(t, box.faults.short_writes == 1 && box.faults.write_errors == 1)
	testing.expect(t, box.faults.cuts == 1 && box.faults.failed_syncs == 1)
	testing.expect_value(t, box.faults.spawned, 1)
	testing.expect_value(t, strings.count(ees_box_log(&box), "\n"), 3)
	testing.expect(t, strings.has_suffix(ees_box_log(&box), "\n"))
	box.faults = {dispatch = true, launch = true}
	third := ees_box_emit(&box, "e3")
	testing.expect(t, third.done == .Ok && third.duplicate[0])
	testing.expect_value(t, third.outcome[0], evs.Outcome.Dispatched)
	testing.expect_value(t, box.faults.spawned, 0)
}

// Refuses one allocation or growth, counted from one, and with sticky every
// later one. Zero refuses none. The first refused request is kept.
Ees_Refusing :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
	sticky:         bool,
	refused:        bool,
	size, old_size: int,
}

ees_refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Ees_Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.calls += 1
		if r.calls == r.fail_at || (r.sticky && r.refused) {
			if !r.refused {
				r.refused, r.size, r.old_size = true, size, old_size
			}
			return nil, .Out_Of_Memory
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// lifetime: r outlives every value allocated through it.
ees_refusing_allocator :: proc(r: ^Ees_Refusing) -> mem.Allocator {
	return {ees_refusing_proc, r}
}

// The document of an event without a payload, from context.temp_allocator, so
// that no counted allocator sees it.
ees_empty_document :: proc() -> (doc: evs.Doc) {
	text := `{}`
	parsed: bool
	doc, parsed = evs.parse(transmute([]u8)text, context.temp_allocator)
	assert(parsed)
	return
}

@(private = "file")
EES_TEST_ENVELOPE :: `{"event_id":"a","occurred_at":1,"payload":{},"source_id":"s"}`

@(private = "file")
EES_TEST_LOG :: `{"envelope":` + EES_TEST_ENVELOPE + `,"event_id":"a","outcome":{"kind":"dispatched","session_id":"1"},"receipt_id":"evt-a","rule_id":"r"}
{"envelope":` + EES_TEST_ENVELOPE + `,"event_id":"a","outcome":{"kind":"dispatched","session_id":"2"},"receipt_id":"evt-b","rule_id":"q"}
{"envelope":` + EES_TEST_ENVELOPE + `,"event_id":"a","outcome":{"kind":"failed","reason":"agent run was not recorded"},"receipt_id":"evt-a","rule_id":"r"}`

// A private folder below TMPDIR with the receipt log in it. It is left behind.
@(private = "file")
Ees_Folder :: struct {
	path: [1024]u8,
	fd:   i32,
}

@(private = "file")
ees_folder :: proc(t: ^testing.T, f: ^Ees_Folder) -> bool {
	base := os.get_env("TMPDIR", context.temp_allocator)
	text := fmt.bprintf(f.path[:len(f.path) - 1], "%s/events-test.XXXXXXXX", strings.trim_suffix(base if base != "" else "/tmp", "/"))
	f.fd = -1
	if posix.mkdtemp(raw_data(f.path[:len(text) + 1])) == nil {
		testing.expect(t, false, "cannot create a folder")
		return false
	}
	f.fd = i32(posix.open(cstring(raw_data(f.path[:])), {.DIRECTORY, .CLOEXEC}, {}))
	return testing.expect(t, f.fd >= 0)
}

@(private = "file")
ees_put_log :: proc(t: ^testing.T, f: ^Ees_Folder, text: string) {
	fd := posix.openat(posix.FD(f.fd), "receipts.jsonl", {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {
		return
	}
	defer posix.close(fd)
	testing.expect_value(t, int(posix.write(fd, raw_data(text), c.size_t(len(text)))), len(text))
}

// Newlines are empty lines, which a reader skips: a log of exactly size bytes.
@(private = "file")
ees_put_blank_log :: proc(t: ^testing.T, f: ^Ees_Folder, size: int) {
	fd := posix.openat(posix.FD(f.fd), "receipts.jsonl", {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {
		return
	}
	defer posix.close(fd)
	block := make([]u8, 1 << 20)
	defer delete(block)
	for &b in block {b = '\n'}
	for left := size; left > 0; {
		n := posix.write(fd, raw_data(block), c.size_t(min(left, len(block))))
		if !testing.expect(t, n > 0) {
			return
		}
		left -= int(n)
	}
}

@(private = "file")
ees_log_size :: proc(t: ^testing.T, f: ^Ees_Folder) -> int {
	st: posix.stat_t
	testing.expect(t, posix.fstatat(posix.FD(f.fd), "receipts.jsonl", &st, {}) == .OK)
	return int(st.st_size)
}

// One event of the source against rules r and fresh, recorded without any
// workflow: a manual emit in read only mode appends a skipped receipt.
// lifetime: the caller supplies stable guard storage and keeps the parent
// allocator chain, arena and borrowed text live through the last use of items.
@(private = "file")
ees_offer_recorded :: proc(f: ^Ees_Folder, mode: evs.Mode, allocator: mem.Allocator, guard: ^Ees_Guard) -> (items: [dynamic]Ees_Item, done: Ees_Done) {
	config := Ees_Config{root_fd = f.fd}
	run := Ees_Run{config = &config, opts = {read_only = mode == .Emit}, mode = mode}
	rules := []Ees_Rule{{id = "r", source = "s"}, {id = "fresh", source = "s"}}
	envelope := evs.Envelope{source_id = "s", event_id = "a", occurred_at = 1}
	events := ees_empty_document()
	_ = ees_guard_init(guard, allocator)
	items, _, done = ees_process(&run, rules, &events, envelope, EES_TEST_ENVELOPE, guard)
	return
}

@(test)
events_log_refuses_every_lost_copy_before_it_writes :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	f: Ees_Folder
	if !ees_folder(t, &f) {return}
	defer posix.close(posix.FD(f.fd))
	// With and without the final line feed.
	for text in ([2]string{EES_TEST_LOG, EES_TEST_LOG + "\n"}) {
		for fail_at := 1; ; fail_at += 1 {
			ees_put_log(t, &f, text)
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
			defer virtual.arena_destroy(&arena)
			r := Ees_Refusing{backing = virtual.arena_allocator(&arena), fail_at = fail_at}
			offer_guard: Ees_Guard
			items, done := ees_offer_recorded(&f, .Emit, mem.Allocator{ees_refusing_proc, &r}, &offer_guard)
			if !r.refused {
				testing.expect_value(t, done, Ees_Done.Ok)
				if testing.expect_value(t, len(items), 2) {
					testing.expect(t, items[0].duplicate && !items[1].duplicate)
					testing.expect_value(t, items[0].receipt.detail, "agent run was not recorded")
				}
				testing.expect(t, ees_log_size(t, &f) > len(text))
				break
			}
			testing.expectf(t, done == .Memory, "allocation %d: %v", fail_at, done)
			testing.expectf(t, ees_log_size(t, &f) == len(text), "allocation %d wrote", fail_at)
			if fail_at > 1000 {testing.fail_now(t, "the log never opened")}
		}
	}
}

@(test)
events_log_never_grows_past_what_is_read_again :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	f: Ees_Folder
	if !ees_folder(t, &f) {return}
	defer posix.close(posix.FD(f.fd))
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	guard: Ees_Guard
	allocator := ees_guard_init(&guard, virtual.arena_allocator(&arena))

	// The record of rule r for the offered event.
	r := evs.Receipt{receipt_id = "evt-1", event_id = "a", rule_id = "r", source_id = "s", envelope = EES_TEST_ENVELOPE, detail = "read-only", outcome = .Skipped}
	line := evs.writer(allocator)
	evs.render_receipt(&line, r)
	length := len(line.bytes) + 1
	// An exact fit reopens.
	ees_put_blank_log(t, &f, evs.MAX_LOG_BYTES - length)
	log: Ees_Log
	testing.expect_value(t, ees_log_open(&log, f.fd, true, .Emit, nil, &guard), Ees_Done.Ok)
	testing.expect_value(t, ees_log_append(&log, &guard, r), Ees_Append.Ok)
	testing.expect_value(t, ees_log_append(&log, &guard, r), Ees_Append.Full)
	ees_log_close(&log)
	testing.expect_value(t, ees_log_size(t, &f), evs.MAX_LOG_BYTES)
	reopened: Ees_Log
	testing.expect_value(t, ees_log_open(&reopened, f.fd, true, .Emit, nil, &guard), Ees_Done.Ok)
	testing.expect_value(t, len(reopened.receipts), 1)
	ees_log_close(&reopened)
	// The duplicate is still answered when the log is full; the other rule has
	// no room and writes nothing.
	offer_guard: Ees_Guard
	items, done := ees_offer_recorded(&f, .Emit, allocator, &offer_guard)
	testing.expect(t, items.allocator.data == &offer_guard)
	testing.expect_value(t, done, Ees_Done.Full)
	if testing.expect_value(t, len(items), 1) {
		testing.expect(t, items[0].duplicate)
	}
	testing.expect_value(t, ees_log_size(t, &f), evs.MAX_LOG_BYTES)

	// One byte over, and a missing final line feed that needs one more.
	for short in ([2]int{length - 1, length}) {
		// Each open reads the whole log again.
		free_all(allocator)
		line = {}
		ees_put_blank_log(t, &f, evs.MAX_LOG_BYTES - short)
		tight: Ees_Log
		testing.expect_value(t, ees_log_open(&tight, f.fd, true, .Emit, nil, &guard), Ees_Done.Ok)
		tight.needs_lf = short == length
		testing.expect_value(t, ees_log_append(&tight, &guard, r), Ees_Append.Full)
		testing.expect_value(t, ees_log_room(&tight, &guard, r, r), Ees_Done.Full)
		ees_log_close(&tight)
		testing.expect_value(t, ees_log_size(t, &f), evs.MAX_LOG_BYTES - short)
	}

	// No slot and no run number without room for the line and its correction.
	free_all(allocator)
	ees_put_blank_log(t, &f, evs.MAX_LOG_BYTES - length)
	full: Ees_Log
	testing.expect_value(t, ees_log_open(&full, f.fd, true, .Emit, nil, &guard), Ees_Done.Ok)
	defer ees_log_close(&full)
	run: Ees_Run
	run.agents.home = "/nonexistent-events-home"
	receipt := r
	testing.expect_value(t, ees_launch(&run, &full, &receipt, {launch = true, access = .Read_Only}, &guard), Ees_Done.Full)
	testing.expect_value(t, ees_agents_active(&run.agents), 0)
	testing.expect_value(t, ees_log_size(t, &f), evs.MAX_LOG_BYTES - length)
}

// A history of one event that no offered rule matches, without the last line feed.
@(private = "file")
EES_UNRELATED :: `{"envelope":` + EES_TEST_ENVELOPE + `,"event_id":"z","outcome":{"kind":"skipped","reason":"read-only"},"receipt_id":"evt-z","rule_id":"z"}`

// The bytes of a file of the folder, empty when there is none.
@(private = "file")
ees_read :: proc(t: ^testing.T, f: ^Ees_Folder, name: cstring) -> string {
	fd := posix.openat(posix.FD(f.fd), name, {.CLOEXEC})
	if fd < 0 {
		return ""
	}
	defer posix.close(fd)
	out := make([dynamic]u8, context.temp_allocator)
	block: [4096]u8
	for {
		n := posix.read(fd, raw_data(block[:]), len(block))
		if n <= 0 {
			testing.expect_value(t, int(n), 0)
			return string(out[:])
		}
		append(&out, ..block[:int(n)])
	}
}

// The children that really started: each one adds a line.
@(private = "file")
ees_starts :: proc(t: ^testing.T, f: ^Ees_Folder) -> int {
	return strings.count(ees_read(t, f, "starts"), "\n")
}

@(private = "file")
ees_path :: proc(f: ^Ees_Folder) -> string {
	return string(cstring(raw_data(f.path[:])))
}

// A child that notes its start and what the log held by then, and ends without
// recording a run.
@(private = "file")
ees_child_script :: proc(t: ^testing.T, f: ^Ees_Folder, a: ^Ees_Agents) -> bool {
	folder := ees_path(f)
	text := fmt.tprintf("#!/bin/sh\necho start >> '%s/starts'\n/bin/cp '%s/receipts.jsonl' '%s/seen'\n", folder, folder, folder)
	fd := posix.openat(posix.FD(f.fd), "child", {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, transmute(posix.mode_t)u16(0o700))
	if !testing.expect(t, fd >= 0) {
		return false
	}
	defer posix.close(fd)
	name := fmt.bprintf(a.executable[:len(a.executable) - 1], "%s/child", folder)
	a.executable[len(name)] = 0
	return testing.expect_value(t, int(posix.write(fd, raw_data(text), c.size_t(len(text)))), len(text))
}

@(private = "file")
ees_test_inputs := [1]evs.Pair{{"text", "a\nb"}}

// The dispatch of a rule whose workflow has an agent.
@(private = "file")
ees_agent_stand_in :: proc(_: rawptr, _: Ees_Rule) -> Ees_Dispatch {
	return {
		launch = true,
		access = .Read_Only,
		request = {snapshot = "s", claude = "/c", workdir = "/w", home = "/h", model = "m", max_steps = 1, deadline_ms = 1, inputs = ees_test_inputs[:]},
	}
}

// A run whose rules start an agent, with the folder as its home.
// lifetime: config and f outlive run.
@(private = "file")
ees_agent_run :: proc(run: ^Ees_Run, config: ^Ees_Config, f: ^Ees_Folder) {
	config^ = {root_fd = f.fd}
	run^ = {config = config, mode = .Emit, stand_in = ees_agent_stand_in}
	run.agents.home = ees_path(f)
}

// lifetime: the caller supplies stable guard storage and keeps the parent
// allocator chain, arena and borrowed text live through the last use of items.
@(private = "file")
ees_offer_agent :: proc(run: ^Ees_Run, event: string, rule: string, envelope: string, allocator: mem.Allocator, guard: ^Ees_Guard) -> (items: [dynamic]Ees_Item, done: Ees_Done) {
	rules := []Ees_Rule{{id = rule, source = "s"}}
	offered := evs.Envelope{source_id = "s", event_id = event, occurred_at = 1}
	events := ees_empty_document()
	_ = ees_guard_init(guard, allocator)
	items, _, done = ees_process(run, rules, &events, offered, envelope, guard)
	return
}

@(private = "file")
Ees_Stop_At :: struct {
	point: Ees_Launch_Point,
	hits:  int,
}

@(private = "file")
ees_stop_at :: proc(user: rawptr, point: Ees_Launch_Point) {
	stop := (^Ees_Stop_At)(user)
	if point == stop.point {
		stop.hits += 1
		hookintake.stop_request()
	}
}

@(test)
events_stop_before_the_first_write_publishes_nothing :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	defer hookintake.stop_clear()
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	// A stop after the run number and one after the line is encoded, for a
	// dispatch and for a refused run folder.
	for point in ([2]Ees_Launch_Point{.Reserved, .Prepared}) {
		for launches in ([2]bool{true, false}) {
			free_all(allocator)
			f: Ees_Folder
			if !ees_folder(t, &f) {return}
			defer posix.close(posix.FD(f.fd))
			ees_put_log(t, &f, EES_UNRELATED)
			run: Ees_Run
			config: Ees_Config
			ees_agent_run(&run, &config, &f)
			if !ees_child_script(t, &f, &run.agents) {return}
			if !launches {
				run.agents.home = "/nonexistent-events-home"
			}
			stop := Ees_Stop_At{point = point}
			run.agents.launch_hook, run.agents.hook_user = ees_stop_at, &stop
			stopped_guard: Ees_Guard
			items, done := ees_offer_agent(&run, "a", "r", EES_TEST_ENVELOPE, allocator, &stopped_guard)
			testing.expect(t, items.allocator.data == &stopped_guard)
			testing.expect_value(t, stop.hits, 1)
			testing.expect_value(t, done, Ees_Done.Stopped)
			testing.expect_value(t, len(items), 0)
			testing.expect_value(t, ees_read(t, &f, "receipts.jsonl"), EES_UNRELATED)
			testing.expect_value(t, ees_agents_active(&run.agents), 0)
			testing.expect_value(t, ees_starts(t, &f), 0)

			// The same event again, with a usable home.
			hookintake.stop_clear()
			run.agents.launch_hook = nil
			run.agents.home = ees_path(&f)
			retry_guard: Ees_Guard
			items, done = ees_offer_agent(&run, "a", "r", EES_TEST_ENVELOPE, allocator, &retry_guard)
			testing.expect(t, items.allocator.data == &retry_guard)
			testing.expect_value(t, done, Ees_Done.Ok)
			testing.expect(t, len(items) == 1 && !items[0].duplicate)
			ees_agents_finish(&run.agents, false)
			testing.expect_value(t, ees_starts(t, &f), 1)
			recorded := ees_read(t, &f, "receipts.jsonl")
			duplicate_guard: Ees_Guard
			items, done = ees_offer_agent(&run, "a", "r", EES_TEST_ENVELOPE, allocator, &duplicate_guard)
			testing.expect_value(t, done, Ees_Done.Ok)
			testing.expect(t, len(items) == 1 && items[0].duplicate)
			testing.expect_value(t, ees_read(t, &f, "receipts.jsonl"), recorded)
			testing.expect_value(t, ees_starts(t, &f), 1)
		}
	}

	// Once the line is written, a stop changes nothing about finishing it: the
	// child that recorded no run is corrected.
	free_all(allocator)
	f: Ees_Folder
	if !ees_folder(t, &f) {return}
	defer posix.close(posix.FD(f.fd))
	ees_put_log(t, &f, "")
	run: Ees_Run
	config: Ees_Config
	ees_agent_run(&run, &config, &f)
	if !ees_child_script(t, &f, &run.agents) {return}
	stop := Ees_Stop_At{point = .Published}
	run.agents.launch_hook, run.agents.hook_user = ees_stop_at, &stop
	published_guard: Ees_Guard
	items, done := ees_offer_agent(&run, "a", "r", EES_TEST_ENVELOPE, allocator, &published_guard)
	ees_agents_finish(&run.agents, false)
	testing.expect_value(t, stop.hits, 1)
	testing.expect_value(t, done, Ees_Done.Ok)
	testing.expect(t, len(items) == 1 && items[0].receipt.outcome == .Failed)
	log := ees_read(t, &f, "receipts.jsonl")
	testing.expect_value(t, strings.count(log, "\n"), 2)
	testing.expect_value(t, strings.count(log, `"kind":"dispatched"`), 1)
	testing.expect_value(t, strings.count(log, `"kind":"failed"`), 1)
}

// An envelope whose payload has size bytes of text.
@(private = "file")
ees_padded_envelope :: proc(size: int, allocator: mem.Allocator) -> string {
	pad := strings.repeat("x", size, allocator)
	return strings.concatenate({`{"event_id":"a","occurred_at":1,"payload":{"p":"`, pad, `"},"source_id":"s"}`}, allocator)
}

// An event id that needs every kind of escape.
@(private = "file")
EES_ESCAPED_ID :: "a\"\\\n\x01"

// An envelope and a rule id with which the larger record of a launch fills the
// line buffer exactly, so that the reserve of the two line feeds has to grow it.
// capacity is that of the full buffer. The records are those that the host asks
// room for: the longest run number and the correction.
@(private = "file")
ees_full_line :: proc(allocator: mem.Allocator) -> (envelope, rule: string, capacity: int, found: bool) {
	rules := strings.repeat("r", 1024, allocator)
	longest := strings.repeat("9", runhome.MAX_NAME, allocator)
	for size in 0 ..< 256 {
		envelope = ees_padded_envelope(size, allocator)
		for length in 1 ..= len(rules) {
			rule = rules[:length]
			id := evs.receipt_id("s", EES_ESCAPED_ID, rule)
			r := evs.Receipt{receipt_id = string(id[:]), event_id = EES_ESCAPED_ID, rule_id = rule, source_id = "s", envelope = envelope, outcome = .Dispatched, detail = longest, agent_access = .Read_Only}
			line := evs.writer(context.allocator)
			defer delete(line.bytes)
			evs.render_receipt(&line, r)
			largest := len(line.bytes)
			clear(&line.bytes)
			r.outcome, r.detail, r.agent_access = .Failed, "agent run was not recorded", .None
			evs.render_receipt(&line, r)
			largest = max(largest, len(line.bytes))
			if largest == cap(line.bytes) {
				return envelope, rule, largest, true
			}
		}
	}
	return
}

@(test)
events_dispatch_is_recorded_whole_before_its_one_start :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	kept: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&kept) == nil) {return}
	defer virtual.arena_destroy(&kept)
	full_envelope, full_rule, full_capacity, found := ees_full_line(virtual.arena_allocator(&kept))
	if !testing.expect(t, found, "no line fills its buffer") {return}

	Case :: struct {
		history, envelope, rule: string,
		sticky:                  bool,
	}
	cases := [?]Case{
		{"", EES_TEST_ENVELOPE, "r", false},
		{"", EES_TEST_ENVELOPE, "r", true},
		{EES_UNRELATED, full_envelope, full_rule, false},
		{EES_UNRELATED, full_envelope, full_rule, true},
	}
	// Seen at least once over all cases.
	unwritten, corrected, retained, last_feed: bool
	for each in cases {
		for fail_at := 1; ; fail_at += 1 {
			if fail_at > 2000 {testing.fail_now(t, "no launch ever succeeded")}
			free_all(context.temp_allocator)
			f: Ees_Folder
			if !ees_folder(t, &f) {return}
			defer posix.close(posix.FD(f.fd))
			ees_put_log(t, &f, each.history)
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
			defer virtual.arena_destroy(&arena)
			healthy := virtual.arena_allocator(&arena)
			run: Ees_Run
			config: Ees_Config
			ees_agent_run(&run, &config, &f)
			if !ees_child_script(t, &f, &run.agents) {return}
			r := Ees_Refusing{backing = healthy, fail_at = fail_at, sticky = each.sticky}
			first_guard: Ees_Guard
			items, done := ees_offer_agent(&run, EES_ESCAPED_ID, each.rule, each.envelope, mem.Allocator{ees_refusing_proc, &r}, &first_guard)
			ees_agents_finish(&run.agents, false)
			log := ees_read(t, &f, "receipts.jsonl")
			starts := ees_starts(t, &f)
			if each.history != "" && r.refused && r.old_size == full_capacity && r.size == full_capacity + 2 {
				last_feed = true
				testing.expect_value(t, log, each.history)
			}
			if !r.refused {
				testing.expect_value(t, done, Ees_Done.Ok)
				testing.expect_value(t, starts, 1)
				// The child saw the whole dispatch, and nothing after it.
				seen := ees_read(t, &f, "seen")
				testing.expect(t, strings.has_prefix(seen, each.history) && strings.has_suffix(seen, "}\n"))
				testing.expect_value(t, strings.count(seen, `"kind":"dispatched"`), 1)
				testing.expect(t, strings.has_prefix(log, seen))
				break
			}
			testing.expectf(t, starts <= 1, "allocation %d started %d children", fail_at, starts)
			if log == each.history {
				// Nothing was published, so a retry dispatches once.
				unwritten = true
				testing.expectf(t, done == .Memory && starts == 0, "allocation %d: %v, %d starts", fail_at, done, starts)
				retry_guard: Ees_Guard
				again, settled := ees_offer_agent(&run, EES_ESCAPED_ID, each.rule, each.envelope, healthy, &retry_guard)
				ees_agents_finish(&run.agents, false)
				testing.expect_value(t, settled, Ees_Done.Ok)
				testing.expect(t, len(again) == 1 && !again[0].duplicate)
				testing.expect_value(t, ees_starts(t, &f), 1)
				testing.expect_value(t, strings.count(ees_read(t, &f, "seen"), `"kind":"dispatched"`), 1)
				log, starts = ees_read(t, &f, "receipts.jsonl"), 1
			} else {
				testing.expectf(t, strings.has_prefix(log, each.history) && strings.has_suffix(log, "}\n"), "allocation %d left a part of a line", fail_at)
			}
			correction := strings.contains(log, `"kind":"failed"`)
			if log != each.history && !correction {
				retained ||= starts == 0
				testing.expectf(t, done == .Uncorrected, "allocation %d: %v with an uncorrected dispatch", fail_at, done)
			}
			if correction && starts == 0 {
				corrected = true
				testing.expect(t, done == .Ok && len(items) == 1 && items[0].receipt.outcome == .Failed)
			}
			// A redelivery answers from the last recorded line and does nothing.
			redelivery_guard: Ees_Guard
			last, last_done := ees_offer_agent(&run, EES_ESCAPED_ID, each.rule, each.envelope, healthy, &redelivery_guard)
			testing.expect_value(t, last_done, Ees_Done.Ok)
			testing.expect(t, len(last) == 1 && last[0].duplicate)
			if len(last) == 1 {
				testing.expect_value(t, last[0].receipt.outcome, evs.Outcome.Failed if correction else .Dispatched)
			}
			testing.expect_value(t, ees_read(t, &f, "receipts.jsonl"), log)
			testing.expect_value(t, ees_starts(t, &f), starts)
		}
	}
	testing.expect(t, unwritten && corrected)
	// The room of the correction is held before the first write, so no refusal
	// leaves a dispatch uncorrected. failed_correction_keeps_the_dispatch covers
	// a correction that the disk refuses.
	testing.expect(t, !retained)
	testing.expect(t, last_feed, "the reserve of the line feeds was not refused")
}

// Counts the requests of at least floor bytes, the size of the history lists.
@(private = "file")
Ees_Large :: struct {
	backing:      mem.Allocator,
	floor, large: int,
}

@(private = "file")
ees_large_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Ees_Large)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size >= r.floor {
			r.large += 1
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
events_history_storage_is_reserved_once :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	f: Ees_Folder
	if !ees_folder(t, &f) {return}
	defer posix.close(posix.FD(f.fd))
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	PRIOR :: 512
	config := Ees_Config{root_fd = f.fd}
	events := ees_empty_document()
	guard: Ees_Guard
	for fresh in ([2]int{512, 1024}) {
		free_all(allocator)
		// PRIOR dispatched keys and a correction of the first.
		history := strings.builder_make(allocator)
		for i in 0 ..< PRIOR {
			fmt.sbprintf(&history, `{{"envelope":%s,"event_id":"a","outcome":{{"kind":"dispatched","session_id":"1"}},"receipt_id":"evt-%d","rule_id":"h%d"}}` + "\n", EES_TEST_ENVELOPE, i, i)
		}
		fmt.sbprintf(&history, `{{"envelope":%s,"event_id":"a","outcome":{{"kind":"failed","reason":"corrected"}},"receipt_id":"evt-0","rule_id":"h0"}}` + "\n", EES_TEST_ENVELOPE)
		ees_put_log(t, &f, strings.to_string(history))
		rules := make([]Ees_Rule, 1 + fresh + 3, allocator)
		rules[0] = {id = "h0", source = "s"}
		for i in 0 ..< fresh {
			rules[1 + i] = {id = fmt.aprintf("f%d", i, allocator = allocator), source = "s"}
		}
		for i in 0 ..< 3 {
			rules[1 + fresh + i] = {id = "none", source = "other"}
		}
		run := Ees_Run{config = &config, opts = {read_only = true}, mode = .Emit}
		counted := Ees_Large{backing = allocator, floor = PRIOR * size_of(evs.Key)}
		envelope := evs.Envelope{source_id = "s", event_id = "a", occurred_at = 1}
		_ = ees_guard_init(&guard, {ees_large_proc, &counted})
		items, _, done := ees_process(&run, rules, &events, envelope, EES_TEST_ENVELOPE, &guard)
		testing.expect_value(t, done, Ees_Done.Ok)
		if !testing.expect_value(t, len(items), 1 + fresh) {return}
		testing.expect(t, items[0].duplicate)
		testing.expect_value(t, items[0].receipt.detail, "corrected")
		testing.expect_value(t, cap(items), 1 + fresh)
		// The file, the parsed list and one reservation of each list. A list
		// that grows with each rule asks hundreds of times.
		testing.expectf(t, counted.large <= 16, "%d rules made %d large requests", fresh, counted.large)
	}

	// A read only server with no log reserves the same way, and writes nothing.
	testing.expect(t, posix.unlinkat(posix.FD(f.fd), "receipts.jsonl", {}) == .OK)
	rules := []Ees_Rule{{id = "r", source = "s"}, {id = "q", source = "s"}}
	run := Ees_Run{config = &config, opts = {read_only = true}, mode = .Serve}
	envelope := evs.Envelope{source_id = "s", event_id = "a", occurred_at = 1}
	for fail_at := 1; ; fail_at += 1 {
		if fail_at > 100 {testing.fail_now(t, "the event was never processed")}
		free_all(allocator)
		r := Ees_Refusing{backing = allocator, fail_at = fail_at}
		_ = ees_guard_init(&guard, ees_refusing_allocator(&r))
		items, _, done := ees_process(&run, rules, &events, envelope, EES_TEST_ENVELOPE, &guard)
		testing.expect_value(t, ees_read(t, &f, "receipts.jsonl"), "")
		if !r.refused {
			testing.expect_value(t, done, Ees_Done.Ok)
			testing.expect_value(t, len(items), 2)
			break
		}
		testing.expectf(t, done == .Memory, "allocation %d: %v", fail_at, done)
	}
}

@(test)
events_child_request_is_whole_or_no_child_starts :: proc(t: ^testing.T) {
	f: Ees_Folder
	if !ees_folder(t, &f) {return}
	defer posix.close(posix.FD(f.fd))
	agents: Ees_Agents
	copy(agents.executable[:], "/usr/bin/true")
	request := evs.Agent_Request{store = "/s", snapshot = "s", claude = "/c", workdir = "/w", home = "/h", model = "m", run_id = 1, deadline_ms = 1, max_steps = 1, inputs = {{"text", "a\nb"}}}
	for fail_at := 1; ; fail_at += 1 {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		r := Ees_Refusing{backing = virtual.arena_allocator(&arena), fail_at = fail_at}
		started := ees_agents_spawn(&agents, 0, f.fd, request, mem.Allocator{ees_refusing_proc, &r})
		if !r.refused {
			testing.expect(t, started)
			break
		}
		testing.expectf(t, !started && ees_agents_active(&agents) == 0, "allocation %d started a child", fail_at)
		if fail_at > 100 {testing.fail_now(t, "no child ever started")}
	}
	ees_agents_finish(&agents, false)
	testing.expect_value(t, ees_agents_active(&agents), 0)
}

@(private = "file")
Ees_Fake_Lock :: struct {
	// The errors of the attempts, then success.
	errors:            []posix.Errno,
	tries, serviced:   int,
	step:              time.Duration,
	stop_after:        int, // zero never stops
}

@(private = "file")
ees_fake_ops :: proc(fake: ^Ees_Fake_Lock) -> Ees_Lock_Ops {
	return {
		user = fake,
		try = proc(user: rawptr) -> posix.Errno {
			fake := (^Ees_Fake_Lock)(user)
			fake.tries += 1
			return fake.errors[fake.tries - 1] if fake.tries <= len(fake.errors) else .NONE
		},
		elapsed = proc(user: rawptr) -> time.Duration {
			fake := (^Ees_Fake_Lock)(user)
			return time.Duration(fake.serviced) * fake.step
		},
		stopped = proc(user: rawptr) -> bool {
			fake := (^Ees_Fake_Lock)(user)
			return fake.stop_after != 0 && fake.tries >= fake.stop_after
		},
		service = proc(user: rawptr) {
			(^Ees_Fake_Lock)(user).serviced += 1
		},
	}
}

@(test)
events_lock_wait_retries_only_contention :: proc(t: ^testing.T) {
	busy := []posix.Errno{.EWOULDBLOCK, .EINTR, .EWOULDBLOCK, .EWOULDBLOCK}

	permanent := Ees_Fake_Lock{errors = {.EBADF, .EBADF}}
	testing.expect_value(t, ees_lock_wait(ees_fake_ops(&permanent), time.Second), Ees_Done.Log_Failed)
	testing.expect_value(t, permanent.tries, 1)
	testing.expect_value(t, permanent.serviced, 0)

	released := Ees_Fake_Lock{errors = busy}
	testing.expect_value(t, ees_lock_wait(ees_fake_ops(&released), time.Second), Ees_Done.Ok)
	testing.expect_value(t, released.tries, 5)
	testing.expect_value(t, released.serviced, 4)

	late := Ees_Fake_Lock{errors = busy, step = 500 * time.Millisecond}
	testing.expect_value(t, ees_lock_wait(ees_fake_ops(&late), time.Second), Ees_Done.Contended)
	testing.expect_value(t, late.serviced, 2)

	stopped := Ees_Fake_Lock{errors = busy, stop_after = 2}
	testing.expect_value(t, ees_lock_wait(ees_fake_ops(&stopped), time.Second), Ees_Done.Stopped)
	testing.expect_value(t, stopped.serviced, 1)
}

// A child and the age of its cancel that exist only here, behind a lock that
// stays held for some attempts.
@(private = "file")
Ees_Fake_Child :: struct {
	held, tries, serviced:        int,
	age:                          time.Duration,
	killed:                       bool,
	looks, kills, reaps, kill_at: int,
	// lifetime: the production wait, owned by the test with this value.
	wait:                         Ees_Flock,
}

@(private = "file")
ees_fake_children :: proc(fake: ^Ees_Fake_Child) -> Ees_Child_Ops {
	return {
		user = fake,
		wait = proc(user: rawptr, _: i32, status: ^c.int, block: bool) -> Ees_Wait {
			fake := (^Ees_Fake_Child)(user)
			status^ = 9
			if block {
				fake.reaps += 1
				return .Exited
			}
			fake.looks += 1
			return .Running
		},
		kill = proc(user: rawptr, _: i32) {
			fake := (^Ees_Fake_Child)(user)
			fake.killed = true
			fake.kills += 1
			fake.kill_at = fake.serviced
		},
		cancelled_for = proc(user: rawptr, _: time.Tick) -> time.Duration {
			return (^Ees_Fake_Child)(user).age
		},
	}
}

@(test)
events_lock_wait_kills_an_overdue_child_while_contended :: proc(t: ^testing.T) {
	fake := Ees_Fake_Child{held = 4, age = EES_KILL_LIMIT - 2 * time.Millisecond}
	agents: Ees_Agents
	agents.children = ees_fake_children(&fake)
	agents.slots[0] = {pid = 7, run_id = 1, cancelling = true}
	fake.wait = {fd = -1, start = time.tick_now(), agents = &agents}
	// The attempts and the time are fake; looking after the children is the
	// production step.
	ops := Ees_Lock_Ops {
		user = &fake,
		try = proc(user: rawptr) -> posix.Errno {
			fake := (^Ees_Fake_Child)(user)
			fake.tries += 1
			return .EWOULDBLOCK if fake.tries <= fake.held else .NONE
		},
		elapsed = proc(_: rawptr) -> time.Duration {return 0},
		stopped = proc(_: rawptr) -> bool {return false},
		service = proc(user: rawptr) {
			fake := (^Ees_Fake_Child)(user)
			production := ees_flock_ops(&fake.wait)
			production.service(production.user)
			fake.serviced += 1
			fake.age += time.Millisecond
		},
	}
	testing.expect_value(t, ees_lock_wait(ops, time.Second), Ees_Done.Ok)
	testing.expect_value(t, fake.tries, 5)
	testing.expect_value(t, fake.serviced, 4)
	// Two early looks, the third kills and reaps, then the slot is free.
	testing.expect_value(t, fake.looks, 3)
	testing.expect_value(t, fake.kills, 1)
	testing.expect_value(t, fake.reaps, 1)
	testing.expect_value(t, fake.kill_at, 2)
	testing.expect_value(t, ees_agents_active(&agents), 0)
}

@(private = "file")
EES_FIXED_SECOND :: i64(1_800_000_000)

@(private = "file")
ees_plain_stand_in :: proc(_: rawptr, _: Ees_Rule) -> Ees_Dispatch {
	return {outcome = .Failed, detail = "invalid input template", access = .None}
}

// A server with one skip cron schedule that is due at the fixed second, and all
// run slots taken by runs of other work. It is complete, or with false nothing
// of it is left. Freed by ees_scheduled_free with the same allocator.
// lifetime: f and fake outlive the server, which borrows their descriptor and
// their address. The caller owns the returned server.
@(private = "file")
ees_scheduled :: proc(f: ^Ees_Folder, fake: ^Ees_Fake_Child, stand_in: proc(rawptr, Ees_Rule) -> Ees_Dispatch, allocator := context.allocator) -> (^Ees_Server, bool) {
	schedule, parsed := sch.parse("* * * * * *")
	if !parsed {return nil, false}
	spec, _ := sf.spec_make(schedule, .Skip, 0)
	row := Ees_Schedule{tag = 1, source = 0, spec = spec}
	row.state = sf.init(&row.spec, EES_FIXED_SECOND - 1)

	server, server_err := new(Ees_Server, allocator)
	if server_err != nil {return nil, false}
	config, config_err := new(Ees_Config, allocator)
	if config_err != nil {
		free(server, allocator)
		return nil, false
	}
	server.run = {config = config, mode = .Serve, stand_in = stand_in}
	// From here the server owns the config and every list, empty or not.
	config.root_fd = f.fd
	sources_err, rules_err, rows_err: mem.Allocator_Error
	config.sources, sources_err = make([dynamic]Ees_Source, 0, 1, allocator)
	config.rules, rules_err = make([dynamic]Ees_Rule, 0, 1, allocator)
	server.schedules.rows, rows_err = make([dynamic]Ees_Schedule, 0, 1, allocator)
	if sources_err != nil || rules_err != nil || rows_err != nil {
		ees_scheduled_free(server, allocator)
		return nil, false
	}
	// The capacity is there, so none of these grows.
	append(&config.sources, Ees_Source{id = "s"})
	append(&config.rules, Ees_Rule{id = "r", source = "s"})
	append(&server.schedules.rows, row)

	server.tracker = evs.limit_init(10)
	server.run.agents.children = ees_fake_children(fake)
	for &slot, i in server.run.agents.slots {
		slot = {pid = i32(7 + i), run_id = u64(i + 1), tag = 99}
	}
	s := &server.schedules
	s.store_fd, s.events_held = -1, true
	s.clock = proc(_: rawptr) -> i64 {return EES_FIXED_SECOND}
	return server, true
}

@(private = "file")
ees_scheduled_free :: proc(server: ^Ees_Server, allocator := context.allocator) {
	// An empty list that was never made has no allocation.
	delete(server.schedules.rows)
	delete(server.run.config.sources)
	delete(server.run.config.rules)
	free(server.run.config, allocator)
	free(server, allocator)
}

// Every allocation of the fixture is refused in turn. None leaves a server or
// an allocation behind.
@(private = "file")
ees_scheduled_is_whole_or_nothing :: proc(t: ^testing.T, f: ^Ees_Folder) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	fake: Ees_Fake_Child
	refused := 0
	// Five allocations and room for one more round that refuses none.
	for fail_at in 1 ..= 6 {
		refusing := Ees_Refusing{backing = mem.tracking_allocator(&track), fail_at = fail_at}
		allocator := mem.Allocator{ees_refusing_proc, &refusing}
		server, ok := ees_scheduled(f, &fake, ees_plain_stand_in, allocator)
		testing.expect_value(t, ok, !refusing.refused)
		testing.expect_value(t, server != nil, ok)
		if ok {
			testing.expect_value(t, len(server.run.config.sources), 1)
			testing.expect_value(t, len(server.run.config.rules), 1)
			testing.expect_value(t, len(server.schedules.rows), 1)
			ees_scheduled_free(server, allocator)
		} else {
			refused += 1
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
	testing.expect_value(t, refused, 5)
}

@(private = "file")
ees_pass :: proc(server: ^Ees_Server, allocator: mem.Allocator) {
	// The folder locks are not part of this test.
	server.schedules.lock_tried = time.tick_now()
	ees_schedules_pass(server, allocator)
}

@(test)
events_schedule_offers_again_after_a_held_log_without_a_free_slot :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	defer hookintake.stop_clear()
	f: Ees_Folder
	if !ees_folder(t, &f) {return}
	defer posix.close(posix.FD(f.fd))
	ees_put_log(t, &f, EES_UNRELATED + "\n")
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	key: [32]u8
	event, keyed := oc.event_key(EES_FIXED_SECOND, key[:])
	testing.expect(t, keyed)
	ees_scheduled_is_whole_or_nothing(t, &f)

	fake: Ees_Fake_Child
	plain, plain_ok := ees_scheduled(&f, &fake, ees_plain_stand_in)
	if !testing.expect(t, plain_ok) {return}
	defer ees_scheduled_free(plain)
	row := &plain.schedules.rows[0]
	guard: Ees_Guard
	_ = ees_guard_init(&guard, allocator)
	holder: Ees_Log
	testing.expect_value(t, ees_log_open(&holder, f.fd, true, .Emit, nil, &guard), Ees_Done.Ok)
	ees_pass(plain, allocator)
	testing.expect_value(t, ees_read(t, &f, "receipts.jsonl"), EES_UNRELATED + "\n")
	testing.expect(t, row.state.has_current && !row.state.blocked)
	testing.expect_value(t, row.state.current, EES_FIXED_SECOND)
	testing.expect_value(t, row.state.skipped, u64(0))
	testing.expect_value(t, row.fired, u64(0))
	testing.expect_value(t, plain.tracker.processed, 0)
	testing.expect_value(t, plain.tracker.remaining, 10)
	ees_log_close(&holder)

	// Every slot is still taken, and this rule needs none.
	ees_pass(plain, allocator)
	log := ees_read(t, &f, "receipts.jsonl")
	testing.expect_value(t, strings.count(log, "\n"), 2)
	testing.expect(t, strings.contains(log, event))
	testing.expect(t, !row.state.has_current)
	testing.expect_value(t, row.fired, u64(1))
	testing.expect_value(t, plain.tracker.processed, 1)
	testing.expect_value(t, plain.tracker.remaining, 9)
	ees_pass(plain, allocator)
	testing.expect_value(t, ees_read(t, &f, "receipts.jsonl"), log)
	testing.expect_value(t, plain.tracker.processed, 1)

	// A recorded occurrence starts nothing, so it settles with every slot taken.
	again, again_ok := ees_scheduled(&f, &fake, ees_agent_stand_in)
	if !testing.expect(t, again_ok) {return}
	defer ees_scheduled_free(again)
	ees_pass(again, allocator)
	testing.expect(t, !again.schedules.rows[0].state.has_current)
	testing.expect_value(t, again.tracker.processed, 0)

	// A fresh one that needs a slot waits for it.
	ees_put_log(t, &f, "")
	waiting, waiting_ok := ees_scheduled(&f, &fake, ees_agent_stand_in)
	if !testing.expect(t, waiting_ok) {return}
	defer ees_scheduled_free(waiting)
	for _ in 0 ..< 2 {
		ees_pass(waiting, allocator)
		testing.expect(t, waiting.schedules.rows[0].state.has_current && waiting.schedules.rows[0].state.blocked)
		testing.expect_value(t, waiting.tracker.processed, 0)
		testing.expect_value(t, ees_read(t, &f, "receipts.jsonl"), "")
	}
	testing.expect_value(t, fake.kills, 0)

	// A stop before the first write charges nothing.
	stopped, stopped_ok := ees_scheduled(&f, &fake, ees_agent_stand_in)
	if !testing.expect(t, stopped_ok) {return}
	defer ees_scheduled_free(stopped)
	stopped.run.agents.slots = {}
	stopped.run.agents.home = ees_path(&f)
	stop := Ees_Stop_At{point = .Prepared}
	stopped.run.agents.launch_hook, stopped.run.agents.hook_user = ees_stop_at, &stop
	ees_pass(stopped, allocator)
	testing.expect_value(t, stop.hits, 1)
	testing.expect_value(t, stopped.tracker.processed, 0)
	testing.expect_value(t, stopped.schedules.rows[0].fired, u64(0))
	testing.expect_value(t, ees_read(t, &f, "receipts.jsonl"), "")
}

@(test)
events_server_answers_busy_and_records_once_after_release :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	f: Ees_Folder
	if !ees_folder(t, &f) {return}
	defer posix.close(posix.FD(f.fd))
	ees_put_log(t, &f, EES_TEST_LOG + "\n")
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	// Another open file description holds the lock, as another process would.
	guard: Ees_Guard
	_ = ees_guard_init(&guard, allocator)
	holder: Ees_Log
	testing.expect_value(t, ees_log_open(&holder, f.fd, true, .Emit, nil, &guard), Ees_Done.Ok)
	contended_guard: Ees_Guard
	items, done := ees_offer_recorded(&f, .Serve, allocator, &contended_guard)
	testing.expect_value(t, done, Ees_Done.Contended)
	testing.expect_value(t, len(items), 0)
	testing.expect_value(t, ees_log_size(t, &f), len(EES_TEST_LOG) + 1)
	ees_log_close(&holder)

	released_guard: Ees_Guard
	duplicate, settled := ees_offer_recorded(&f, .Emit, allocator, &released_guard)
	testing.expect_value(t, settled, Ees_Done.Ok)
	testing.expect_value(t, len(duplicate), 2)
	after := ees_log_size(t, &f)
	testing.expect(t, after > len(EES_TEST_LOG) + 1)
	duplicate_guard: Ees_Guard
	_, settled = ees_offer_recorded(&f, .Emit, allocator, &duplicate_guard)
	testing.expect_value(t, settled, Ees_Done.Ok)
	testing.expect_value(t, ees_log_size(t, &f), after)
}
