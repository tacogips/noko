#+test
#+build darwin
package runhost

import fr "../flowrun"
import rs "../runstate"
import "core:testing"

@(private = "file")
dynamic_header :: proc() -> rs.Header {
	h := rs.Header{identity = {run_id = 7}, limit = 4, start_ms = 1000, deadline_ms = 100000, commands = true, dynamic_items = true}
	h.identity.definition[0], h.identity.policy[0] = 1, 2
	return h
}

@(test)
the_dynamic_binding_is_the_model_magic_with_the_version_two_header :: proc(t: ^testing.T) {
	h := dynamic_header()
	bytes, ok := build_binding_command(h, {0 = 3}, {0 = 4})
	testing.expect(t, ok && string(bytes[:8]) == "NOKOHST2" && string(bytes[8:16]) == "NOKORUN2")
	kind, version := binding_class(bytes[:])
	testing.expect(t, kind == .Ordinary && version == .Plan_1)
	info, good := decode_binding_info(bytes[:])
	testing.expect(t, good && info.header.commands && info.header.dynamic_items && info.header.identity == h.identity)
	_, _, _, contract, decoded := decode_binding_contract(bytes[:])
	testing.expect(t, decoded && contract == .V1)
	testing.expect(t, !binding_is_v2(bytes[:]))

	// The same magic around a version one header stays a model binding.
	plain := h
	plain.commands, plain.dynamic_items = false, false
	model, built := build_binding_v2(plain, {0 = 3}, {0 = 4})
	testing.expect(t, built && binding_is_v2(model[:]))
	mkind, mversion := binding_class(model[:])
	testing.expect(t, mkind == .Model && mversion == .Legacy)
	// A profile binding around the version two header is what it was.
	profile, pbuilt := build_binding_magic(BINDING_MAGIC_V3, plain, {0 = 3}, {0 = 4}, .V2)
	testing.expect(t, pbuilt)
	pheader, _, _, pcontract, pdecoded := decode_binding_contract(profile[:])
	testing.expect(t, pdecoded && pcontract == .V2 && !pheader.commands && !pheader.dynamic_items)
	// A command run without a dynamic fan-out keeps the plan magic.
	fixed := h
	fixed.dynamic_items = false
	command, cbuilt := build_binding_command(fixed, {}, {})
	testing.expect(t, cbuilt && string(command[:8]) == "NOKOPLN1")
}

// The policy is made to match the legacy digest, so only the dynamic flag keeps
// the pair from being accepted.
@(test)
a_dynamic_binding_never_pairs_as_legacy :: proc(t: ^testing.T) {
	boot: [16]u8 = {0 = 3}
	fp: [32]u8 = {0 = 4}
	h := dynamic_header()
	h.identity.policy = policy_digest(fp, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	binding, ok := build_binding_command(h, boot, fp)
	if !testing.expect(t, ok) {return}
	receipt, made := encode_receipt(Receipt_Data{binding = binding, revision = 1, chain = {0 = 5}, run_id = h.identity.run_id})
	if !testing.expect(t, made) {return}
	_, _, _, _, _, valid := session_pair_valid(&binding, &receipt, h.identity.run_id)
	testing.expect(t, !valid)
}

@(test)
gather_items_come_from_the_stored_result :: proc(t: ^testing.T) {
	SOURCE :: `{"items":[ [{"id":"a"}, {"id":"b"}], [ {"id":"c"} ] ],"x":1}`
	slot := new(Data_Slot)
	defer free(slot)
	slot.source_n = copy(slot.source[:], SOURCE)
	if !testing.expect(t, dynamic_join_items(slot, "/items")) {return}
	testing.expect_value(t, slot.n_items, 2)
	testing.expect_value(t, slot.items[0], `[{"id":"a"},{"id":"b"}]`)
	testing.expect_value(t, slot.items[1], `[{"id":"c"}]`)
	// The receipt check reads the source as it was stored.
	testing.expect_value(t, string(slot.source[:slot.source_n]), SOURCE)
	testing.expect(t, !dynamic_join_items(slot, "/none"))
}

@(test)
other_run_modes_refuse_dynamic_items :: proc(t: ^testing.T) {
	SOURCE :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"[1]"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"itemsFrom":""}}}]}`
	ad, code := admit_source(transmute([]u8)string(SOURCE), false, context.allocator)
	if !testing.expect_value(t, code, "") {return}
	defer admitted_release(&ad)
	plan := admitted_plan(&ad)
	// Versioned, so execute applies the rule below before anything durable.
	testing.expect(t, fr.plan_versioned(plan) && fr.plan_dynamic(plan))
	testing.expect(t, versioned_request_ok({}, false))
	testing.expect(t, !versioned_request_ok({}, true))
	testing.expect(t, !versioned_request_ok({pause_uncertain = true}, false))
	testing.expect(t, !versioned_request_ok({progress = {enabled = true}}, false))
	testing.expect(t, !versioned_request_ok({durable_window = true}, false))
	testing.expect(t, !versioned_request_ok({has_snapshot = true}, false))
	// The profile with explicit inputs, which catalog runs use, never takes the plan.
	_, input_code := admit_source_inputs(transmute([]u8)string(SOURCE), {}, false, context.allocator)
	testing.expect(t, input_code != "")
}
