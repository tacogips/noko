#+build darwin
#+test
package statestephost

import cache "../../cache"
import policy "../../cachepolicy"
import testdir "../../testdir"
import workflowcache "../../workflowcache"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
Short :: struct {
	armed:   bool, // set when the call reached .Cloning
	refused: int,
}

@(private = "file")
refuse_armed :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	s := (^Short)(data)
	if s.armed && mode != .Free && mode != .Free_All {
		s.refused += 1
		return nil, .Out_Of_Memory
	}
	next := context.temp_allocator
	return next.procedure(next.data, mode, size, alignment, old_memory, old_size, loc)
}

// run_cache passes its own allocator to the public call. A response that cannot
// be copied into it must not look like an empty success, and a committed write
// must not count as definitely refused.
@(test)
a_cache_write_without_memory_for_its_answer_is_not_definite :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, made := testdir.make_private("state-cache", context.temp_allocator)
	if !testing.expect_value(t, made, testdir.Made.Ok) {return}
	defer os.remove_all(dir)

	short: Short
	host := workflowcache.Host{store = {root = dir}, workflow_id = "flow"}
	// One second after fetchedAt, so the entry is inside its time to live.
	host.now_ms = proc(_: rawptr) -> i64 {return 1_767_225_601_000}
	host.probe_data = &short
	host.probe = proc(data: rawptr, stage: workflowcache.Stage, _: ^policy.Latch) {
		if stage == .Cloning {(^Short)(data).armed = true}
	}
	request := workflowcache.Request{
		builtin = "noko/cache-put", workflow_id = "flow",
		input = `{"cacheId":"c","key":"k","fetchedAt":"2026-01-01T00:00:00Z","payload":1}`,
	}
	out, handled, err := workflowcache.execute(host, request, mem.Allocator{refuse_armed, &short})
	testing.expect(t, short.armed, "the call did not reach the clone")
	testing.expect(t, short.refused > 0 && handled && out == "")
	testing.expect_value(t, err, cache.Error.Io)
	testing.expect(t, !cache_definite(err))

	// The write committed: it is read, not repeated.
	short = {}
	host.probe = nil
	request.builtin, request.input = "noko/cache-get", `{"cacheId":"c","key":"k"}`
	got, _, get_err := workflowcache.execute(host, request, mem.Allocator{refuse_armed, &short})
	testing.expectf(t, get_err == .None && strings.contains(got, `"status":"hit"`) &&
		strings.contains(got, `"payload":1`), "%v %s", get_err, got)
}
