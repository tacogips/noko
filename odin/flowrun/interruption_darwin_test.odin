#+test
#+build darwin
package flowrun

import "../adapter"
import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
INTERRUPTION_PEER :: `#!/bin/sh
expect_method() {
    IFS= read -r request || exit 81
    case "$request" in *\"method\":\"$1\"*) ;; *) exit 82;; esac
}
[ "$1" = app-server ] || exit 83
expect_method initialize
printf '%s\n' '{"id":1,"result":{}}'
expect_method initialized
expect_method thread/start
printf '%s\n' '{"id":2,"result":{"thread":{"id":"fixture-thread"},"sandbox":"read-only","approvalPolicy":"never"}}'
expect_method turn/start
printf '%s\n' '{"id":3,"result":{"turn":{"id":"fixture-turn","status":"inProgress"}}}' \
    '{"method":"item/reasoning/textDelta","params":{"threadId":"fixture-thread","turnId":"fixture-turn","itemId":"reasoning","delta":"started"}}'
expect_method turn/interrupt
printf '%s\n' '{"id":4,"result":{}}' \
    '{"method":"turn/completed","params":{"threadId":"fixture-thread","turn":{"id":"fixture-turn","status":"interrupted"}}}'
while IFS= read -r request; do :; done
`

@(test)
joined_watch_interruption_checks_the_real_pool_worker_and_retired_identity :: proc(t: ^testing.T) {
	dir, dir_error := os.make_directory_temp("", "flowrun-interruption-", context.temp_allocator)
	if !testing.expect(t, dir_error == nil) {return}
	defer os.remove_all(dir)
	name := fmt.ctprintf("%s", dir)
	path: [posix.PATH_MAX]u8
	if !testing.expect(t, posix.chmod(name, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	canonical := posix.realpath(name, raw_data(path[:]))
	if !testing.expect(t, canonical != nil) {return}
	root := string(canonical)
	exe, home := fmt.tprintf("%s/peer", root), fmt.tprintf("%s/private", root)
	if !testing.expect(t, create_child(home)) {return}
	if !testing.expect(t, os.write_entire_file_from_string(exe, INTERRUPTION_PEER, {.Read_User, .Write_User, .Execute_User}) == nil) {
		return
	}
	a := context.allocator
	pool, alloc_error := new(Effect_Pool, a)
	if !testing.expect(t, alloc_error == nil && pool != nil) {return}
	defer free(pool, a)
	if !testing.expect(t, effect_pool_create(pool, a, 7, native_now_ms(), 20000)) {return}
	defer effect_pool_destroy(pool)
	g := Grant{route = .Codex, executable = exe, working_dir = root, home = home,
	           model = fmt.tprintf("fixture-%d", posix.getpid()), child_per_dispatch = true, effort_medium = true}
	eff := Effect{kind = .Agent, access = .Read_Only, step_id = "step", node_id = "agent", input = "offline",
	              ticket = {run_id = 7, serial = 1}}
	start := Start_Sink{emit = proc(_: rawptr, _: u64) {}}
	events := Evidence_Sink{emit = proc(_: rawptr, _: u64, _: Event_Class, _: u64) {}}
	hooks := Codex_Steer{
		observe = proc(_: rawptr, _: adapter.Codex_Steer_Binding) {},
		poll = proc(_: rawptr, _: adapter.Codex_Steer_Binding) -> (adapter.Codex_Steer_Command, bool) {
			return {}, false
		},
		result = proc(_: rawptr, _: adapter.Codex_Steer_Binding, _: u32, _: adapter.Codex_Steer_Result) {},
	}
	sibling := eff.ticket
	sibling.item += 1
	retired_token: u64
	for watched in ([2]bool{true, false}) {
		epoch: u64 = 8 if watched else 0
		control := hooks if watched else Codex_Steer{}
		job, ok := effect_pool_begin_evidence(pool, eff, &g, start, events, 10000, control, epoch)
		if !testing.expect(t, ok && job != nil) {return}
		token := job_token(job)
		until := time.tick_now()
		for !job_started(job) && !effect_job_ready(job) && time.tick_since(until) < 3*time.Second {
			time.sleep(time.Millisecond)
		}
		if !testing.expect(t, job_started(job), "peer must reach the live turn") {return}
		testing.expect_value(t, effect_pool_stop_job(pool, job, token, 0), Stop_Result.Applied)
		until = time.tick_now()
		for !effect_job_ready(job) && time.tick_since(until) < 5*time.Second {
			time.sleep(time.Millisecond)
		}
		testing.expect(t, effect_job_ready(job))
		testing.expect(t, !joined_watch_interruption(job, token, epoch, eff.ticket, .Codex))
		effect_pool_join(pool, job)
		testing.expect(t, job.scalars.valid && job.scalars.reason == .Cancelled && job.scalars.turn_ran &&
		                  !job.scalars.turn_completed && job.scalars.cleanup == .Succeeded)
		testing.expect_value(t, joined_watch_interruption(job, token, epoch, eff.ticket, .Codex), watched)
		testing.expect(t, !joined_watch_interruption(job, token, 9, eff.ticket, .Codex))
		testing.expect(t, !joined_watch_interruption(job, token + 1, epoch, eff.ticket, .Codex))
		testing.expect(t, !joined_watch_interruption(job, token, epoch, sibling, .Codex))
		testing.expect(t, !joined_watch_interruption(job, token, epoch, eff.ticket, .Claude_Code))
		if watched {
			retired_token = token
		} else {
			testing.expect(t, !joined_watch_interruption(job, retired_token, 8, eff.ticket, .Codex))
		}
	}
}
