#+test
// Host injection checks of the production host with deterministic barriers.
// These are not unmodified CLI evidence. NR_FIXTURE names an existing private
// canonical directory.
package single_node_native

import fr "../../../odin/flowrun"
import host "../../../odin/noderun/host"
import runhost "../../../odin/runhost"
import "core:c/libc"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

Phase :: enum {None, Prepare, Admit, Terminal}
Event :: struct {tag: u8, id: u64, phase: Phase}
Log :: struct {events: [32]Event, n: int}

Seen :: struct {
	out, err:   [dynamic]u8,
	broken:     bool,
	action:     enum {None, Remove_Source, Replace_Source, Cancel_Before, Cancel_After, Lose_Receipt, Change_Receipt},
	created:    int,
	after:      int,
	root:       string,
	id:         u64,
	expect_id:  u64,
	tag:        u8,
	active:     bool,
	bad:        bool,
	phase:      Phase,
	prepares:   int,
	log:        ^Log,
}

capture :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	s := (^Seen)(ctx)
	if !s.active {s.bad = true; return false}
	if stream == .Out && s.broken {return false}
	target := &s.out if stream == .Out else &s.err
	n, err := append(target, data)
	if err != nil || n != len(data) {s.bad = true; return false}
	return true
}

cpath :: proc(parts: ..string) -> cstring {
	text, err := strings.concatenate(parts, context.temp_allocator)
	if err != nil || strings.contains(text, "\x00") {return nil}
	path, copy_err := strings.clone_to_cstring(text, context.temp_allocator)
	return path if copy_err == nil else nil
}

hex_id :: proc(id: u64, out: ^[16]u8) -> string {
	digits := "0123456789abcdef"
	for i in 0 ..< 16 {
		out[i] = digits[(id >> uint(60 - 4 * i)) & 15]
	}
	return string(out[:])
}

observe :: proc(s: ^Seen, tag: u8, phase: Phase) {
	if !s.active || s.tag != tag || int(phase) != int(s.phase)+1 || s.id == 0 ||
	   (s.expect_id != 0 && s.id != s.expect_id) {
		s.bad = true
		return
	}
	s.phase = phase
	if log := s.log; log != nil {
		if log.n >= len(log.events) {s.bad = true; return}
		log.events[log.n] = {tag, s.id, phase}
		log.n += 1
	}
}

prepare_seen :: proc(s: ^Seen, tag: u8, source_path, root: string, id: u64) {
	s.id = id
	s.prepares += 1
	if root != s.root || len(source_path) == 0 {s.bad = true}
	observe(s, tag, .Prepare)
	#partial switch s.action {
	case .Remove_Source:
		path := cpath(source_path)
		if path == nil || posix.unlink(path) != .OK {s.bad = true}
	case .Replace_Source:
		path := cpath(source_path)
		if path == nil {s.bad = true; return}
		fd := posix.open(path, {.WRONLY, .TRUNC, .NOFOLLOW})
		if fd >= 0 {
			other := "{}"
			n := posix.write(fd, raw_data(other), uint(len(other)))
			closed := posix.close(fd)
			if n != len(other) || closed != .OK {s.bad = true}
		} else {s.bad = true}
	case .Cancel_Before:
		if libc.raise(libc.SIGINT) != 0 {s.bad = true}
	}
}

admit_seen :: proc(s: ^Seen, tag: u8) {
	observe(s, tag, .Admit)
	s.created += 1
	if s.action == .Cancel_After {
		if libc.raise(libc.SIGINT) != 0 {s.bad = true}
	}
}

finish_seen :: proc(s: ^Seen, tag: u8) {
	observe(s, tag, .Terminal)
	s.after += 1
	id_buf: [16]u8
	path := cpath(s.root, "/h-", hex_id(s.id, &id_buf), "/receipt")
	if path == nil {s.bad = true; return}
	#partial switch s.action {
	case .Lose_Receipt:
		if posix.unlink(path) != .OK {s.bad = true}
	case .Change_Receipt:
		fd := posix.open(path, {.WRONLY, .NOFOLLOW})
		if fd >= 0 {
			junk := "X"
			n := posix.write(fd, raw_data(junk), uint(len(junk)))
			closed := posix.close(fd)
			if n != len(junk) || closed != .OK {s.bad = true}
		} else {s.bad = true}
	}
}

prepared :: proc(ctx: rawptr, source_path, root: string, id: u64) {
	prepare_seen((^Seen)(ctx), 1, source_path, root, id)
}

admitted :: proc(ctx: rawptr) {admit_seen((^Seen)(ctx), 1)}
after_execute :: proc(ctx: rawptr) {finish_seen((^Seen)(ctx), 1)}

prepared_b :: proc(ctx: rawptr, source_path, root: string, id: u64) {
	prepare_seen((^Seen)(ctx), 2, source_path, root, id)
}

admitted_b :: proc(ctx: rawptr) {admit_seen((^Seen)(ctx), 2)}
after_b :: proc(ctx: rawptr) {finish_seen((^Seen)(ctx), 2)}

private_dir :: proc(t: ^testing.T, template: ^[posix.PATH_MAX + 1]u8) -> string {
	base := string(posix.getenv("NR_FIXTURE"))
	suffix :: "/state-XXXXXXXX"
	if !testing.expect(t, len(base) > 0 && len(base) < len(template)-len(suffix)) {return ""}
	n := copy(template[:], base)
	copy(template[n:], suffix)
	if !testing.expect(t, posix.mkdtemp(&template[0]) != nil) {return ""}
	return string(cstring(&template[0]))
}

restore_state :: proc(t: ^testing.T, prior: cstring) {
	if prior == nil {
		testing.expect_value(t, posix.unsetenv("NOKO_STATE_DIR"), posix.result.OK)
	} else {
		testing.expect_value(t, posix.setenv("NOKO_STATE_DIR", prior, true), posix.result.OK)
		delete(prior)
	}
}

use_state :: proc(t: ^testing.T, root: string) -> (cstring, bool) {
	if root == "" {return nil, false}
	old := posix.getenv("NOKO_STATE_DIR")
	prior: cstring
	if old != nil {
		err: mem.Allocator_Error
		prior, err = strings.clone_to_cstring(string(old))
		if !testing.expect(t, err == nil && prior != nil) {return nil, false}
	}
	path := cpath(root)
	if !testing.expect(t, path != nil && posix.setenv("NOKO_STATE_DIR", path, true) == .OK) {
		delete(prior)
		return nil, false
	}
	return prior, true
}

hooks_for :: proc(s: ^Seen) -> host.Hooks {
	if s.tag == 2 {return {ctx = s, prepared = prepared_b, admitted = admitted_b, after_execute = after_b}}
	return {ctx = s, prepared = prepared, admitted = admitted, after_execute = after_execute}
}

invoke_with :: proc(t: ^testing.T, s: ^Seen, tail: []string, a: mem.Allocator, hooks: host.Hooks, loc := #caller_location) -> int {
	clear(&s.out)
	clear(&s.err)
	prepares, creates, after := s.prepares, s.created, s.after
	s.active, s.phase, s.expect_id, s.id = true, .None, hooks.fixed_id, 0
	// lifetime: each bundle borrows its live test context until this synchronous call returns.
	code := host.run(.Rrun, tail, {s, capture}, hooks, a)
	s.active = false
	testing.expect(t, !s.bad, "callback delivered outside its invocation or out of order", loc = loc)
	testing.expect_value(t, s.prepares - prepares, 1 if s.phase >= .Prepare else 0, loc = loc)
	testing.expect_value(t, s.created - creates, 1 if s.phase >= .Admit else 0, loc = loc)
	testing.expect_value(t, s.after - after, 1 if s.phase == .Terminal else 0, loc = loc)
	if code == 0 {
		testing.expect_value(t, s.phase, .Terminal if hooks.after_execute != nil else .Admit, loc = loc)
	}
	return code
}

invoke :: proc(t: ^testing.T, s: ^Seen, tail: []string, a: mem.Allocator, fixed: u64 = 0, loc := #caller_location) -> int {
	hooks := hooks_for(s)
	hooks.fixed_id = fixed
	return invoke_with(t, s, tail, a, hooks, loc)
}

destroy :: proc(s: ^Seen) {
	delete(s.out)
	delete(s.err)
}

saved :: proc(root: string, id: u64) -> bool {
	_, reason := runhost.session_read(root, id)
	return reason == .None
}

@(test)
barriers_keep_zero_or_one_create_and_recover :: proc(t: ^testing.T) {
	template: [posix.PATH_MAX + 1]u8
	root := private_dir(t, &template)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	prior, installed := use_state(t, root)
	if !installed {return}
	defer restore_state(t, prior)
	s := Seen{root = root, tag = 1}
	defer destroy(&s)
	tail := []string{"pass", "--variables", `{"k":[1,2]}`}

	for action in ([?]type_of(s.action){.Remove_Source, .Replace_Source, .Cancel_Before}) {
		s.action, s.created = action, 0
		code := invoke(t, &s, tail, context.allocator)

		testing.expect_value(t, code, 1)
		testing.expect_value(t, len(s.out), 0)
		testing.expect_value(t, s.created, 0)
		testing.expect_value(t, s.phase, Phase.Prepare)
		testing.expect(t, !saved(root, s.id))
		if action == .Cancel_Before {
			testing.expect_value(t, string(s.err[:]), "node execution cancelled\n")
		}
	}

	s.action, s.created = .Cancel_After, 0
	testing.expect_value(t, invoke(t, &s, tail, context.allocator), 1)
	testing.expect_value(t, s.created, 1)
	testing.expect(t, string(s.out[:]) == "" || string(s.out[:]) == "null\n")

	for action in ([?]type_of(s.action){.Lose_Receipt, .Change_Receipt}) {
		s.action, s.created = action, 0
		testing.expect_value(t, invoke(t, &s, tail, context.allocator), 1)
		testing.expect_value(t, len(s.out), 0)
		testing.expect_value(t, s.created, 1)
	}

	// Fresh invocations recover with a fresh ID. A collision creates nothing.
	s.action, s.created = .None, 0
	testing.expect_value(t, invoke(t, &s, tail, context.allocator, 4242), 0)
	testing.expect_value(t, string(s.out[:]), "{\"k\":[1,2]}\n")
	before, reason := runhost.session_read(root, 4242)
	testing.expect(t, reason == .None)
	s.created = 0
	testing.expect_value(t, invoke(t, &s, tail, context.allocator, 4242), 1)
	testing.expect_value(t, string(s.err[:]), "node storage unavailable\n")
	testing.expect_value(t, s.created, 0)
	testing.expect_value(t, s.phase, Phase.None)
	after, again := runhost.session_read(root, 4242)
	testing.expect(t, again == .None && after == before)

	s.broken, s.created = true, 0
	testing.expect_value(t, invoke(t, &s, tail, context.allocator), 1)

	testing.expect_value(t, string(s.err[:]), "writing the result failed\n")
	testing.expect_value(t, s.created, 1)

	interleave(t, root)
	grant_free_entry_rejects_other_authority(t, root)
}

Seen_Snapshot :: struct {
	prepares, creates, terminal: int,
	id: u64,
	phase: Phase,
	receipt: runhost.Receipt_Data,
	has_receipt: bool,
	out, err: [256]u8,
	out_n, err_n: int,
}

snapshot :: proc(t: ^testing.T, s: ^Seen) -> Seen_Snapshot {
	result := Seen_Snapshot{prepares = s.prepares, creates = s.created, terminal = s.after, id = s.id, phase = s.phase}
	testing.expect(t, !s.active && !s.bad && len(s.out) <= len(result.out) && len(s.err) <= len(result.err))
	result.out_n = copy(result.out[:], s.out[:])
	result.err_n = copy(result.err[:], s.err[:])
	if s.id != 0 {
		receipt, reason := runhost.session_read(s.root, s.id)
		if reason == .None {result.receipt, result.has_receipt = receipt, true}
	}
	return result
}

interleave :: proc(t: ^testing.T, root: string) {
	log: Log
	a := Seen{root = root, tag = 1, log = &log}
	b := Seen{root = root, tag = 2, log = &log}
	defer destroy(&a)
	defer destroy(&b)
	hooks := [2]host.Hooks{hooks_for(&a), hooks_for(&b)}
	owners := [2]^Seen{&a, &b}
	tails := [2][]string{{"pass", "--variables", `{"a":1}`}, {"pass", "--variables", `{"b":2}`}}
	want := [2]string{"{\"a\":1}\n", "{\"b\":2}\n"}
	// Both hook bundles stay live through denial, recovery and the missing terminal hook.
	Step :: struct {owner: int, id: u64, deny, omit: bool}
	for step in ([?]Step{
		{0, 4401, false, false}, {1, 4402, true, false}, {0, 4403, false, false},
		{1, 4402, false, false}, {0, 4404, true, false}, {1, 4405, false, true},
		{0, 4404, false, false},
	}) {
		s, inactive := owners[step.owner], owners[1-step.owner]
		before, other := snapshot(t, s), snapshot(t, inactive)
		at := log.n
		s.action = .Cancel_Before if step.deny else .None
		h := hooks[step.owner]
		h.fixed_id = step.id
		if step.omit {h.after_execute = nil}
		code := invoke_with(t, s, tails[step.owner], context.allocator, h)
		testing.expect_value(t, code, 1 if step.deny else 0)
		testing.expect_value(t, snapshot(t, inactive), other)
		active := snapshot(t, s)
		testing.expect(t, active.has_receipt == !step.deny)
		testing.expect_value(t, active.id, step.id)
		testing.expect_value(t, active.prepares - before.prepares, 1)
		testing.expect_value(t, active.creates - before.creates, 0 if step.deny else 1)
		testing.expect_value(t, active.terminal - before.terminal, 0 if step.deny || step.omit else 1)
		testing.expect_value(t, string(s.out[:]), "" if step.deny else want[step.owner])
		expected := 1 if step.deny else 2 if step.omit else 3
		testing.expect_value(t, log.n-at, expected)
		for i in 0 ..< min(log.n-at, expected) {
			testing.expect_value(t, log.events[at+i], Event{s.tag, step.id, Phase(i+1)})
		}
	}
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
	template: [posix.PATH_MAX + 1]u8
	root := private_dir(t, &template)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	prior, installed := use_state(t, root)
	if !installed {return}
	defer restore_state(t, prior)
	s := Seen{root = root, tag = 1}
	defer destroy(&s)
	tail := []string{"pass", "--variables", `{"b":2,"a":1}`}
	for limit in 0 ..< 2000 {
		f := Failing{context.allocator, limit}
		code := invoke(t, &s, tail, {failing_proc, &f}, 50_000 + u64(limit))

		free_all(context.temp_allocator)
		if code == 0 {
			testing.expect(t, limit > 0)
			testing.expect_value(t, string(s.out[:]), "{\"a\":1,\"b\":2}\n")
			// A second context that is refused early leaves the first untouched.
			other := Seen{root = root, tag = 2}
			defer destroy(&other)
			prior := snapshot(t, &s)
			refused := Failing{context.allocator, 0}
			testing.expect_value(t, invoke(t, &other, tail, {failing_proc, &refused}), 1)

			testing.expect_value(t, snapshot(t, &s), prior)
			testing.expect_value(t, string(s.out[:]), "{\"a\":1,\"b\":2}\n")
			return
		}
		testing.expect_value(t, code, 1)
		testing.expect(t, string(s.out[:]) == "" || string(s.out[:]) == "null\n")
	}
	testing.expect(t, false, "allocation failure sweep did not finish")
}

grant_free_entry_rejects_other_authority :: proc(t: ^testing.T, root: string) {
	for req in ([3]runhost.Request{
		{op = .Run, root = root, run_id = 303, plugins = true, plugin_dir = root},
		{op = .Run, root = root, run_id = 303, workflows = true, workflow_dir = root},
		{op = .Run, root = root, run_id = 303, commands = true, command_dir = root},
	}) {
		intent := runhost.Launch_Intent{req = req}
		called := false
		report := runhost.standalone_execute(&intent, proc(ctx: rawptr, facts: runhost.Standalone_Facts) -> bool {
			(^bool)(ctx)^ = true
			return true
		}, &called, context.allocator)
		testing.expect(t, !called && !report.started && !report.confirmed && !saved(root, 303))
	}
}
