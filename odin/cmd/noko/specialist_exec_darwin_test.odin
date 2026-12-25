#+test
#+build darwin
package main

import "core:mem"
import "core:testing"

// Counts preflights and answers the named job as refused or broken. Every other
// job is prepared without a plan.
@(private = "file")
Fake_Preflight :: struct {
	calls:           int,
	refused, broken: string,
}

@(private = "file")
fake_preflight :: proc(data: rawptr, id: string) -> (out: Spec_Prepared, reason: string, fatal: bool) {
	fake := (^Fake_Preflight)(data)
	fake.calls += 1
	if id == fake.broken {return {}, "state store failed", true}
	if id == fake.refused {return {}, "refused", false}
	return {}, "", false
}

// Fails one allocation, counted from one. Zero fails none.
@(private = "file")
Growth :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
}

@(private = "file")
growth_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	g := (^Growth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		g.calls += 1
		if g.calls == g.fail_at {return nil, .Out_Of_Memory}
	}
	return g.backing.procedure(g.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
specialist_preflight_never_drops_a_prepared_plan :: proc(t: ^testing.T) {
	ids: [64]string
	for &id in ids {id = "a"}
	// Room for the whole list is made once, before the first preflight, also
	// behind a prefix that is already full.
	for prefix in 0 ..= 2 {
		for skip in ([2]bool{false, true}) {
			for fails in ([2]bool{false, true}) {
				growth := Growth{backing = context.allocator}
				work := make([dynamic]Spec_Work, prefix, prefix, mem.Allocator{growth_proc, &growth})
				defer delete(work)
				before := growth.calls
				if fails {growth.fail_at = before + 1}
				fake: Fake_Preflight
				reason, fatal := spec_collect(ids[:], &work, skip, &fake, fake_preflight)
				testing.expect_value(t, growth.calls, before + 1)
				testing.expect_value(t, fatal, fails)
				testing.expect_value(t, reason, "out of memory" if fails else "")
				testing.expect_value(t, fake.calls, 0 if fails else len(ids))
				testing.expect_value(t, len(work), prefix if fails else prefix + len(ids))
			}
		}
	}
}

@(test)
specialist_preflight_skips_only_a_refused_job :: proc(t: ^testing.T) {
	ids := []string{"a", "b", "c"}
	Case :: struct {
		fake:        Fake_Preflight,
		skip, fatal: bool,
		reason:      string,
		calls, kept: int,
	}
	for c in ([4]Case {
		{{refused = "b"}, true, false, "refused", 3, 2},
		{{refused = "b"}, false, false, "refused", 2, 1},
		{{broken = "b"}, true, true, "state store failed", 2, 1},
		{{}, true, false, "", 3, 3},
	}) {
		fake := c.fake
		work := make([dynamic]Spec_Work)
		defer delete(work)
		reason, fatal := spec_collect(ids, &work, c.skip, &fake, fake_preflight)
		testing.expect_value(t, reason, c.reason)
		testing.expect_value(t, fatal, c.fatal)
		testing.expect_value(t, fake.calls, c.calls)
		testing.expect_value(t, len(work), c.kept)
	}
}
