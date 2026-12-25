#+build darwin
#+test
package main

// The slot counts by schedule, the values a routine offers a workflow and the
// overlap name map of schedules that fire.

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import sch "../../eventschedules"
import evs "../../eventsserve"
import hookintake "../../hookintake"
import routine "../../routine"
import routinestore "../../routine/store"
import fp "../../flowplan"
import oc "../../occurrence"
import ph "../../planhost"

@(test)
slots_count_by_schedule :: proc(t: ^testing.T) {
	agents: Ees_Agents
	tags := [?]u32{0, 7, 7, 9}
	for tag, i in tags {
		agents.slots[i] = {pid = i32(100 + i), run_id = u64(i + 1), tag = tag}
	}
	testing.expect_value(t, ees_agents_tagged(&agents, 7), u32(2))
	testing.expect_value(t, ees_agents_tagged(&agents, 9), u32(1))
	testing.expect_value(t, ees_agents_tagged(&agents, 0), u32(0))
	testing.expect_value(t, ees_agents_tagged(&agents, 8), u32(0))
}

@(private = "file")
TASK_AND_TIME :: `{"format":"noko-plan-1","id":"mail","entryStepId":"s",` +
	`"parameters":[{"name":"task","type":"text"},{"name":"scheduledAt","type":"text"}],` +
	`"nodes":[{"id":"n","kind":"literal","text":"context"},{"id":"a","kind":"agent"}],` +
	`"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":{"param":"task"}}}],` +
	`"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
NEEDS_OTHER :: `{"format":"noko-plan-1","id":"mail","entryStepId":"s",` +
	`"parameters":[{"name":"task","type":"text"},{"name":"other","type":"text"}],` +
	`"nodes":[{"id":"n","kind":"literal","text":"context"},{"id":"a","kind":"agent"}],` +
	`"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":{"param":"task"}}}],` +
	`"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`

@(test)
offered_values_are_the_declared_ones :: proc(t: ^testing.T) {
	offered := routine_offered_names({criteria = true, instruction = true}, context.allocator)
	defer delete(offered)
	testing.expect_value(t, len(offered), 11)
	source := TASK_AND_TIME
	plan, diagnostic := ees_open_offered(transmute([]u8)source, &offered, ph.definition_caps())
	testing.expect_value(t, diagnostic.code, fp.Code.None)
	defer fp.release(&plan)
	// The two declared names remain, in payload order: task before scheduledAt.
	testing.expect_value(t, len(offered), 2)
	if len(offered) == 2 {
		testing.expect_value(t, offered[0].name, "task")
		testing.expect_value(t, offered[1].name, "scheduledAt")
	}

	short := routine_offered_names({}, context.allocator)
	defer delete(short)
	testing.expect_value(t, len(short), 9)
	other := NEEDS_OTHER
	refused, why := ees_open_offered(transmute([]u8)other, &short, ph.definition_caps())
	testing.expect(t, refused == nil)
	testing.expect_value(t, why.code, fp.Code.Missing_Binding)
}

@(test)
overlap_names_map :: proc(t: ^testing.T) {
	testing.expect_value(t, ees_overlap_policy(sch.Overlap.Skip), oc.Policy.Skip)
	testing.expect_value(t, ees_overlap_policy(sch.Overlap.Queue), oc.Policy.Queue)
	testing.expect_value(t, ees_overlap_policy(sch.Overlap.Cancel_Running), oc.Policy.Cancel_Running)
	testing.expect_value(t, ees_overlap_policy(sch.Overlap.Concurrent), oc.Policy.Concurrent)
}

foreign import ees_test_system "system:System"
foreign ees_test_system {
	@(private = "file", link_name = "flock")
	ees_test_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

// A whole minute. The routines of the swap test fire at every one.
@(private = "file")
EES_MINUTE :: i64(1_800_000_000)

@(private = "file")
EES_ROUTINE :: "00000000000000000000000000000001"

@(private = "file")
Ees_Offered :: struct {
	count:     int,
	workflow:  [16]u8,
	length:    int,
	authority: [16]u8,
	sequence:  i64,
}

@(private = "file")
ees_record_offer :: proc(user: rawptr, rule: Ees_Rule) -> Ees_Dispatch {
	seen := (^Ees_Offered)(user)
	seen.count += 1
	seen.length = copy(seen.workflow[:], rule.workflow)
	seen.authority, seen.sequence = rule.authority, rule.sequence
	return {outcome = .Failed, detail = "invalid input template", access = .None}
}

// An active cancel-running routine of every step minutes, in its own store.
// Stores get the same id and revision and differ in workflow and link.
@(private = "file")
ees_put_routine :: proc(t: ^testing.T, root, workflow: string, authority: u8, sequence: i64, step: u32 = 1) -> bool {
	link := routine.Link{sequence = sequence}
	link.authority[0] = authority
	command := routine.Command{action = .Create, name = "swap", task = "synthetic task", workflow = workflow,
		step_minutes = step, policy = .Cancel_Running, authority = link.authority, sequence = sequence}
	made, err := routinestore.test_apply_with_id(root, "local", "00000000000000000000000000000002", command,
		EES_ROUTINE, (EES_MINUTE - 600) * 1000, &link)
	routinestore.destroy(&made)
	return testing.expect_value(t, err, routine.Error.None)
}

@(private = "file")
ees_clock_value :: proc(user: rawptr) -> i64 {
	return (^i64)(user)^
}

@(test)
events_schedule_drops_the_authority_of_a_replaced_routine_store :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	// Private folders below TMPDIR and, for the stores, below the user
	// temporary directory, whose ancestors no other user can write. Left behind.
	base := os.get_env("TMPDIR", context.temp_allocator)
	log_path := fmt.ctprintf("%s/schedule-log.XXXXXXXX", strings.trim_suffix(base if base != "" else "/tmp", "/"))
	if !testing.expect(t, posix.mkdtemp(([^]u8)(log_path)) != nil) {return}
	log_fd := posix.open(log_path, {.DIRECTORY, .CLOEXEC}, {})
	if !testing.expect(t, log_fd >= 0) {return}
	defer posix.close(log_fd)
	// Darwin confstr name of the canonical per-user temporary directory.
	user_temp, resolved: [1024]u8
	length := posix.confstr(posix.CS(65537), raw_data(user_temp[:]), len(user_temp))
	if !testing.expect(t, length > 1 && length <= len(user_temp)) {return}
	real := posix.realpath(cstring(raw_data(user_temp[:])), raw_data(resolved[:]))
	if !testing.expect(t, real != nil) {return}
	parent_text := fmt.aprintf("%s/schedule-stores.XXXXXXXX", string(real), allocator = allocator)
	parent_path := strings.clone_to_cstring(parent_text, allocator)
	if !testing.expect(t, posix.mkdtemp(([^]u8)(parent_path)) != nil) {return}
	parent := string(parent_path)
	store := fmt.aprintf("%s/store", parent, allocator = allocator)
	other := fmt.aprintf("%s/other", parent, allocator = allocator)
	aside := fmt.aprintf("%s/aside", parent, allocator = allocator)
	c_store := strings.clone_to_cstring(store, allocator)
	c_other := strings.clone_to_cstring(other, allocator)
	c_aside := strings.clone_to_cstring(aside, allocator)
	if !testing.expect(t, posix.mkdir(c_store, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	if !testing.expect(t, posix.mkdir(c_other, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	if !ees_put_routine(t, store, "alpha", 1, 1) || !ees_put_routine(t, other, "beta", 2, 2) {return}

	now := EES_MINUTE + 30
	offered: Ees_Offered
	config := Ees_Config{root_fd = i32(log_fd)}
	server, server_err := new(Ees_Server, allocator)
	if !testing.expect(t, server_err == nil && server != nil) {return}
	server.run = {config = &config, mode = .Serve, opts = {routine_store = store}, stand_in = ees_record_offer, stand_in_user = &offered}
	server.tracker = evs.limit_init(0)
	server.schedules.store_fd = -1
	server.schedules.clock, server.schedules.clock_user = ees_clock_value, &now
	reason, exit := ees_schedules_open(server)
	defer ees_schedules_close(&server.schedules)
	testing.expect_value(t, reason, "")
	testing.expect_value(t, exit, 0)
	testing.expect(t, server.schedules.store_held)

	now = EES_MINUTE + 60
	ees_schedules_pass(server, allocator)
	testing.expect_value(t, offered.count, 1)
	testing.expect_value(t, string(offered.workflow[:offered.length]), "alpha")
	testing.expect_value(t, offered.authority[0], u8(1))
	testing.expect_value(t, offered.sequence, i64(1))
	if !testing.expect_value(t, len(server.schedules.rows), 1) {return}
	old_tag := server.schedules.rows[0].tag

	// A child of the old binding runs on. The process id is above any real one.
	server.run.agents.slots[0] = {pid = max(i32) - 1, run_id = 1, tag = old_tag}

	// The path now names the other store, and another holder has its lock.
	if !testing.expect(t, posix.rename(c_store, c_aside) == 0 && posix.rename(c_other, c_store) == 0) {return}
	holder := posix.open(c_store, {.DIRECTORY, .CLOEXEC}, {})
	if !testing.expect(t, holder >= 0) {return}
	testing.expect_value(t, ees_test_flock(i32(holder), 2 | 4), i32(0))
	now = EES_MINUTE + 120
	// The first pass falls inside the refresh interval: only the predicted
	// cancel of the old row makes it look at the store again.
	server.schedules.refreshed = time.tick_now()
	for _ in 0 ..< 2 {
		server.schedules.lock_tried = {}
		ees_schedules_pass(server, allocator)
		testing.expect_value(t, offered.count, 1)
		testing.expect(t, !server.schedules.store_held)
		testing.expect(t, !server.run.agents.slots[0].cancelling)
	}
	// The lock of the replaced folder was given up.
	old := posix.open(c_aside, {.DIRECTORY, .CLOEXEC}, {})
	if !testing.expect(t, old >= 0) {return}
	testing.expect_value(t, ees_test_flock(i32(old), 2 | 4), i32(0))
	posix.close(old)

	// Released: only the replacement binding fires, from the next eligible second.
	posix.close(holder)
	now = EES_MINUTE + 180
	server.schedules.lock_tried = {}
	ees_schedules_pass(server, allocator)
	testing.expect(t, server.schedules.store_held)
	testing.expect_value(t, offered.count, 2)
	testing.expect_value(t, string(offered.workflow[:offered.length]), "beta")
	testing.expect_value(t, offered.authority[0], u8(2))
	testing.expect_value(t, offered.sequence, i64(2))
	if testing.expect_value(t, len(server.schedules.rows), 1) {
		testing.expect(t, server.schedules.rows[0].tag != old_tag)
	}
	testing.expect(t, !server.run.agents.slots[0].cancelling)
	if !testing.expect_value(t, len(server.schedules.rows), 1) {return}

	// In the same store a due cancel still happens, inside the refresh interval
	// too. The child is only observed: no process has its id.
	server.run.agents.slots[1] = {pid = max(i32) - 2, run_id = 2, tag = server.schedules.rows[0].tag}
	now = EES_MINUTE + 240
	server.schedules.refreshed = time.tick_now()
	ees_schedules_pass(server, allocator)
	testing.expect(t, server.run.agents.slots[1].cancelling)
	testing.expect(t, !server.run.agents.slots[0].cancelling)
	testing.expect_value(t, offered.count, 2)
}

// Swaps the store for another one only while the first locked reload lists it.
@(private = "file")
Ees_Swap :: struct {
	schedules:             ^Ees_Schedules,
	store, other, aside:   cstring,
	entered, left, moved:  int,
}

@(private = "file")
ees_swap_listing :: proc(user: rawptr, after: bool) {
	swap := (^Ees_Swap)(user)
	// The reload under the lock is the first one that runs with the store held.
	if !after {
		if !swap.schedules.store_held || swap.entered != 0 { return }
		swap.entered += 1
		if posix.rename(swap.store, swap.aside) == 0 && posix.rename(swap.other, swap.store) == 0 { swap.moved += 1 }
	} else {
		if swap.entered != 1 || swap.left != 0 { return }
		swap.left += 1
		if posix.rename(swap.store, swap.other) == 0 && posix.rename(swap.aside, swap.store) == 0 { swap.moved += 1 }
	}
}

@(test)
events_schedule_rejects_a_page_of_another_directory :: proc(t: ^testing.T) {
	hookintake.stop_clear()
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	// Private folders as above. Left behind.
	base := os.get_env("TMPDIR", context.temp_allocator)
	log_path := fmt.ctprintf("%s/schedule-log.XXXXXXXX", strings.trim_suffix(base if base != "" else "/tmp", "/"))
	if !testing.expect(t, posix.mkdtemp(([^]u8)(log_path)) != nil) {return}
	log_fd := posix.open(log_path, {.DIRECTORY, .CLOEXEC}, {})
	if !testing.expect(t, log_fd >= 0) {return}
	defer posix.close(log_fd)
	user_temp, resolved: [1024]u8
	length := posix.confstr(posix.CS(65537), raw_data(user_temp[:]), len(user_temp))
	if !testing.expect(t, length > 1 && length <= len(user_temp)) {return}
	real := posix.realpath(cstring(raw_data(user_temp[:])), raw_data(resolved[:]))
	if !testing.expect(t, real != nil) {return}
	parent_text := fmt.aprintf("%s/schedule-stores.XXXXXXXX", string(real), allocator = allocator)
	parent_path := strings.clone_to_cstring(parent_text, allocator)
	if !testing.expect(t, posix.mkdtemp(([^]u8)(parent_path)) != nil) {return}
	store := fmt.aprintf("%s/store", string(parent_path), allocator = allocator)
	swap := Ees_Swap{
		store = strings.clone_to_cstring(store, allocator),
		other = fmt.caprintf("%s/other", string(parent_path), allocator = allocator),
		aside = fmt.caprintf("%s/aside", string(parent_path), allocator = allocator),
	}
	if !testing.expect(t, posix.mkdir(swap.store, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	if !testing.expect(t, posix.mkdir(swap.other, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	// EES_MINUTE is an even minute: A fires every second one, B every one.
	if !ees_put_routine(t, store, "alpha", 1, 1, 2) || !ees_put_routine(t, string(swap.other), "beta", 2, 2, 1) {return}
	// Another holder has the lock of B for the whole test.
	holder := posix.open(swap.other, {.DIRECTORY, .CLOEXEC}, {})
	if !testing.expect(t, holder >= 0) {return}
	defer posix.close(holder)
	testing.expect_value(t, ees_test_flock(i32(holder), 2 | 4), i32(0))

	now := EES_MINUTE + 30
	offered: Ees_Offered
	config := Ees_Config{root_fd = i32(log_fd)}
	server, server_err := new(Ees_Server, allocator)
	if !testing.expect(t, server_err == nil && server != nil) {return}
	server.run = {config = &config, mode = .Serve, opts = {routine_store = store}, stand_in = ees_record_offer, stand_in_user = &offered}
	server.tracker = evs.limit_init(0)
	server.schedules.store_fd = -1
	server.schedules.clock, server.schedules.clock_user = ees_clock_value, &now
	swap.schedules = &server.schedules
	server.schedules.listing, server.schedules.listing_user = ees_swap_listing, &swap
	reason, exit := ees_schedules_open(server)
	defer ees_schedules_close(&server.schedules)
	testing.expect_value(t, reason, "")
	testing.expect_value(t, exit, 0)

	// The swap ran around one listing and the path names A again.
	testing.expect_value(t, swap.entered, 1)
	testing.expect_value(t, swap.left, 1)
	testing.expect_value(t, swap.moved, 2)
	// Nothing of B was taken and the lock of A was given up.
	testing.expect_value(t, len(server.schedules.rows), 0)
	testing.expect(t, !server.schedules.store_held)
	testing.expect(t, !server.schedules.readable)

	// A child of the latest tag, which a row taken from B would have.
	server.run.agents.slots[0] = {pid = max(i32) - 1, run_id = 1, tag = server.schedules.last_tag}

	// Only B fires in this minute.
	now = EES_MINUTE + 60
	server.schedules.lock_tried = {}
	ees_schedules_pass(server, allocator)
	testing.expect(t, server.schedules.store_held)
	testing.expect_value(t, offered.count, 0)
	testing.expect(t, !server.run.agents.slots[0].cancelling)

	now = EES_MINUTE + 120
	server.schedules.lock_tried = {}
	ees_schedules_pass(server, allocator)
	testing.expect_value(t, offered.count, 1)
	testing.expect_value(t, string(offered.workflow[:offered.length]), "alpha")
	testing.expect_value(t, offered.authority[0], u8(1))
	testing.expect_value(t, offered.sequence, i64(1))
	testing.expect(t, !server.run.agents.slots[0].cancelling)
}
