// Host injection checks of the production host with deterministic barriers.
// These are not unmodified CLI evidence. NR_FIXTURE names an existing private
// canonical directory.
package single_node_native

import fr "../../../odin/flowrun"
import host "../../../odin/noderun/host"
import runhost "../../../odin/runhost"
import "core:c/libc"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

Seen :: struct {
	out, err:   [dynamic]u8,
	broken:     bool,
	action:     enum {None, Remove_Source, Replace_Source, Cancel_Before, Cancel_After, Lose_Receipt, Change_Receipt},
	created:    int,
	root:       string,
	id:         u64,
}

capture :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	s := (^Seen)(ctx)
	if stream == .Out {
		if s.broken {
			return false
		}
		append(&s.out, data)
	} else {
		append(&s.err, data)
	}
	return true
}

cpath :: proc(parts: ..string) -> cstring {
	return strings.clone_to_cstring(strings.concatenate(parts, context.temp_allocator), context.temp_allocator)
}

hex_id :: proc(id: u64) -> string {
	out := make([]u8, 16, context.temp_allocator)
	digits := "0123456789abcdef"
	for i in 0 ..< 16 {
		out[i] = digits[(id >> uint(60 - 4 * i)) & 15]
	}
	return string(out)
}

prepared :: proc(ctx: rawptr, source_path: string, root: string, id: u64) {
	s := (^Seen)(ctx)
	s.id = id
	#partial switch s.action {
	case .Remove_Source:
		_ = posix.unlink(cpath(source_path))
	case .Replace_Source:
		fd := posix.open(cpath(source_path), {.WRONLY, .TRUNC, .NOFOLLOW})
		if fd >= 0 {
			other := "{}"
			_ = posix.write(fd, raw_data(other), uint(len(other)))
			posix.close(fd)
		}
	case .Cancel_Before:
		_ = libc.raise(libc.SIGINT)
	}
}

admitted :: proc(ctx: rawptr) {
	s := (^Seen)(ctx)
	s.created += 1
	if s.action == .Cancel_After {
		_ = libc.raise(libc.SIGINT)
	}
}

after_execute :: proc(ctx: rawptr) {
	s := (^Seen)(ctx)
	path := cpath(s.root, "/h-", hex_id(s.id), "/receipt")
	#partial switch s.action {
	case .Lose_Receipt:
		_ = posix.unlink(path)
	case .Change_Receipt:
		fd := posix.open(path, {.WRONLY, .NOFOLLOW})
		if fd >= 0 {
			junk := "X"
			_ = posix.write(fd, raw_data(junk), uint(len(junk)))
			posix.close(fd)
		}
	}
}

private_dir :: proc(t: ^testing.T) -> string {
	base := string(posix.getenv("NR_FIXTURE"))
	testing.expect(t, len(base) > 0, "NR_FIXTURE is required")
	template := make([]u8, 1024, context.temp_allocator)
	n := copy(template, base)
	copy(template[n:], "/state-XXXXXXXX")
	testing.expect(t, posix.mkdtemp(raw_data(template)) != nil)
	// Heap owned. The allocation sweep frees the temp allocator between runs.
	return strings.clone(string(cstring(raw_data(template))))
}

use_state :: proc(root: string) {
	_ = posix.setenv("NOKO_STATE_DIR", cpath(root), true)
}

invoke :: proc(s: ^Seen, tail: []string, a: mem.Allocator, fixed: u64 = 0) -> int {
	clear(&s.out)
	clear(&s.err)
	// lifetime: both fields borrow s for this call only and end together on every
	// exit, so no later invocation can reach a context its caller has released.
	runhost.standalone_after_execute = after_execute
	runhost.standalone_after_execute_ctx = s
	defer {
		runhost.standalone_after_execute = nil
		runhost.standalone_after_execute_ctx = nil
	}
	return host.run(.Rrun, tail, {s, capture}, {ctx = s, fixed_id = fixed, prepared = prepared, admitted = admitted}, a)
}

destroy :: proc(s: ^Seen) {
	delete(s.out)
	delete(s.err)
}

expect_hook_clear :: proc(t: ^testing.T, loc := #caller_location) {
	testing.expect(t, runhost.standalone_after_execute == nil, "the hook outlived its call", loc = loc)
	testing.expect(t, runhost.standalone_after_execute_ctx == nil, "the hook context outlived its call", loc = loc)
}

saved :: proc(root: string, id: u64) -> bool {
	_, reason := runhost.session_read(root, id)
	return reason == .None
}

@(test)
barriers_keep_zero_or_one_create_and_recover :: proc(t: ^testing.T) {
	root := private_dir(t)
	defer delete(root)
	use_state(root)
	s := Seen{root = root}
	defer destroy(&s)
	tail := []string{"pass", "--variables", `{"k":[1,2]}`}

	for action in ([?]type_of(s.action){.Remove_Source, .Replace_Source, .Cancel_Before}) {
		s.action, s.created = action, 0
		code := invoke(&s, tail, context.allocator)
		expect_hook_clear(t)
		testing.expect_value(t, code, 1)
		testing.expect_value(t, len(s.out), 0)
		testing.expect_value(t, s.created, 0)
		testing.expect(t, !saved(root, s.id))
		if action == .Cancel_Before {
			testing.expect_value(t, string(s.err[:]), "node execution cancelled\n")
		}
	}

	s.action, s.created = .Cancel_After, 0
	testing.expect_value(t, invoke(&s, tail, context.allocator), 1)
	testing.expect_value(t, s.created, 1)
	testing.expect(t, string(s.out[:]) == "" || string(s.out[:]) == "null\n")

	for action in ([?]type_of(s.action){.Lose_Receipt, .Change_Receipt}) {
		s.action, s.created = action, 0
		testing.expect_value(t, invoke(&s, tail, context.allocator), 1)
		testing.expect_value(t, len(s.out), 0)
		testing.expect_value(t, s.created, 1)
	}

	// Fresh invocations recover with a fresh ID. A collision creates nothing.
	s.action, s.created = .None, 0
	testing.expect_value(t, invoke(&s, tail, context.allocator, 4242), 0)
	testing.expect_value(t, string(s.out[:]), "{\"k\":[1,2]}\n")
	before, reason := runhost.session_read(root, 4242)
	testing.expect(t, reason == .None)
	s.created = 0
	testing.expect_value(t, invoke(&s, tail, context.allocator, 4242), 1)
	testing.expect_value(t, string(s.err[:]), "node storage unavailable\n")
	testing.expect_value(t, s.created, 0)
	after, again := runhost.session_read(root, 4242)
	testing.expect(t, again == .None && after == before)

	s.broken, s.created = true, 0
	testing.expect_value(t, invoke(&s, tail, context.allocator), 1)
	expect_hook_clear(t)
	testing.expect_value(t, string(s.err[:]), "writing the result failed\n")
	testing.expect_value(t, s.created, 1)

	// Two contexts: an ordinary return, then an early refusal that must not reach
	// the first one.
	first := Seen{root = root}
	defer destroy(&first)
	second := Seen{root = root, action = .Cancel_Before}
	defer destroy(&second)
	testing.expect_value(t, invoke(&first, tail, context.allocator), 0)
	expect_hook_clear(t)
	created, id := first.created, first.id
	output := strings.clone(string(first.out[:]))
	defer delete(output)
	testing.expect_value(t, invoke(&second, tail, context.allocator), 1)
	expect_hook_clear(t)
	testing.expect_value(t, second.created, 0)
	testing.expect(t, first.created == created && first.id == id && string(first.out[:]) == output, "the first context changed")
}

Failing :: struct {
	inner: mem.Allocator,
	left:  int,
}

failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if f.left == 0 {
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old, old_size, loc)
}

// Each allocation through the whole invocation fails once. Every failure
// exits 1 without a successful result. The test runner checks ownership.
@(test)
every_allocation_failure_exits_one :: proc(t: ^testing.T) {
	root := private_dir(t)
	defer delete(root)
	use_state(root)
	s := Seen{root = root}
	defer destroy(&s)
	tail := []string{"pass", "--variables", `{"b":2,"a":1}`}
	for limit in 0 ..< 2000 {
		f := Failing{context.allocator, limit}
		code := invoke(&s, tail, {failing_proc, &f})
		expect_hook_clear(t)
		free_all(context.temp_allocator)
		if code == 0 {
			testing.expect(t, limit > 0)
			testing.expect_value(t, string(s.out[:]), "{\"a\":1,\"b\":2}\n")
			// A second context that is refused early leaves the first untouched.
			other := Seen{root = root}
			defer destroy(&other)
			id := s.id
			refused := Failing{context.allocator, 0}
			testing.expect_value(t, invoke(&other, tail, {failing_proc, &refused}), 1)
			expect_hook_clear(t)
			testing.expect_value(t, s.id, id)
			testing.expect_value(t, string(s.out[:]), "{\"a\":1,\"b\":2}\n")
			return
		}
		testing.expect_value(t, code, 1)
		testing.expect(t, string(s.out[:]) == "" || string(s.out[:]) == "null\n")
	}
	testing.expect(t, false, "allocation failure sweep did not finish")
}
