#+test
#+build darwin
package runhost

import "base:runtime"
import "core:mem"
import ds "../datastep"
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

// The owners a data step test acts on, all from one allocator.
// lifetime: the fixture owns every pointer. The slot borrows views of the plan
// and a job borrows the slot, so the pool is joined and destroyed first.
@(private = "file")
Step_Fix :: struct {
	a:       mem.Allocator,
	plan:    ^fr.Plan,
	session: ^Session,
	head:    ^rs.Workspace,
	slot:    ^Data_Slot,
	pool:    ^fr.Effect_Pool,
}

// The whole fixture or nothing: a refusal releases what was made. Without a
// plan text there is no plan.
@(private = "file")
step_fix_open :: proc(f: ^Step_Fix, plan_text: string, a: mem.Allocator) -> bool {
	f^ = {a = a}
	complete := false
	defer if !complete {step_fix_close(f)}
	if plan_text != "" {
		plan, code := fr.plan_compile(transmute([]u8)plan_text, a)
		if code != .None {return false}
		f.plan = plan
	}
	err: mem.Allocator_Error
	f.session, err = new(Session, a)
	if err != nil {return false}
	f.head, err = new(rs.Workspace, a)
	if err != nil {return false}
	f.slot, err = new(Data_Slot, a)
	if err != nil {return false}
	f.pool, err = new(fr.Effect_Pool, a)
	if err != nil {return false}
	if !fr.effect_pool_create(f.pool, a, 9, fr.native_now_ms(), 60000) {return false}
	complete = true
	return true
}

@(private = "file")
step_fix_close :: proc(f: ^Step_Fix) {
	if f.pool != nil {
		fr.effect_pool_destroy(f.pool)
		free(f.pool, f.a)
	}
	if f.slot != nil {free(f.slot, f.a)}
	if f.head != nil {free(f.head, f.a)}
	if f.session != nil {free(f.session, f.a)}
	if f.plan != nil {fr.plan_release(&f.plan)}
	f^ = {}
}

@(private = "file")
Refusing :: struct {
	backing:        mem.Allocator,
	count, fail_at: int,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

// Every setup allocation refused on its own: the fixture says so and keeps
// nothing, so no test body acts on a missing owner and no job starts.
@(test)
a_step_fixture_is_whole_or_absent :: proc(t: ^testing.T) {
	succeeded := false
	refusals := 0
	for at in 1 ..= 256 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&track)
		refusing := Refusing{backing = mem.tracking_allocator(&track), fail_at = at}
		f: Step_Fix
		ok := step_fix_open(&f, JOIN_PLAN, {procedure = refusing_proc, data = &refusing})
		if ok {
			succeeded = true
			step_fix_close(&f)
		} else {
			refusals += 1
			testing.expectf(t, refusing.count >= at, "allocation %d: refused without the injection", at)
			testing.expectf(t, f == (Step_Fix{}), "allocation %d: an owner is left", at)
		}
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "allocation %d leaks", at)
		if succeeded {break}
	}
	// The plan, the session, the head, the slot, the pool and its runner.
	testing.expectf(t, succeeded && refusals >= 6, "%d refusals", refusals)
}

@(test)
step_failures_hold_no_input :: proc(t: ^testing.T) {
	MARKER :: "canary-91c3-input"
	input := `{"items":[{"secret":"` + MARKER + `"}]}`
	f: Step_Fix
	if !testing.expect(t, step_fix_open(&f, "", context.allocator), "setup refused") {return}
	defer step_fix_close(&f)
	slot, pool := f.slot, f.pool
	slot.a = context.allocator
	slot.view = {op = .Select, config = `{"items":"{{items}}","whereAll":[{"path":"/zz","equals":"q"}]}`}
	slot.limit = 4096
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

	// Reuse the joined slot for a control action that refuses rendered input,
	// then reuse it again for a complete result.
	data_slot_reset(slot)
	slot.a, slot.limit = context.allocator, 4096
	slot.view = {op = .Utterance_Match, config = `{"options":"{{input}}"}`}
	eff.ticket.serial = 2
	eff.input = `{"text":"` + MARKER + `"}`
	job, started = fr.effect_pool_begin_command(pool, eff, {ctx = slot, run = data_work})
	if !testing.expect(t, started) {return}
	fr.effect_pool_join(pool, job)
	testing.expect(t, job.status == .Failed && job.command_failed)
	n, ok = step_failure_text(.Data, job.out[:job.n], row[:])
	testing.expect(t, ok && !strings.contains(string(row[:n]), MARKER))
	testing.expect_value(t, string(row[:n]), `{"status":"failed","op":"noko/utterance-match","reason":"config"}`)

	data_slot_reset(slot)
	slot.a, slot.limit = context.allocator, 4096
	slot.view = {op = .Progress_Tracker, config = `{"mode":"round-robin","items":[]}`}
	want := `{"payload":{"count":0,"firstTurn":false,"item":null,"reason":"empty","state":{"count":0,"cursor":0,"ids":[],"maximumTurns":64,"mode":"round-robin","version":1}},"when":{"always":true}}`
	if !run_data_job(t, pool, slot, 3, "{}", want) {return}

	// Stop is already visible when the worker is issued. Joining never publishes
	// an action result, even though the previous use of the slot succeeded.
	data_slot_reset(slot)
	slot.a, slot.limit = context.allocator, 4096
	slot.view = {op = .Time_Signal, config = "{}"}
	fr.effect_pool_request_stop(pool)
	eff.ticket.serial = 4
	eff.input = `{"scheduledAt":"2026-01-01T00:00:00Z","timezone":"UTC"}`
	job, started = fr.effect_pool_begin_command(pool, eff, {ctx = slot, run = data_work})
	if !testing.expect(t, started) {return}
	fr.effect_pool_join(pool, job)
	testing.expect(t, job.status == .Cancelled && job.n == 0)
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

	f: Step_Fix
	if !testing.expect(t, step_fix_open(&f, JOIN_PLAN, context.allocator), "setup refused") {return}
	// Destroys the pool first; the slot, the plan and their views outlive every join.
	defer step_fix_close(&f)
	s, slot, pool := f.session, f.slot, f.pool
	s.a = context.allocator
	s.plan = f.plan
	s.head = f.head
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
	join := fr.Ticket{run_id = 1, serial = 5, step = 2}
	testing.expect(t, join_source(s, join, slot))
	testing.expect_value(t, string(slot.source[:slot.source_n]), "latest")
	testing.expect_value(t, slot.group, "start")
	testing.expect(t, slot.n_items == 2 && slot.items[0] == "left" && slot.items[1] == "right")
	// Without any success of the source before it there is no join source.
	testing.expect(t, !join_source(s, {run_id = 1, serial = 1, step = 2}, slot))

	// The reused slot: each gather, failed or not, is wiped before a compose,
	// and the same gather works again afterwards.
	Gather :: struct {serial: u32, ok: bool}
	for row, round in ([?]Gather{{5, true}, {1, false}, {5, true}}) {
		data_gather_cleared = 0
		data_slot_reset(slot)
		testing.expect_value(t, join_source(s, {run_id = 1, serial = row.serial, step = 2}, slot), row.ok)
		testing.expect(t, slot.gathered)
		slot.decoded[0], slot.out[0] = 's', 's'
		data_gather_cleared = 0
		data_slot_reset(slot)
		testing.expectf(t, data_gather_cleared == 2 * fr.MAX_RESULT_BYTES, "round %d: %d", round, data_gather_cleared)
		expect_clean_slot(t, slot)

		slot.a, slot.limit = context.allocator, 4096
		slot.view = {op = .Compose, config = `{"payload":{"v":"{{x}}"}}`}
		eff := fr.Effect{kind = .Data, ticket = {run_id = 9, serial = u32(round + 1)}, input = `{"x":1}`}
		job, started := fr.effect_pool_begin_command(pool, eff, {ctx = slot, run = data_work})
		if !testing.expect(t, started) {return}
		fr.effect_pool_join(pool, job)
		testing.expect(t, job.status == .Ok && !slot.gathered)
		testing.expect_value(t, string(job.out[:job.n]), `{"v":1}`)
	}
	data_slot_reset(slot)
	testing.expect(t, join_source(s, join, slot) && string(slot.source[:slot.source_n]) == "latest")
}

@(private = "file")
expect_clean_slot :: proc(t: ^testing.T, slot: ^Data_Slot) {
	dirty := 0
	for b in slot.source {if b != 0 {dirty += 1}}
	for b in slot.decoded {if b != 0 {dirty += 1}}
	for b in slot.out {if b != 0 {dirty += 1}}
	for item in slot.items {if item != "" {dirty += 1}}
	testing.expect_value(t, dirty, 0)
	testing.expect(t, !slot.gathered && !slot.join && slot.group == "" && slot.n_items == 0 && slot.source_n == 0 && slot.limit == 0)
}

// A batch that feeds a dynamic fan-out, its gather and a compose after it.
@(private = "file")
DYNAMIC_PLAN :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"x"},{"id":"batch","kind":"data","data":{"op":"noko/array-batch","config":{"items":[{"id":"a"},{"id":"b"}],"size":1,"uniqueBy":"id","bindItems":true,"context":{"origin":"fixture"}}}},{"id":"each","kind":"pass"},{"id":"join","kind":"data","data":{"op":"noko/array-gather","config":{"groupId":"batch"}}},{"id":"shape","kind":"data","data":{"op":"noko/json-compose","config":{"payload":{"v":"{{x}}"}}}}],"steps":[{"id":"s","nodeId":"s"},{"id":"batch","nodeId":"batch"},{"id":"each","nodeId":"each"},{"id":"join","nodeId":"join"},{"id":"shape","nodeId":"shape"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"batch"}},{"fromStepId":"batch","target":{"kind":"fanout","targetStepId":"each","joinStepId":"join","fanoutDecl":{"itemsFrom":"/items","concurrency":2}}},{"fromStepId":"join","target":{"kind":"local","toStepId":"shape"}}]}`

// The stored result of the batch step, as the operation itself writes it.
@(private = "file")
BATCH_CONFIG :: `{"items":[{"id":"a"},{"id":"b"}],"size":1,"uniqueBy":"id","bindItems":true,"context":{"origin":"fixture"}}`

@(private = "file")
step_named :: proc(plan: ^fr.Plan, id: string) -> u32 {
	for i in 0 ..< plan.n_steps {
		if fr.plan_step_id(plan, u32(i)) == id {return u32(i)}
	}
	return max(u32)
}

// One worker job on the session slot; its result is read only after the join.
@(private = "file")
run_data_job :: proc(t: ^testing.T, pool: ^fr.Effect_Pool, slot: ^Data_Slot, serial: u32, input, want: string) -> bool {
	eff := fr.Effect{kind = .Data, ticket = {run_id = 9, serial = serial}, input = input}
	job, started := fr.effect_pool_begin_command(pool, eff, {ctx = slot, run = data_work})
	if !testing.expect(t, started) {return false}
	fr.effect_pool_join(pool, job)
	if !testing.expect(t, job.status == .Ok) {return false}
	return testing.expect_value(t, string(job.out[:job.n]), want)
}

// Nothing of an earlier gather is left in a slot prepared for another step.
@(private = "file")
expect_gather_gone :: proc(t: ^testing.T, slot: ^Data_Slot) {
	testing.expect_value(t, data_gather_cleared, 2 * fr.MAX_RESULT_BYTES)
	dirty := 0
	for b in slot.source {if b != 0 {dirty += 1}}
	for b in slot.decoded {if b != 0 {dirty += 1}}
	for b in slot.out {if b != 0 {dirty += 1}}
	for item in slot.items {if item != "" {dirty += 1}}
	testing.expect_value(t, dirty, 0)
	testing.expect(t, !slot.gathered && !slot.join && slot.group == "" && slot.n_items == 0 && slot.source_n == 0)
}

// One session slot serves a dynamic gather, a compose, a refused gather, a
// compose and the dynamic gather again. The item views borrow the slot, so each
// is read before the next preparation.
@(test)
a_dynamic_gather_slot_is_reused_across_a_compose :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-dynjoin-XXXXXX")
	root_fd, device, _, walked := walk_root(root)
	if !testing.expect_value(t, walked, st_none()) {return}
	defer close_fd(root_fd)
	host, made := make_host_dir(root_fd, "h-0000000000000001")
	if !testing.expect_value(t, made, st_none()) {return}
	defer close_fd(host)

	s := new(Session)
	if !testing.expect(t, s != nil) {return}
	defer free(s)
	s.a = context.allocator
	ad, code := admit_source(transmute([]u8)string(DYNAMIC_PLAN), false, context.allocator)
	if !testing.expect_value(t, code, "") {return}
	s.admitted = ad // lifetime: released after the pool and the slot
	defer admitted_release(&s.admitted)
	s.plan = admitted_plan(&s.admitted)
	s.head = new(rs.Workspace)
	if !testing.expect(t, s.head != nil) {return}
	defer free(s.head)
	s.identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 2}}
	s.result_ctx = {host_fd = host, device = device, identity = s.identity}

	batch, join, shape := step_named(s.plan, "batch"), step_named(s.plan, "join"), step_named(s.plan, "shape")
	if !testing.expect(t, batch != max(u32) && join != max(u32) && shape != max(u32)) {return}

	stored: [4096]u8
	stored_n, batched := ds.evaluate({op = .Batch, config = BATCH_CONFIG, input = "null"}, stored[:], context.allocator)
	if !testing.expect_value(t, batched, ds.Reason.None) {return}
	source := stored[:stored_n]
	key := rs.Key{identity = s.identity, ticket = {run_id = 1, serial = 2, step = batch}, attempt = 2}
	ref := ref_of(source)
	if !testing.expect_value(t, stage_result(&s.result_ctx, key, ref, source), st_none()) {return}
	s.head.receipts[1] = {ticket = key.ticket, attempt = key.attempt, disposition = .Success, output = ref}

	defer step_hosts_release(s) // the final wipe of the slot
	pool := new(fr.Effect_Pool)
	if !testing.expect(t, pool != nil) {return}
	defer free(pool)
	defer fr.effect_pool_destroy(pool)
	if !pool_open(t, pool) {return}

	OUTPUTS :: `["done","done"]`
	JOINED :: `{"context":{"origin":"fixture"},"itemCount":2,"items":[{"id":"a"},{"id":"b"}],"selectedCount":2}`
	ticket := fr.Ticket{run_id = 1, serial = 5, step = join}
	slot: ^Data_Slot
	for round in 0 ..< 2 {
		if !testing.expect(t, data_prepare(s, 0, ticket)) {return}
		if round == 0 {slot = s.steps.datas[0]}
		if !testing.expect(t, slot != nil && s.steps.datas[0] == slot) {return}
		testing.expect(t, slot.join && slot.gathered && slot.group == "batch")
		testing.expect_value(t, string(slot.source[:slot.source_n]), string(source))
		if !testing.expect_value(t, slot.n_items, 2) {return}
		testing.expect_value(t, slot.items[0], `[{"id":"a"}]`)
		testing.expect_value(t, slot.items[1], `[{"id":"b"}]`)
		if !run_data_job(t, pool, slot, u32(2 * round + 1), OUTPUTS, JOINED) {return}
		// The worker reads the source; the decode was made in its own copy.
		testing.expect_value(t, string(slot.source[:slot.source_n]), string(source))

		data_gather_cleared = 0
		if !testing.expect(t, data_prepare(s, 0, {run_id = 1, serial = 6, step = shape})) {return}
		testing.expect(t, s.steps.datas[0] == slot)
		expect_gather_gone(t, slot)
		if !run_data_job(t, pool, slot, u32(2 * round + 2), `{"x":1}`, `{"v":1}`) {return}

		if round == 0 {
			// No success of the source precedes serial 1: the gather is refused
			// part way, and the next preparation still wipes its storage.
			testing.expect(t, !data_prepare(s, 0, {run_id = 1, serial = 1, step = join}))
			testing.expect(t, slot.gathered && slot.n_items == 0)
			slot.decoded[0], slot.source[0], slot.out[0] = 's', 's', 's'
			data_gather_cleared = 0
			if !testing.expect(t, data_prepare(s, 0, {run_id = 1, serial = 6, step = shape})) {return}
			expect_gather_gone(t, slot)
		}
	}
}

// The widest wave of ordinary data steps on one slot never wipes gather storage.
@(test)
ordinary_data_preparations_leave_the_gather_buffers_alone :: proc(t: ^testing.T) {
	slot := new(Data_Slot)
	if !testing.expect(t, slot != nil) {return}
	defer free(slot)
	data_gather_cleared = 0
	for round in 0 ..< fr.MAX_DYNAMIC_ITEMS {
		slot.limit, slot.out[0], slot.out[len(slot.out) - 1] = round + 1, 'x', 'x'
		data_slot_reset(slot)
		testing.expect(t, slot.limit == 0 && slot.out[0] == 0 && slot.out[len(slot.out) - 1] == 0)
	}
	testing.expect_value(t, data_gather_cleared, 0)
	expect_clean_slot(t, slot)
}
