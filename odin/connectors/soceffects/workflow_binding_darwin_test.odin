#+test
package soc_effects

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
saved_binding_inspects_unused_and_consumed_approval :: proc(t: ^testing.T) {
	parent, found := os.lookup_env_alloc("TMPDIR", context.allocator)
	defer delete(parent)
	if !testing.expect(t, found && len(parent) > 0 && parent[0] == '/') {return}
	path, err := os.make_directory_temp(parent, "social-binding-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(path)
	defer testing.expect(t, os.remove_all(path) == nil)
	spelling, alloc_err := strings.clone_to_cstring(path, context.allocator)
	if !testing.expect(t, alloc_err == nil) {return}
	defer delete(spelling)
	dir := posix.open(spelling, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	// The intent store accepts only an owner-private directory.
	if !testing.expect(t, posix.fchmod(dir, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	key := Digest{0 = 91}
	clock: i64 = 1000
	ctx := Context{
		user = &clock, dir = dir, key = &key, deadline = time.tick_add(time.tick_now(), 30*time.Second),
		live = proc(_: rawptr) -> bool {return true},
		authorize = proc(_: rawptr, request: Authorization) -> bool {
			return request.access.family == .X && request.access.operation == 1
		},
		wall_seconds = proc(user: rawptr) -> i64 {return (^i64)(user)^},
		// Consume a real approval and stop before any wire can be built.
		fault = proc(_: rawptr, point: Fault, _: u32) -> bool {return point != .After_Consume},
	}
	phases := [1]Phase{{mode = .Exact, wire = {0 = 1}, reply = {0 = 2}}}
	plan := Plan{
		access = {.X, 1, {0 = 1}, {0 = 2}, {0 = 3}},
		resource = {0 = 4}, action = {0 = 5}, operands = {0 = 6}, preview = {0 = 7}, phases = phases[:],
		materialize = proc(_: rawptr, _: u32, _: Phase, _: ^Outcome, _: mem.Allocator) -> (Wire, bool) {
			return {}, false
		},
		match = proc(_: rawptr, _: u32, _: Phase, _: ^Wire, _: ^Response, _: mem.Allocator) -> Receipt {
			return {}
		},
	}
	approval, issued := issue(&ctx, &plan)
	if !testing.expect_value(t, issued, Category.Complete) {return}
	identity, fresh := check_workflow_binding(&ctx, &plan, approval, {}, true)
	before, live := check_workflow_binding(&ctx, &plan, approval, {}, false)
	if !testing.expect(t, fresh && live && identity != {} && before == identity) {return}
	launch := Digest{0 = 8}
	_, stopped := execute(&ctx, &plan, approval, launch, nil, context.allocator)
	if !testing.expect_value(t, stopped.category, Category.Unknown) {return}
	clock += APPROVAL_SECONDS
	after, reopened := check_workflow_binding(&ctx, &plan, approval, {}, false)
	testing.expect(t, reopened && after == identity)
	_, unused := check_workflow_binding(&ctx, &plan, approval, {}, true)
	_, wrong_launch := check_workflow_binding(&ctx, &plan, approval, {0 = 9}, false)
	testing.expect(t, !unused && !wrong_launch)
	plan.operands[0] += 1
	_, replaced := check_workflow_binding(&ctx, &plan, approval, launch, false)
	testing.expect(t, !replaced)
}
