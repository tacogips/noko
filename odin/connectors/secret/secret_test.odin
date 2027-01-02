#+test
package connector_secret

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
Recorder :: struct {
	backing: runtime.Allocator,
	dirty:   int, // frees whose bytes were not all zero
	frees:   int,
}

@(private = "file")
record_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	r := (^Recorder)(data)
	if mode == .Free {
		r.frees += 1
		for i in 0 ..< old_size {
			if ([^]u8)(old_memory)[i] != 0 {
				r.dirty += 1
				break
			}
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
copies_and_bounds :: proc(t: ^testing.T) {
	source := [3]u8{'a', 'b', 'c'}
	s, ok := make_secret(string(source[:]))
	testing.expect(t, ok)
	source[0] = 'z'
	testing.expect_value(t, expose(s), "abc")
	destroy(&s)
	testing.expect(t, s == nil)
	destroy(&s)
	testing.expect_value(t, expose(s), "")
	_, empty := make_secret("")
	testing.expect(t, !empty)
	long := strings.repeat("x", MAX_BYTES + 1, context.temp_allocator)
	_, too_long := make_secret(long)
	testing.expect(t, !too_long)
	at, at_ok := make_secret(long[:MAX_BYTES])
	testing.expect(t, at_ok)
	testing.expect_value(t, len(expose(at)), MAX_BYTES)
	destroy(&at)
	_, oom := make_secret("abc", mem.nil_allocator())
	testing.expect(t, !oom)
}

@(test)
destroy_zeroes_before_free :: proc(t: ^testing.T) {
	r := Recorder{backing = context.allocator}
	s, ok := make_secret("canary-value", runtime.Allocator{record_proc, &r})
	testing.expect(t, ok)
	destroy(&s)
	testing.expect_value(t, r.frees, 1)
	testing.expect_value(t, r.dirty, 0)
}

@(test)
formatting_shows_no_bytes :: proc(t: ^testing.T) {
	Holder :: struct {
		name:  string,
		value: Secret,
	}
	s, ok := make_secret("canary-formatting")
	testing.expect(t, ok)
	defer destroy(&s)
	out := fmt.tprintf("%v %#v %s %q %x %d", Holder{"n", s}, Holder{"n", s}, s, s, s, s)
	testing.expect(t, !strings.contains(out, "canary"))
	testing.expect(t, visible("a!~"))
	testing.expect(t, !visible("a b"))
	testing.expect(t, !visible("a\n"))
	testing.expect(t, !visible("é"))
}
