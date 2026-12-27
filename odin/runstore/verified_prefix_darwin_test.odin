#+build darwin
#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:crypto/sha2"
import "core:sys/posix"
import "core:testing"

@(private)
prefix_cancel_selection :: proc "contextless" (ctx: rawptr) -> bool {
	samples := (^int)(ctx)
	samples^ += 1
	return samples^ == 3
}

@(test)
verified_prefix_cancel_fences_selected_image :: proc(t: ^testing.T) {
	source :: `{"format":"noko-local-v1","id":"test","entryStepId":"start",
	  "nodes":[{"id":"literal","kind":"literal","text":"text"},{"id":"pass","kind":"pass"}],
	  "steps":[{"id":"start","nodeId":"literal"},{"id":"end","nodeId":"pass"}],
	  "transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"end"}}]}`
	plan, code := fc.plan_compile(transmute([]u8)string(source), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	start, end := derived_store_step(plan, "start"), derived_store_step(plan, "end")
	value := transmute([]u8)string("text")
	hash: [32]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, value)
	sha2.final(&ctx, hash[:])
	row := [1]rs.Imported_Closure{{
		key = {identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 3}},
		       ticket = {run_id = 1, serial = 1, step = start}, attempt = 1},
		output = {size = u32(len(value)), hash = hash}, issue_revision = 2, dispatch_revision = 3,
		close_revision = 4, head_revision = 7, head_chain = {0 = 4},
		publisher = {0 = 5}, receiving_step = end,
	}}
	seed := rs.Seed{kind = .Ready, step = end, input = value, manifest = {0 = 6}, grant = {0 = 7},
		version = 2, mode = .Preserve, history = row[:], provenance = {0 = 8}}
	header := derived_store_header(seed)
	binding := Binding{plan = plan, identity = header.identity}
	work, alloc := new(rs.Workspace)
	if !testing.expect_value(t, alloc, nil) {return}
	defer free(work)
	owner: Owner
	token: u64
	root, _, rooted := coverage_root(t, &owner, &token, "vpc")
	if !rooted {return}
	defer posix.close(root)
	defer posix.unlinkat(root, "owner.lock", {})
	defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
	defer posix.unlinkat(root, "0000000000000007/pending", {})
	defer close(&owner, token)
	samples := 0
	result, stamp := create_derived(&owner, token, header, binding, seed, work, prefix_cancel_selection, &samples)
	testing.expect(t, samples == 3 && result.status.phase == .Select && result.status.reason == .Cancelled)
	testing.expect(t, stamp == (Stamp{}) && work.revision == 0 && owner.workspace == nil)
	_, _, status := committed(i32(root), header.identity.run_id)
	testing.expect(t, status.reason != .None)
	retry, _ := create_derived(&owner, token, header, binding, seed, work)
	testing.expect(t, retry.status.reason != .None && work.revision == 0)
}
