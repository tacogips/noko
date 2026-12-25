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
