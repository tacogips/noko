#+test
#+build darwin
package main

import "core:mem"
import "core:testing"
import "../../flowrun"

@(private = "file")
QUEUED_WORKFLOW := `{"format":"noko-local-v1","id":"t","entryStepId":"only","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"only","nodeId":"n"}],"transitions":[]}`

// Compiles a real plan per call with the test's tracking allocator, so that a
// lost or twice released plan fails the run.
@(private = "file")
Queue_Fake :: struct {
	calls:   int,
	refuse:  string, // the id that is refused
	backing: mem.Allocator,
}

@(private = "file")
queue_preflight :: proc(ctx: rawptr, dispatch_id: string) -> (prepared: Spec_Prepared, refused, failed: string) {
	fake := (^Queue_Fake)(ctx)
	fake.calls += 1
	if dispatch_id == fake.refuse {return {}, "workflow selection failed", ""}
	document := transmute([]u8)QUEUED_WORKFLOW
	plan, code := flowrun.plan_compile(document, fake.backing)
	if code != .None {return {}, "", "compile failed"}
	prepared.plan = plan
	return
}

// Grants `left` allocations and refuses the rest.
@(private = "file")
Queue_Budget :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
queue_budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	budget := (^Queue_Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if budget.left == 0 {return nil, .Out_Of_Memory}
		budget.left -= 1
	}
	return budget.backing.procedure(budget.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
release_work :: proc(work: ^[dynamic]Spec_Work) {
	for &item in work {flowrun.plan_release(&item.prepared.plan)}
	delete(work^)
}

@(private = "file")
QUEUED_IDS := [?]string{"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l"}

@(test)
queued_work_storage_failures_lose_no_plan_and_run_nothing :: proc(t: ^testing.T) {
	// No storage at all: nothing is compiled.
	// Storage for the first block only: every compiled plan is in the list.
	for granted in 0 ..= 1 {
		budget := Queue_Budget{context.allocator, granted}
		fake := Queue_Fake{backing = context.allocator}
		work := make([dynamic]Spec_Work, mem.Allocator{queue_budget_proc, &budget})
		defer release_work(&work)
		reason, complete := spec_collect_work(QUEUED_IDS[:], &work, true, &fake, queue_preflight)
		testing.expect_value(t, reason, "out of memory")
		testing.expect(t, !complete, "an incomplete preflight looked complete")
		testing.expect_value(t, len(work), 8 * granted)
		testing.expect_value(t, fake.calls, len(work))
	}
}

@(test)
queued_work_refusals_are_skipped_only_on_request :: proc(t: ^testing.T) {
	fake := Queue_Fake{refuse = "b", backing = context.allocator}
	work: [dynamic]Spec_Work
	defer release_work(&work)
	reason, complete := spec_collect_work(QUEUED_IDS[:], &work, true, &fake, queue_preflight)
	testing.expect_value(t, reason, "workflow selection failed")
	testing.expect(t, complete)
	testing.expect_value(t, len(work), len(QUEUED_IDS) - 1)
	testing.expect_value(t, fake.calls, len(QUEUED_IDS))

	strict := Queue_Fake{refuse = "b", backing = context.allocator}
	partial: [dynamic]Spec_Work
	defer release_work(&partial)
	reason, complete = spec_collect_work(QUEUED_IDS[:], &partial, false, &strict, queue_preflight)
	testing.expect_value(t, reason, "workflow selection failed")
	testing.expect(t, !complete)
	testing.expect_value(t, len(partial), 1)
	testing.expect_value(t, strict.calls, 2)
}
