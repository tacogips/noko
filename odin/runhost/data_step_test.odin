#+test
#+build darwin
package runhost

import fr "../flowrun"
import rs "../runstate"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
pool_open :: proc(t: ^testing.T, pool: ^fr.Effect_Pool) -> bool {
	return testing.expect(t, fr.effect_pool_create(pool, context.allocator, 9, fr.native_now_ms(), 60000))
}

// A sleep whose time is already over still loses to a stop.
@(test)
a_cancelled_sleep_never_succeeds :: proc(t: ^testing.T) {
	slot := Sleep_Slot{duration_ms = 0}
	eff := fr.Effect{kind = .Sleep, ticket = {run_id = 9, serial = 1}}
	for stop in ([?]bool{false, true}) {
		pool := new(fr.Effect_Pool)
		defer free(pool)
		defer fr.effect_pool_destroy(pool)
		if !pool_open(t, pool) {return}
		if stop {fr.effect_pool_request_stop(pool)}
		job, started := fr.effect_pool_begin_command(pool, eff, {ctx = &slot, run = sleep_work})
		if !testing.expect(t, started) {return}
		fr.effect_pool_join(pool, job)
		if stop {
			testing.expect(t, job.status == .Cancelled && job.n == 0)
		} else {
			testing.expect(t, fr.job_verified(job))
			testing.expect_value(t, string(job.out[:job.n]), "{}")
		}
	}
}

// The session clock as a worker sees it: the readings in order, then a high
// uptime. A lost reading carries zero.
@(private = "file")
Lost_Clock :: struct {
	readings: []u64,
	lost:     int, // the index of the failed reading, -1 for none
	stop:     ^fr.Effect_Pool, // lifetime: the test's; stopped as the reading fails
	reads:    int,
}

@(private = "file")
lost_now :: proc(ctx: rawptr) -> (u64, bool) {
	c := (^Lost_Clock)(ctx)
	i := c.reads
	c.reads += 1
	if i == c.lost {
		if c.stop != nil {fr.effect_pool_request_stop(c.stop)}
		return 0, false
	}
	return c.readings[i] if i < len(c.readings) else 1 << 40, true
}

// A lost clock never finishes a sleep, however high the next reading is.
@(test)
a_sleep_without_its_clock_never_succeeds :: proc(t: ^testing.T) {
	healthy := [?]u64{1000, 6000}
	begun := [?]u64{1000}
	zero := [?]u64{0, 5000}
	Row :: struct {name: string, readings: []u64, lost: int, stop: bool, status: fr.Status}
	rows := [?]Row{
		{"first read fails", nil, 0, false, .Failed},
		{"read fails mid sleep", begun[:], 1, false, .Failed},
		{"stop with the first failure", nil, 0, true, .Cancelled},
		{"stop with a later failure", begun[:], 1, true, .Cancelled},
		{"healthy", healthy[:], -1, false, .Ok},
		{"zero is a time", zero[:], -1, false, .Ok},
	}
	eff := fr.Effect{kind = .Sleep, ticket = {run_id = 9, serial = 1}}
	for row in rows {
		slot := Sleep_Slot{duration_ms = 5000}
		pool := new(fr.Effect_Pool)
		defer free(pool)
		defer fr.effect_pool_destroy(pool)
		clock := Lost_Clock{readings = row.readings, lost = row.lost, stop = pool if row.stop else nil}
		ctx := Clock_Ctx{platform = {ctx = &clock, now_ms = lost_now}}
		if !testing.expect(t, fr.effect_pool_create(pool, context.allocator, 9, 1000, 60000, session_clock_now, &ctx, session_clock_sample)) {return}
		job, started := fr.effect_pool_begin_command(pool, eff, {ctx = &slot, run = sleep_work})
		if !testing.expect(t, started) {return}
		fr.effect_pool_join(pool, job)
		testing.expectf(t, job.status == row.status, "%s: %v", row.name, job.status)
		testing.expectf(t, fr.job_verified(job) == (row.status == .Ok) && (job.n != 0) == (row.status == .Ok), "%s: published %d", row.name, job.n)
	}
}

// The native clock below the validity decision: the raw readings in order, then
// a high uptime. Zero is a failed read.
@(private = "file")
Raw_Clock :: struct {
	readings: []u64,
	stop:     ^fr.Effect_Pool, // lifetime: the test's; stopped as a read fails
	reads:    int, // read by the test only after the join
}

@(private = "file")
raw_reading :: proc(ctx: rawptr) -> u64 {
	c := (^Raw_Clock)(ctx)
	i := c.reads
	c.reads += 1
	ms := c.readings[i] if i < len(c.readings) else 1 << 40
	if ms == 0 && c.stop != nil {fr.effect_pool_request_stop(c.stop)}
	return ms
}

@(private = "file")
boot_read :: proc() -> ([16]u8, bool) {return {0 = 1}, true}

@(private = "file")
boot_unread :: proc() -> ([16]u8, bool) {return {}, false}

// The CLI adapter over the scripted raw clock.
@(private = "file")
scripted_cli :: proc(ctx: rawptr) -> (u64, bool) {
	return cli_sample({ctx = ctx, raw_now = raw_reading}, boot_read)
}

@(private = "file")
scripted_cli_without_boot :: proc(ctx: rawptr) -> (u64, bool) {
	return cli_sample({ctx = ctx, raw_now = raw_reading}, boot_unread)
}

// A failed native read, on the nil fallback or behind the CLI, is a lost clock
// and never time zero.
@(test)
a_failed_native_read_never_finishes_a_sleep :: proc(t: ^testing.T) {
	zero := [?]u64{0}
	cut := [?]u64{1000, 0}
	healthy := [?]u64{1000, 6000}
	Adapter :: enum {Fallback, Cli, Cli_Without_Boot}
	Row :: struct {name: string, adapter: Adapter, readings: []u64, stop: bool, status: fr.Status, reads: int}
	rows := [?]Row{
		{"fallback fails first", .Fallback, zero[:], false, .Failed, 1},
		{"fallback fails with a stop", .Fallback, zero[:], true, .Cancelled, 1},
		{"fallback fails mid sleep", .Fallback, cut[:], false, .Failed, 2},
		{"fallback healthy", .Fallback, healthy[:], false, .Ok, 2},
		{"cli fails first", .Cli, zero[:], false, .Failed, 1},
		{"cli fails with a stop", .Cli, zero[:], true, .Cancelled, 1},
		{"cli fails mid sleep", .Cli, cut[:], false, .Failed, 2},
		{"cli healthy", .Cli, healthy[:], false, .Ok, 2},
		{"cli without a boot session", .Cli_Without_Boot, healthy[:], false, .Failed, 1},
	}
	eff := fr.Effect{kind = .Sleep, ticket = {run_id = 9, serial = 1}}
	for row in rows {
		slot := Sleep_Slot{duration_ms = 5000}
		pool := new(fr.Effect_Pool)
		defer free(pool)
		defer fr.effect_pool_destroy(pool)
		clock := Raw_Clock{readings = row.readings, stop = pool if row.stop else nil}
		ctx := Clock_Ctx{platform = {ctx = &clock}}
		switch row.adapter {
		case .Fallback: ctx.platform.raw_now = raw_reading
		case .Cli: ctx.platform.now_ms = scripted_cli
		case .Cli_Without_Boot: ctx.platform.now_ms = scripted_cli_without_boot
		}
		if !testing.expect(t, fr.effect_pool_create(pool, context.allocator, 9, 1000, 60000, session_clock_now, &ctx, session_clock_sample)) {return}
		job, started := fr.effect_pool_begin_command(pool, eff, {ctx = &slot, run = sleep_work})
		if !testing.expect(t, started) {return}
		fr.effect_pool_join(pool, job)
		testing.expectf(t, job.status == row.status, "%s: %v", row.name, job.status)
		testing.expectf(t, fr.job_verified(job) == (row.status == .Ok) && (job.n != 0) == (row.status == .Ok), "%s: published %d", row.name, job.n)
		testing.expectf(t, clock.reads == row.reads, "%s: %d reads", row.name, clock.reads)
	}
}

@(test)
versioned_runs_refuse_other_run_modes :: proc(t: ^testing.T) {
	testing.expect(t, versioned_request_ok({}, false))
	testing.expect(t, !versioned_request_ok({}, true))
	testing.expect(t, !versioned_request_ok({pause_uncertain = true}, false))
	testing.expect(t, !versioned_request_ok({progress = {enabled = true}}, false))
	testing.expect(t, !versioned_request_ok({prompt = {has_limit = true}}, false))
	testing.expect(t, !versioned_request_ok({profile_mode = true}, false))
	testing.expect(t, !versioned_request_ok({has_snapshot = true}, false))
	testing.expect(t, !versioned_request_ok({inputs = {n_pairs = 1}}, false))
	testing.expect(t, !versioned_request_ok({inputs = {n_dependencies = 1}}, false))
	testing.expect(t, !versioned_request_ok({allow_model = "other"}, false))
	testing.expect(t, !versioned_request_ok({durable_window = true}, false))
}

@(test)
step_failures_hold_no_input :: proc(t: ^testing.T) {
	MARKER :: "canary-91c3-input"
	input := `{"items":[{"secret":"` + MARKER + `"}]}`
	slot := new(Data_Slot)
	defer free(slot)
	slot.a = context.allocator
	slot.view = {op = .Select, config = `{"items":"{{items}}","whereAll":[{"path":"/zz","equals":"q"}]}`}
	slot.limit = 4096
	pool := new(fr.Effect_Pool)
	defer free(pool)
	defer fr.effect_pool_destroy(pool)
	if !pool_open(t, pool) {return}
	eff := fr.Effect{kind = .Data, ticket = {run_id = 9, serial = 1}, input = input}
	job, started := fr.effect_pool_begin_command(pool, eff, {ctx = slot, run = data_work})
	if !testing.expect(t, started) {return}
	fr.effect_pool_join(pool, job)
	testing.expect(t, job.status == .Failed && job.command_failed)
	evidence := job.out[:job.n]
	testing.expect(t, !strings.contains(string(evidence), MARKER))

	row: [COMMAND_METADATA_BYTES + 1]u8
	n, ok := step_failure_text(.Data, evidence, row[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(row[:n]), `{"status":"failed","op":"noko/array-select","reason":"missing"}`)
	// A command report is shown without its output.
	n, ok = step_failure_text(.Command, transmute([]u8)string(`{"status":"exited","code":1,"stdoutBytes":1,"stdout":"` + MARKER + `"}`), row[:])
	testing.expect(t, ok && !strings.contains(string(row[:n]), MARKER))
	testing.expect_value(t, string(row[:n]), `{"status":"exited","code":1,"stdoutBytes":1}`)
	_, ok = step_failure_text(.Sleep, evidence, row[:])
	testing.expect(t, !ok)
}

@(private = "file")
JOIN_PLAN :: `{"format":"noko-local-v1","id":"j","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

// Success receipts of the source step: two before the join and one after it.
@(test)
the_join_source_is_the_latest_success_of_the_fanout_step :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-join-XXXXXX")
	root_fd, device, _, walked := walk_root(root)
	if !testing.expect_value(t, walked, st_none()) {return}
	defer close_fd(root_fd)
	host, made := make_host_dir(root_fd, "h-0000000000000001")
	if !testing.expect_value(t, made, st_none()) {return}
	defer close_fd(host)

	plan, code := fr.plan_compile(transmute([]u8)string(JOIN_PLAN), context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return}
	defer fr.plan_release(&plan)

	s := new(Session)
	defer free(s)
	s.a = context.allocator
	s.plan = plan
	s.head = new(rs.Workspace)
	defer free(s.head)
	s.identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 2}}
	s.result_ctx = {host_fd = host, device = device, identity = s.identity}

	Row :: struct {serial, step, wave, item: u32, text: string}
	rows := [?]Row{
		{1, 0, 0, 0, "old"},
		{2, 1, 1, 0, "worker-left"},
		{3, 1, 1, 1, "worker-right"},
		{4, 0, 0, 0, "latest"},
		{5, 2, 0, 0, "the join itself"},
		{6, 0, 0, 0, "after the join"},
	}
	for row in rows {
		text := transmute([]u8)row.text
		key := rs.Key{identity = s.identity, ticket = {run_id = 1, serial = row.serial, step = row.step, wave = row.wave, item = row.item}, attempt = u64(row.serial)}
		ref := ref_of(text)
		if !testing.expect_value(t, stage_result(&s.result_ctx, key, ref, text), st_none()) {return}
		s.head.receipts[row.serial-1] = {ticket = key.ticket, attempt = key.attempt, disposition = .Success, output = ref}
	}
	slot := new(Data_Slot)
	defer free(slot)
	join := fr.Ticket{run_id = 1, serial = 5, step = 2}
	testing.expect(t, join_source(s, join, slot))
	testing.expect_value(t, string(slot.source[:slot.source_n]), "latest")
	testing.expect_value(t, slot.group, "start")
	testing.expect(t, slot.n_items == 2 && slot.items[0] == "left" && slot.items[1] == "right")
	// Without any success of the source before it there is no join source.
	testing.expect(t, !join_source(s, {run_id = 1, serial = 1, step = 2}, slot))
}
