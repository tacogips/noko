#+test
#+build darwin
package sendcli

import workcli "../workcli"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"

@(private = "file")
no_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(private = "file")
never_run :: proc(ctx: rawptr, input: string, out: []u8) -> (int, workcli.Literal_Status) {
	(cast(^bool)ctx)^ = true
	return 0, .Failed
}

// A synthetic private host below TMPDIR. The failed allocation must be a clean
// refusal that runs nothing, writes nothing and releases the host lock.
@(test)
allocation_failure_refuses_without_any_effect :: proc(t: ^testing.T) {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil)
	real: [1024]u8
	testing.expect(t, posix.realpath(base, &real[0]) != nil)
	storage: [1100]u8
	path := fmt.bprintf(storage[:len(storage) - 1], "%s/send-alloc-%d", cstring(&real[0]), posix.getpid())
	name := cstring(&storage[0])
	testing.expect(t, posix.mkdir(name, transmute(posix.mode_t)u16(0o700)) == .OK)
	// rmdir succeeds only on an empty directory.
	defer testing.expect(t, posix.rmdir(name) == .OK)

	ran := false
	q := Request{text = "hello", host = path}
	reply := new(Reply)
	defer free(reply)
	{
		context.allocator = mem.Allocator{procedure = no_memory}
		execute(&q, Hooks{ctx = &ran, runner = never_run}, reply)
	}
	testing.expect_value(t, reply.kind, Kind.Refused)
	testing.expect_value(t, reply.reason, "out_of_memory")
	testing.expect(t, !ran)

	// With memory again the same host is free and holds no enrollment.
	execute(&q, Hooks{ctx = &ran, runner = never_run}, reply)
	testing.expect_value(t, reply.reason, "no_authorization")
	testing.expect(t, !ran)
}
