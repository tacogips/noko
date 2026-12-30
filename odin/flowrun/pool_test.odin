#+test
#+build darwin
package flowrun

// Pool authority isolation: each begun job carries its own grant copy, so
// beginning a second effect (even with a different grant) must not change
// the authority the first live worker reads. The executable is /bin/false,
// so each worker terminates promptly with no protocol success; the test
// only inspects the per-job grant bindings and then drains the pool.

import "base:intrinsics"
import "core:sync"
import "core:testing"
import "core:os"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:strconv"
import "core:sys/posix"

snapshot_fail_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
snapshot_owns_bytes_and_reports_allocation_failure :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "flowrun-snapshot-", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer os.remove_all(root)
	path := fmt.tprintf("%s/input", root)
	if !testing.expect(t, os.write_entire_file_from_string(path, "snapshot bytes") == nil) { return }
	for snapshot in ([?]Snapshot{
		darwin_snapshot_plain(nil, path, context.allocator),
		darwin_snapshot_strict(nil, path, context.allocator),
		native_snapshot(path, context.allocator),
	}) {
		testing.expect(t, snapshot.status == .Ok && string(snapshot.bytes) == "snapshot bytes" && snapshot.backing != nil)
		if snapshot.backing != nil { delete(snapshot.backing, context.allocator) }
	}
	bad_path := fmt.tprintf("%s\x00/ignored", path)
	for snapshot in ([?]Snapshot{
		darwin_snapshot_plain(nil, bad_path, context.allocator),
		darwin_snapshot_strict(nil, bad_path, context.allocator),
		native_snapshot(bad_path, context.allocator),
	}) {
		testing.expect(t, snapshot.status == .Io && snapshot.backing == nil && snapshot.bytes == nil)
		if snapshot.backing != nil { delete(snapshot.backing, context.allocator) }
	}
	fail := mem.Allocator{procedure = snapshot_fail_allocator}
	for snapshot in ([?]Snapshot{
		darwin_snapshot_plain(nil, path, fail),
		darwin_snapshot_strict(nil, path, fail),
		native_snapshot(path, fail),
	}) {
		testing.expect(t, snapshot.status == .Out_Of_Memory && snapshot.backing == nil && snapshot.bytes == nil)
	}
}

@(test)
boot_uuid_rejects_non_hex :: proc(t: ^testing.T) {
	uuid, ok := decode_boot_uuid(transmute([]u8) string("00112233-4455-6677-8899-aAbBcCdDeEfF"))
	expected := [16]u8{0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff}
	testing.expect(t, ok && uuid == expected)
	terminated, terminated_ok := decode_boot_uuid(transmute([]u8) string("00112233-4455-6677-8899-aAbBcCdDeEfF\x00"))
	testing.expect(t, terminated_ok && terminated == expected)
	bad, valid := decode_boot_uuid(transmute([]u8) string("00112233-4455-6677-8899-aAbBcCdDeEfG"))
	testing.expect(t, !valid && bad == ([16]u8{}))
	for input in ([?]string{"00112233-4455-6677-8899-aAbBcCdDeEf", "00112233-4455-6677-8899-aAbBcCdDeEfF0"}) {
		decoded, accepted := decode_boot_uuid(transmute([]u8) input)
		testing.expect(t, !accepted && decoded == ([16]u8{}))
	}
}

@(test)
pool_per_job_grant_isolation :: proc(t: ^testing.T) {
	a := context.allocator
	pool, perr := new(Effect_Pool, a)
	testing.expect(t, perr == nil && pool != nil)
	if pool == nil {
		return
	}
	defer {
		effect_pool_destroy(pool)
		free(pool, a)
	}
	testing.expect(t, effect_pool_create(pool, a, 9, native_now_ms(), 60000))
	testing.expect(t, pool.rn.grant == nil)

	ga := Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "model-a"}
	gb := Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "model-b"}
	effa := Effect{
		ticket = {run_id = 9, serial = 1},
		kind = .Agent, step_id = "a", node_id = "ag", input = "one",
	}
	effb := Effect{
		ticket = {run_id = 9, serial = 2, item = 1},
		kind = .Agent, step_id = "a", node_id = "ag", input = "two",
	}
	job_a, started_a := effect_pool_begin(pool, effa, &ga)
	testing.expect(t, started_a && job_a != nil)
	job_b, started_b := effect_pool_begin(pool, effb, &gb)
	testing.expect(t, started_b && job_b != nil)
	if job_a != nil && job_b != nil {
		testing.expect(t, job_a != job_b)
		testing.expect(t, job_a.grant != nil && job_b.grant != nil)
		testing.expect(t, job_a.grant != job_b.grant)
		if job_a.grant != nil {
			testing.expect(t, job_a.grant.model == "model-a")
			testing.expect(t, job_a.grant.executable == "/bin/false")
		}
		if job_b.grant != nil {
			testing.expect(t, job_b.grant.model == "model-b")
		}
	}
	// The shared Runner authority must stay unset: jobs carry their own.
	testing.expect(t, pool.rn.grant == nil)
	effect_pool_request_stop(pool)
	effect_pool_drain(pool)
}

pool_test_clock :: proc(ctx: rawptr) -> u64 { return 100 }

@(test)
agent_worker_rejects_missing_authority :: proc(t: ^testing.T) {
	valid := Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "model"}
	owner, err := new(Runner)
	testing.expect(t, err == nil && owner != nil)
	if owner == nil { return }
	defer free(owner)
	owner.host.now_ms = pool_test_clock
	owner.start_ms = 100
	owner.budget_ms = 10
	missing_owner: Job
	rec := Agent_Rec{job = &missing_owner, grant = &valid}
	agent_job_run(&rec)
	testing.expect(t, sync.atomic_load(&missing_owner.done) == 1 && missing_owner.status == .Internal && missing_owner.n == 0)

	no_clock, clock_err := new(Runner)
	testing.expect(t, clock_err == nil && no_clock != nil)
	if no_clock == nil { return }
	defer free(no_clock)
	missing_clock := Job{owner = no_clock}
	rec = Agent_Rec{job = &missing_clock, grant = &valid}
	agent_job_run(&rec)
	testing.expect(t, sync.atomic_load(&missing_clock.done) == 1 && missing_clock.status == .Internal && missing_clock.n == 0)

	for invalid in ([?]Grant{
		{executable = "relative", working_dir = "/tmp", home = "/tmp", model = "model"},
		{executable = "/bin/false\x00bad", working_dir = "/tmp", home = "/tmp", model = "model"},
		{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "bad\x00model"},
	}) {
		job := Job{owner = owner}
		g := invalid
		rec = Agent_Rec{job = &job, grant = &g}
		agent_job_run(&rec)
		testing.expect(t, sync.atomic_load(&job.done) == 1 && job.status == .Internal && job.n == 0)
	}
	sync.atomic_store(&owner.stop, 1)
	cancelled := Job{owner = owner}
	rec = Agent_Rec{job = &cancelled, grant = &valid}
	agent_job_run(&rec)
	testing.expect(t, sync.atomic_load(&cancelled.done) == 1 && cancelled.status == .Cancelled && cancelled.n == 0)
	sync.atomic_store(&owner.stop, 0)
	owner.start_ms = 90
	expired := Job{owner = owner}
	rec = Agent_Rec{job = &expired, grant = &valid}
	agent_job_run(&rec)
	testing.expect(t, sync.atomic_load(&expired.done) == 1 && expired.status == .Timed_Out && expired.n == 0)
}

Worker_Publication :: struct {
	count: int,
	status: Status,
	n: int,
	bytes: [MAX_TEXT_BYTES]u8,
}

worker_test_complete :: proc(ctx: rawptr, status: Status, data: []u8) {
	p := (^Worker_Publication)(ctx)
	p.count += 1
	p.status = status
	p.n = len(data)
	if len(data) <= len(p.bytes) { copy(p.bytes[:], data) }
}

@(test)
worker_thread_publishes_failure_after_dispatch :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "flowrun-worker-", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer os.remove_all(root)
	exe := fmt.tprintf("%s/worker", root)
	marker := fmt.tprintf("%s/launched", root)
	// A worker must receive the request before returning a terminal outcome.
	script := "#!/bin/sh\n/bin/cat >/dev/null || exit 8\nprintf launched > \"$HOME/launched\"\nexit 7\n"
	if !testing.expect(t, os.write_entire_file_from_string(exe, script, {.Read_User, .Write_User, .Execute_User}) == nil) { return }
	owner, alloc_err := new(Runner)
	if !testing.expect(t, alloc_err == nil && owner != nil) { return }
	defer free(owner)
	owner.host.now_ms = pool_test_clock
	owner.run_id = 1
	owner.start_ms = 100
	owner.budget_ms = 10000
	grant := Grant{executable = exe, working_dir = root, home = root, model = "model"}
	job := Job{owner = owner}
	publication: Worker_Publication
	rec := Agent_Rec{job = &job, effect = {step_id = "step", node_id = "node", input = "prompt", ticket = {serial = 1}}, grant = &grant, a = context.allocator, complete = worker_test_complete, ctx = &publication}
	if !testing.expect(t, start_agent_worker(&rec)) { return }
	join_agent_worker(&rec)
	testing.expect(t, rec.handle == nil && publication.count == 1 && publication.status == .Failed && publication.n == 0)
	data, read_err := os.read_entire_file(marker, context.allocator)
	testing.expect(t, read_err == nil && string(data) == "launched")
	if data != nil { delete(data) }
	// A successful worker consumes the request before emitting its result.
	success := fmt.tprintf("%s%s%s%s%s", `#!/bin/sh
IFS= read -r request || exit 8
# Keep trailing newlines visible to the comparison.
remaining=$(/bin/cat && printf '.') || exit 8
[ "$request" = '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"prompt"}]}}' ] || exit 9
[ "$remaining" = . ] || exit 9
printf '%s\n' '{"type":"system","subtype":"init","session_id":"sess-1","model":"`, grant.model, `"}'
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"session_id":"sess-1","result":"callback bytes","total_cost_usd":0.5,"usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5,"output_tokens":2},"modelUsage":{"`, grant.model, `":{"contextWindow":200000}},"stop_reason":"end_turn"}'
`)
	if !testing.expect(t, os.write_entire_file_from_string(exe, success, {.Read_User, .Write_User, .Execute_User}) == nil) { return }
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	publication = {}
	rec.a = mem.tracking_allocator(&track)
	if !testing.expect(t, start_agent_worker(&rec)) { return }
	join_agent_worker(&rec)
	testing.expect(t, rec.handle == nil && publication.count == 1 && publication.status == .Ok && string(publication.bytes[:publication.n]) == "callback bytes")
	testing.expect(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0)
}

@(test)
pool_deadline_and_invalid_grant_never_launch :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "flowrun-deadline-", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer os.remove_all(root)
	exe := fmt.tprintf("%s/worker", root)
	marker := fmt.tprintf("%s/launched", root)
	if !testing.expect(t, os.write_entire_file_from_string(exe, "#!/bin/sh\nprintf launched > \"$HOME/launched\"\n", {.Read_User, .Write_User, .Execute_User}) == nil) { return }
	pool, alloc_err := new(Effect_Pool)
	if !testing.expect(t, alloc_err == nil && pool != nil) { return }
	defer free(pool)
	if !testing.expect(t, effect_pool_create(pool, context.allocator, 1, 90, 10, pool_test_clock)) { return }
	defer effect_pool_destroy(pool)
	eff := Effect{kind = .Agent, step_id = "step", node_id = "node", input = "prompt", ticket = {run_id = 1, serial = 1}}
	invalid := Grant{executable = "relative", working_dir = root, home = root, model = "model"}
	_, accepted := effect_pool_begin(pool, eff, &invalid)
	testing.expect(t, !accepted)
	grant := Grant{executable = exe, working_dir = root, home = root, model = "model"}
	job, started := effect_pool_begin(pool, eff, &grant)
	if !testing.expect(t, started && job != nil) { return }
	effect_pool_join(pool, job)
	testing.expect(t, job.handle == nil && sync.atomic_load(&job.done) == 1 && job.status == .Timed_Out && job.n == 0)
	data, exists := os.read_entire_file(marker, context.allocator)
	testing.expect(t, exists != nil)
	if data != nil { delete(data) }
}

pool_expect_result :: proc(t: ^testing.T, job: ^Job, text, prompt: string) {
 parts := strings.split(string(job.out[:job.n]), "|", context.temp_allocator)
 if !testing.expect(t, len(parts) == 3) { return }
 testing.expect(t, parts[0] == text && parts[1] == prompt)
 pid, ok := strconv.parse_int(parts[2], 10)
 if !testing.expect(t, ok && pid > 1 && pid <= 2147483647) { return }
 testing.expect(t, posix.kill(posix.pid_t(pid), .NONE) == .FAIL && posix.get_errno() == .ESRCH)
}

@(test)
pool_success_order_and_slot_reuse :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "flowrun-success-", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer os.remove_all(root)
	exe := fmt.tprintf("%s/worker", root)
	script := `#!/bin/sh
case "$*" in *model-a*) text=alpha;; *model-b*) text=beta;; *) exit 8;; esac
request=$(/bin/cat)
case "$request" in
  '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"first prompt"}]}}') prompt='first prompt';;
  '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"second prompt"}]}}') prompt='second prompt';;
  *) exit 9;;
esac
printf '%s\n' '{"type":"system","subtype":"init","session_id":"sess-1","model":"claude-test-1"}'
printf '{"type":"result","subtype":"success","is_error":false,"session_id":"sess-1","result":"%s","total_cost_usd":0.5,"usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5,"output_tokens":2},"modelUsage":{"claude-test-1":{"contextWindow":200000}},"stop_reason":"end_turn"}\n' "$text|$prompt|$$"
`
	if !testing.expect(t, os.write_entire_file_from_string(exe, script, {.Read_User, .Write_User, .Execute_User}) == nil) { return }
	pool, alloc_err := new(Effect_Pool)
	if !testing.expect(t, alloc_err == nil && pool != nil) { return }
	defer free(pool)
	if !testing.expect(t, effect_pool_create(pool, context.allocator, 9, native_now_ms(), 60000)) { return }
	defer effect_pool_destroy(pool)
	ga := Grant{executable = exe, working_dir = root, home = root, model = "model-a"}
	gb := Grant{executable = exe, working_dir = root, home = root, model = "model-b"}
	a := Effect{kind = .Agent, step_id = "step", node_id = "node", input = "first prompt", ticket = {run_id = 9, serial = 1, item = 1}}
	b := Effect{kind = .Agent, step_id = "step", node_id = "node", input = "second prompt", ticket = {run_id = 9, serial = 2, item = 0}}
	ja, oka := effect_pool_begin(pool, a, &ga)
	jb, okb := effect_pool_begin(pool, b, &gb)
	if !testing.expect(t, oka && okb && ja != nil && jb != nil) { return }
	// Wait for both completions before checking the deterministic tie-break.
	for _ in 0..<1000 {
		if intrinsics.atomic_load_explicit(&ja.done, .Acquire) == 1 && intrinsics.atomic_load_explicit(&jb.done, .Acquire) == 1 { break }
		native_wait_ms(10)
	}
	if !testing.expect(t, intrinsics.atomic_load_explicit(&ja.done, .Acquire) == 1 && intrinsics.atomic_load_explicit(&jb.done, .Acquire) == 1) { return }
	testing.expect(t, effect_pool_take_ready(pool) == jb)
	effect_pool_join(pool, jb)
	testing.expect(t, jb.status == .Ok && jb.eff.ticket.serial == 2)
	pool_expect_result(t, jb, "beta", "second prompt")
	testing.expect(t, effect_pool_take_ready(pool) == ja)
	effect_pool_join(pool, ja)
	testing.expect(t, ja.status == .Ok && ja.eff.ticket.serial == 1)
	pool_expect_result(t, ja, "alpha", "first prompt")
	jc, okc := effect_pool_begin(pool, b, &gb)
	if !testing.expect(t, okc && jc == ja) { return }
	effect_pool_join(pool, jc)
	testing.expect(t, jc.status == .Ok && jc.eff.ticket.serial == 2)
	pool_expect_result(t, jc, "beta", "second prompt")
}

@(private = "file")
refuse_thread :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// The two owners of a worker test, both or neither.
@(private = "file")
worker_pair :: proc(a: mem.Allocator) -> (owner: ^Runner, job: ^Job, ok: bool) {
	first, first_err := new(Runner, a)
	if first_err != nil {return}
	second, second_err := new(Job, a)
	if second_err != nil {
		free(first, a)
		return
	}
	return first, second, true
}

@(test)
a_worker_fixture_is_whole_or_absent :: proc(t: ^testing.T) {
	for at in 1 ..= 2 {
		fa := Fail_Alloc{fail_at = at}
		owner, job, ok := worker_pair({procedure = fail_alloc_proc, data = &fa})
		testing.expectf(t, !ok && owner == nil && job == nil, "allocation %d: a partial pair", at)
		testing.expectf(t, fa.live == 0 && fa.count == at, "allocation %d: %d live", at, fa.live)
	}
	fa := Fail_Alloc{}
	a := mem.Allocator{procedure = fail_alloc_proc, data = &fa}
	owner, job, ok := worker_pair(a)
	if !testing.expect(t, ok && fa.live == 2) {return}
	free(owner, a)
	free(job, a)
	testing.expect_value(t, fa.live, 0)
}

@(private = "file")
Entry_Probe :: struct {
	runs: int, // written by one worker at a time, read after its join
	wait: bool, // stay until the attempt is told to stop
}

@(private = "file")
entry_work :: proc(ctx: rawptr, job: ^Job) {
	p := (^Entry_Probe)(ctx)
	p.runs += 1
	for p.wait && !job_cancelled(job) {native_wait_ms(1)}
	if p.wait {
		job_command_stopped(job)
		return
	}
	job_command_done(job, nil, false)
}

// The pool's entry: a refused start owes no join, a worker may publish before
// its handle is stored, and a joined slot starts again.
@(test)
a_pool_worker_is_started_and_joined_once :: proc(t: ^testing.T) {
	owner, job, made := worker_pair(context.allocator)
	if !testing.expect(t, made, "fixture allocation") {return}
	defer {
		free(owner)
		free(job)
	}
	owner.host.now_ms = pool_test_clock
	probe: Entry_Probe
	rc := Real_Ctx{a = context.allocator}
	ready := Job{owner = owner, used = true, eff = {kind = .Command}, command = {ctx = &probe, run = entry_work}}

	job^ = ready
	started: bool
	{
		context.allocator = mem.Allocator{procedure = refuse_thread}
		started = host_start(&rc, job)
	}
	testing.expect(t, !started && job.handle == nil && probe.runs == 0)
	host_join(&rc, job)

	for round in 1 ..= 3 {
		job^ = ready
		if !testing.expect(t, host_start(&rc, job)) {return}
		host_join(&rc, job)
		testing.expect(t, job.handle == nil && sync.atomic_load(&job.done) == 1 && probe.runs == round)
		host_join(&rc, job) // nothing left to join
	}

	probe.wait = true
	job^ = ready
	if !testing.expect(t, host_start(&rc, job)) {return}
	signal_stop(owner)
	host_join(&rc, job)
	testing.expect(t, job.handle == nil && job.status == .Cancelled && probe.runs == 4)
}

@(private = "file")
Entry_Count :: struct {
	calls:  int, // written by the worker, read after its join
	status: Status,
}

@(private = "file")
entry_complete :: proc(ctx: rawptr, status: Status, data: []u8) {
	c := (^Entry_Count)(ctx)
	c.calls += 1
	c.status = status
}

// The bridge's entry, over paths that never launch a process.
@(test)
an_agent_worker_is_started_and_joined_once :: proc(t: ^testing.T) {
	owner, job, made := worker_pair(context.allocator)
	if !testing.expect(t, made, "fixture allocation") {return}
	defer {
		free(owner)
		free(job)
	}
	grant := Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp", model = "model"}
	seen: Entry_Count
	job^ = Job{owner = owner}
	rec := Agent_Rec{job = job, grant = &grant, a = context.allocator, complete = entry_complete, ctx = &seen}

	started: bool
	{
		context.allocator = mem.Allocator{procedure = refuse_thread}
		started = start_agent_worker(&rec)
	}
	testing.expect(t, !started && rec.handle == nil && seen.calls == 0)
	join_agent_worker(&rec)

	// Without a clock the worker ends at once; with a stopped owner it is
	// cancelled. Each start publishes once, and nothing arrives after the join.
	for round in 1 ..= 3 {
		if !testing.expect(t, start_agent_worker(&rec)) {return}
		join_agent_worker(&rec)
		testing.expect(t, rec.handle == nil && seen.calls == round && seen.status == .Internal)
		join_agent_worker(&rec)
	}
	owner.host.now_ms = pool_test_clock
	signal_stop(owner)
	if !testing.expect(t, start_agent_worker(&rec)) {return}
	join_agent_worker(&rec)
	testing.expect(t, rec.handle == nil && seen.calls == 4 && seen.status == .Cancelled)
}
