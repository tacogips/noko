#+test
#+build darwin
package runhost

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

// Fails one numbered allocation or growth and counts every freed block that
// still holds a synthetic value.
@(private = "file")
Watch :: struct {
	inner:   Fail_Alloc_RH,
	unwiped: int,
}

@(private = "file")
watch_alloc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	w := (^Watch)(data)
	if mode == .Free && old_memory != nil && old_size > 0 &&
	   strings.contains(string((cast([^]u8)old_memory)[:old_size]), "canary") {
		w.unwiped += 1
	}
	return fail_alloc_rh(&w.inner, mode, size, alignment, old_memory, old_size, loc)
}

// An entry step, then two nodes of each kind. The first variable is named twice,
// so it is read once.
@(private = "file")
SECRET_PLAN :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[` +
	`{"id":"s","kind":"literal","text":"hi"},` +
	`{"id":"a","kind":"command","command":{"argv":["/bin/true"],"output":"status","env":[{"name":"X","secret":"NOKO_TEST_B003_ONE"}]}},` +
	`{"id":"b","kind":"command","command":{"argv":["/bin/true"],"output":"status","env":[{"name":"X","secret":"NOKO_TEST_B003_ONE"},{"name":"Y","secret":"NOKO_TEST_B003_TWO"}]}},` +
	`{"id":"c","kind":"container","container":{"command":["true"],"output":"status","env":[{"name":"X","secret":"NOKO_TEST_B003_ONE"}]}},` +
	`{"id":"d","kind":"container","container":{"command":["true"],"output":"status","env":[{"name":"X","secret":"NOKO_TEST_B003_ONE"},{"name":"Y","secret":"NOKO_TEST_B003_TWO"}]}}` +
	`],"steps":[{"id":"s","nodeId":"s"},{"id":"a","nodeId":"a"},{"id":"b","nodeId":"b"},{"id":"c","nodeId":"c"},{"id":"d","nodeId":"d"}],"transitions":[` +
	`{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},` +
	`{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}},` +
	`{"fromStepId":"c","target":{"kind":"local","toStepId":"d"}}]}`

// A refused start returns from step_preflight, so nothing is launched.
@(test)
a_failed_secret_copy_refuses_and_leaves_nothing :: proc(t: ^testing.T) {
	testing.expect(t, os.set_env("NOKO_TEST_B003_ONE", "canary-first-value") == nil)
	testing.expect(t, os.set_env("NOKO_TEST_B003_TWO", "canary-second-value") == nil)
	defer os.unset_env("NOKO_TEST_B003_ONE")
	defer os.unset_env("NOKO_TEST_B003_TWO")
	admitted, code := admit_source(transmute([]u8)string(SECRET_PLAN), false, context.allocator, command = true)
	if !testing.expect_value(t, code, "") {return}
	defer admitted_release(&admitted)
	s, session_err := new(Session)
	if !testing.expect(t, session_err == nil) {return}
	defer free(s)
	out, report_err := new(Report)
	if !testing.expect(t, report_err == nil) {return}
	defer free(out)
	s.admitted = admitted
	s.plan = admitted_plan(&s.admitted)

	for container in ([2]bool{false, true}) {
		// The first pass fails nothing and counts what the owner allocates. Each
		// later pass refuses one of those allocations or growths.
		sites := 0
		for at := 0; at <= sites; at += 1 {
			watch := Watch{inner = {fail_at = at}}
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			track.backing = {procedure = watch_alloc, data = &watch}
			s.a = mem.tracking_allocator(&track)
			out^ = {}
			ok := container_secrets(s, out) if container else command_secrets(s, out)
			if at == 0 {
				sites = watch.inner.count
				// A growth of the list, two names and two values at the least.
				testing.expectf(t, sites >= 5, "%d sites", sites)
				list := s.container.secrets[:] if container else s.command.secrets[:]
				if testing.expect(t, ok && len(list) == 2) {
					testing.expect_value(t, list[0].value, "canary-first-value")
					testing.expect_value(t, list[1].value, "canary-second-value")
				}
			} else {
				testing.expectf(t, watch.inner.count >= at, "fault %d was not reached", at)
				testing.expectf(t, !ok, "fault %d was ignored", at)
				testing.expect_value(t, report_code(out), "out_of_memory")
			}
			if container {container_release(s)} else {command_release(s)}
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			testing.expect_value(t, watch.unwiped, 0)
			mem.tracking_allocator_destroy(&track)
		}
	}

	// The refusal of an unusable value names node and variable only.
	s.a = context.allocator
	testing.expect(t, os.set_env("NOKO_TEST_B003_TWO", "short") == nil)
	for container in ([2]bool{false, true}) {
		out^ = {}
		testing.expect(t, !(container_secrets(s, out) if container else command_secrets(s, out)))
		testing.expect_value(t, report_code(out), "secret_invalid")
		testing.expect_value(t, string(out.command.node[:out.command.node_len]), "d" if container else "b")
		testing.expect_value(t, string(out.command.name[:out.command.name_len]), "NOKO_TEST_B003_TWO")
		if container {container_release(s)} else {command_release(s)}
	}
}
