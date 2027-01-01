#+test
package googleanalytics

import "core:mem"
import "core:testing"
import spec "spec"

@(private)
Selection_Test_Allocator :: struct {
	backing: mem.Allocator,
	sizes: map[rawptr]int,
	wrong_sizes, attempts, fail_at: int,
}

@(private)
selection_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := (^Selection_Test_Allocator)(data)
	grows := mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed
	if grows {
		state.attempts += 1
		if state.fail_at > 0 && state.attempts >= state.fail_at do return nil, .Out_Of_Memory
	}
	replaces := old != nil && (mode == .Free || mode == .Resize || mode == .Resize_Non_Zeroed)
	if replaces && state.sizes[old] != old_size do state.wrong_sizes += 1
	out, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
	if err != nil do return out, err
	if replaces do delete_key(&state.sizes, old)
	if grows && len(out) > 0 do state.sizes[raw_data(out)] = size
	return out, nil
}

@(test)
document_selection_releases_partial_trees :: proc(t: ^testing.T) {
	state := Selection_Test_Allocator{backing = context.allocator}
	defer delete(state.sizes)
	a := mem.Allocator{selection_test_allocate, &state}
	doc, status := parse_document(`{ gaAccounts { items: nodes { label: displayName } pageInfo { nextPageToken } } }`, "", .Reader, a)
	testing.expect_value(t, status, Document_Error.Ok)
	testing.expect_value(t, doc.count, u8(1))
	args, effect := spec.unpack(doc.roots[0].operands)
	testing.expect_value(t, effect, spec.Effect.Read)
	testing.expect_value(t, string(args.select), "{ items: nodes { label: displayName } pageInfo { nextPageToken } }")
	testing.expect_value(t, len(state.sizes), 0)

	invalid := []string{
		`{ gaAccounts { nodes { name } pageInfo { nextPageToken unknown } } }`,
		`{ gaAccounts { nodes { name } pageInfo { nextPageToken }`,
		`{ gaAccounts { nodes { name } } again: gaAccounts { nodes { name name } } }`,
	}
	for text in invalid {
		doc, status = parse_document(text, "", .Reader, a)
		testing.expect_value(t, status, Document_Error.Invalid)
		testing.expect_value(t, doc.count, u8(0))
		testing.expect_value(t, len(state.sizes), 0)
	}
	testing.expect_value(t, state.wrong_sizes, 0)
}

@(test)
preflight_selection_releases_on_every_allocation_failure :: proc(t: ^testing.T) {
	state := Selection_Test_Allocator{backing = context.allocator}
	defer delete(state.sizes)
	a := mem.Allocator{selection_test_allocate, &state}
	id := spec.resolve("ga_accounts")
	args := spec.Arguments{select = `{ nodes { name } pageInfo { nextPageToken }
		p2: pageInfo { nextPageToken } p3: pageInfo { nextPageToken } p4: pageInfo { nextPageToken }
		p5: pageInfo { nextPageToken } p6: pageInfo { nextPageToken } p7: pageInfo { nextPageToken }
		p8: pageInfo { nextPageToken } }`}
	cmd := Command{id = id, operands = spec.pack(id, args)}
	if !testing.expect(t, preflight(cmd, a)) do return
	allocations := state.attempts
	testing.expect_value(t, len(state.sizes), 0)
	for fail_at in 1..=allocations {
		state.attempts, state.fail_at = 0, fail_at
		testing.expect(t, !preflight(cmd, a))
		testing.expect_value(t, len(state.sizes), 0)
	}
	state.fail_at = 0
	args.select = "{ nodes { name } } trailing"
	cmd.operands = spec.pack(id, args)
	testing.expect(t, !preflight(cmd, a))
	testing.expect_value(t, len(state.sizes), 0)
	testing.expect_value(t, state.wrong_sizes, 0)
}
