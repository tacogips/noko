#+test
package workboard

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
Fixture :: struct {
	s:       State,
	a, b:    Topic_ID,
	mine:    Task_ID,
	theirs:  Task_ID,
}

@(private = "file")
fixture :: proc() -> (f: Fixture) {
	f.s = state_init(context.allocator)
	f.a, f.b = T("topic:a"), T("topic:b")
	f.mine = apply(&f.s, f.s.version, Create{topic = f.a, kind = .Task, title = "mine"}).task
	f.theirs = apply(&f.s, f.s.version, Create{topic = f.b, kind = .Task, title = "theirs"}).task
	return
}

@(private = "file")
add :: proc(f: ^Fixture, kind: Target_Kind, target: string) -> Result {
	return apply(&f.s, f.s.version, Add_External{f.a, f.mine, kind, target})
}

@(test)
external_references_are_sorted_separated_and_idempotent :: proc(t: ^testing.T) {
	f := fixture()
	defer state_release(&f.s)
	before := f.s.tasks[find_task(&f.s, f.mine)]
	start := f.s.version
	inputs := []struct {
		kind:   Target_Kind,
		target: string,
	}{{.Note, "zulu"}, {.Drone, "../../etc/x"}, {.Note, "alpha"}, {.Drone, "alpha"}, {.Drone, "Alpha "}}
	for c, i in inputs {
		r := add(&f, c.kind, c.target)
		testing.expect_value(t, r.reason, Reason.None)
		testing.expect(t, r.changed)
		testing.expect_value(t, r.version, start + u64(i) + 1)
	}
	got := externals_of(&f.s, f.mine)
	testing.expect_value(t, len(got), 5)
	want := []External {
		{f.mine, .Drone, "../../etc/x"},
		{f.mine, .Drone, "Alpha "},
		{f.mine, .Drone, "alpha"},
		{f.mine, .Note, "alpha"},
		{f.mine, .Note, "zulu"},
	}
	for w, i in want {testing.expect_value(t, got[i], w)}
	testing.expect_value(t, len(externals_of(&f.s, f.theirs)), 0)
	testing.expect(t, externals_valid(&f.s))
	after := f.s.tasks[find_task(&f.s, f.mine)]
	testing.expect(t, after.revision == before.revision && after.edit_version == before.edit_version)

	digest := state_digest(&f.s)
	for c in inputs {
		r := add(&f, c.kind, c.target)
		testing.expect_value(t, r.reason, Reason.None)
		testing.expect(t, !r.changed)
	}
	testing.expect_value(t, state_digest(&f.s), digest)

	copied, ok := state_clone(&f.s)
	testing.expect(t, ok)
	defer state_release(&copied)
	testing.expect_value(t, state_digest(&copied), digest)
}

@(test)
external_refusals_change_nothing :: proc(t: ^testing.T) {
	f := fixture()
	defer state_release(&f.s)
	digest := state_digest(&f.s)
	long := strings.repeat("x", MAX_TEXT + 1, context.temp_allocator)
	none_kind, high_kind: u8 = 0, 3
	cases := []struct {
		cmd:  Add_External,
		want: Reason,
	} {
		{{f.a, f.theirs, .Drone, "d"}, .Scope_Mismatch},
		{{f.a, 999, .Drone, "d"}, .Missing_Task},
		{{T("topic:none"), f.mine, .Drone, "d"}, .Missing_Topic},
		{{f.a, f.mine, Target_Kind(none_kind), "d"}, .Invalid_Kind},
		{{f.a, f.mine, Target_Kind(high_kind), "d"}, .Invalid_Kind},
		{{f.a, f.mine, .Note, ""}, .Invalid_Text},
		{{f.a, f.mine, .Note, "   "}, .Invalid_Text},
		{{f.a, f.mine, .Note, "a\x00b"}, .Invalid_Text},
		{{f.a, f.mine, .Note, long}, .Invalid_Text},
	}
	for c in cases {
		r := apply(&f.s, f.s.version, c.cmd)
		testing.expect_value(t, r.reason, c.want)
		testing.expect(t, !r.changed)
		testing.expect_value(t, state_digest(&f.s), digest)
	}
	testing.expect_value(t, apply(&f.s, f.s.version - 1, Add_External{f.a, f.mine, .Drone, "d"}).reason, Reason.Stale_Version)
	testing.expect_value(t, state_digest(&f.s), digest)
	testing.expect_value(t, add(&f, .Note, long[:MAX_TEXT]).reason, Reason.None)

	f.s.version = max(u64)
	testing.expect_value(t, add(&f, .Note, "late").reason, Reason.Overflow)
}

@(test)
external_capacity_keeps_duplicates :: proc(t: ^testing.T) {
	f := fixture()
	defer state_release(&f.s)
	buf: [16]u8
	for i in 0 ..< MAX_ROWS {
		n := i
		for k := 5; k >= 0; k -= 1 {
			buf[k] = u8('0' + n % 10)
			n /= 10
		}
		r := add(&f, .Drone, string(buf[:6]))
		if r.reason != .None || !r.changed {
			testing.expect_value(t, r.reason, Reason.None)
			return
		}
	}
	version := f.s.version
	testing.expect_value(t, add(&f, .Drone, "overflow").reason, Reason.Table_Full)
	again := add(&f, .Drone, "000000")
	testing.expect_value(t, again.reason, Reason.None)
	testing.expect(t, !again.changed)
	testing.expect_value(t, f.s.version, version)
}

@(private = "file")
Budget :: struct {
	left:    int,
	backing: mem.Allocator,
}

@(private = "file")
budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	b := cast(^Budget)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left <= 0 {return nil, .Out_Of_Memory}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
external_allocation_failure_leaves_no_partial_link :: proc(t: ^testing.T) {
	succeeded := false
	for allowed in 0 ..< 16 {
		f := fixture()
		budget := Budget{allowed, context.allocator}
		digest := state_digest(&f.s)
		f.s.allocator = mem.Allocator{budget_proc, &budget}
		r := add(&f, .Drone, "target")
		budget.left = max(int)
		if r.reason == .None {
			succeeded = true
			testing.expect_value(t, len(externals_of(&f.s, f.mine)), 1)
		} else {
			testing.expect_value(t, r.reason, Reason.Out_Of_Memory)
			testing.expect_value(t, len(f.s.externals), 0)
			testing.expect_value(t, state_digest(&f.s), digest)
		}
		state_release(&f.s)
		if succeeded {break}
	}
	testing.expect(t, succeeded)
}
