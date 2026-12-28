#+test
package planhost

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:testing"
import fp "../flowplan"

FANOUT :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

AGENT :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"x","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"x"}}]}`

// Independent digest framing from flowplan/design.md: revision is the
// SHA-256 of the exact source bytes; instance is SHA-256 over the ASCII
// tag, the revision bytes, the parameter count and each length-prefixed
// name/text, all counts big-endian u32. F1 declares no parameters.
instance_digest :: proc(revision: [32]u8) -> [32]u8 {
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string("noko-instance-1"))
	rev := revision
	sha2.update(&ctx, rev[:])
	zero := [4]u8{0, 0, 0, 0}
	sha2.update(&ctx, zero[:])
	sha2.final(&ctx, out[:])
	return out
}

@(private)
sha256_of :: proc(data: []u8) -> [32]u8 {
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return out
}

@(test)
test_open_fanout_projection_and_digests :: proc(t: ^testing.T) {
	plan, diag := open(transmute([]u8)string(FANOUT), nil, local_caps(false), context.allocator)
	testing.expect_value(t, diag.code, fp.Code.None)
	testing.expect(t, plan != nil)
	defer fp.release(&plan)

	view: View
	testing.expect_value(t, project(&plan, &view).code, fp.Code.None)
	testing.expect_value(t, view.entry, 0)
	testing.expect_value(t, view.node_count, 2)
	testing.expect_value(t, view.step_count, 3)
	testing.expect_value(t, view.node_steps[0], 1)
	testing.expect_value(t, view.node_steps[1], 2)
	testing.expect_value(t, view.step_node[0], 0)
	testing.expect_value(t, view.step_node[1], 1)
	testing.expect_value(t, view.step_node[2], 1)
	testing.expect_value(t, view.edge_count, 2)
	testing.expect_value(t, view.edge_from[0], 0)
	testing.expect_value(t, view.edge_to[0], 1) // worker
	testing.expect_value(t, view.edge_from[1], 1)
	testing.expect_value(t, view.edge_to[1], 2) // join
	testing.expect_value(t, view.max_issues, 256)

	want_rev := sha256_of(transmute([]u8)string(FANOUT))
	testing.expect_value(t, view.revision, want_rev)
	testing.expect_value(t, view.instance, instance_digest(want_rev))

	rev_hex: [64]u8
	testing.expect(t, hex32(rev_hex[:], view.revision))
	testing.expect_value(t, string(rev_hex[:]), "92adcf60b69a683b5297e90afec2a1f282a84e9e194e731266ea1086b939ef45")
}

@(test)
test_open_denial_releases_and_zeroes :: proc(t: ^testing.T) {
	// No agent permission: admission denies and no owner escapes.
	plan, diag := open(transmute([]u8)string(AGENT), nil, local_caps(false), context.allocator)
	testing.expect(t, plan == nil)
	testing.expect_value(t, diag.code, fp.Code.Denied)
	testing.expect_value(t, diag.denial, fp.Denial.Agent)

	// The same bytes with the hypothetical grant admit.
	plan2, diag2 := open(transmute([]u8)string(AGENT), nil, local_caps(true), context.allocator)
	testing.expect_value(t, diag2.code, fp.Code.None)
	defer fp.release(&plan2)
}

@(test)
test_compile_failure_precedes_admission :: proc(t: ^testing.T) {
	// concurrency 3 is a schema fault; it must win over the missing
	// agent grant an agent-bearing variant would also carry. Here the
	// fanout is pure, so the exact first diagnostic is pinned instead of
	// any denial.
	src, _ := strings.replace_all(FANOUT, "\"concurrency\":2", "\"concurrency\":3", context.temp_allocator)
	plan, diag := open(transmute([]u8)src, nil, local_caps(false), context.allocator)
	testing.expect(t, plan == nil)
	testing.expect_value(t, diag.phase, fp.Phase.Schema)
	testing.expect_value(t, diag.code, fp.Code.Invalid_Value)
	testing.expect_value(t, diag.at.offset, u32(strings.index(src, "\"concurrency\":3") + len("\"concurrency\":")))
	buf: [8192]u8
	n, ok := describe(diag, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(buf[:n]), "Schema Invalid_Value None $.transitions[0].target.fanoutDecl.concurrency@398")
	// Short destinations fail all-or-nothing.
	n2, ok2 := describe(diag, buf[:4])
	testing.expect_value(t, ok2, false)
	testing.expect_value(t, n2, 0)
}

@(test)
test_project_rejects_bad_handle :: proc(t: ^testing.T) {
	plan: fp.Plan
	view: View
	view.edge_count = 9
	d := project(&plan, &view)
	testing.expect_value(t, d.code, fp.Code.Internal)
	testing.expect_value(t, view.edge_count, 0)
}

@(test)
test_static_and_limit_classification :: proc(t: ^testing.T) {
	c, ok := static_code({code = .Out_Of_Memory, phase = .Syntax})
	testing.expect(t, ok)
	testing.expect_value(t, c, fp.Code.Out_Of_Memory)
	_, ok2 := static_code({code = .Invalid_Value, phase = .Schema})
	testing.expect_value(t, ok2, false)
	d := limit_diagnostic()
	testing.expect_value(t, d.code, fp.Code.Limit)
	testing.expect_value(t, d.phase, fp.Phase.Syntax)
	testing.expect_value(t, d.at.offset, 0)
}

@(test)
test_source_mutation_after_open_is_invisible :: proc(t: ^testing.T) {
	src := make([]u8, len(FANOUT))
	defer delete(src)
	copy(src, transmute([]u8)string(FANOUT))
	plan, diag := open(src[:], nil, local_caps(false), context.allocator)
	testing.expect_value(t, diag.code, fp.Code.None)
	defer fp.release(&plan)
	before: View
	testing.expect_value(t, project(&plan, &before).code, fp.Code.None)
	mem.zero_slice(src)
	after: View
	testing.expect_value(t, project(&plan, &after).code, fp.Code.None)
	testing.expect_value(t, after.revision, before.revision)
	testing.expect_value(t, after.instance, before.instance)
}

@(test)
admission_profiles_keep_reviewer_scoped :: proc(t: ^testing.T) {
	// Normal local runtime never gains Reviewer or agent through either flag.
	for flag in ([]bool{false, true}) {
		testing.expect(t, .Reviewer not_in local_caps(flag).roles)
	}
	testing.expect(t, !local_caps(false).agent)
	// Definition and review profiles admit Reviewer and agent syntax only.
	for caps in ([]fp.Capabilities{definition_caps(), review_caps()}) {
		testing.expect(t, .Reviewer in caps.roles && .Assistant in caps.roles && .Compute in caps.roles)
		testing.expect(t, caps.agent)
		testing.expect(t, caps.dependencies == nil)
	}
}

@(test)
test_bundle_command_profile_is_definition_only :: proc(t: ^testing.T) {
	source := transmute([]u8)string(`{"format":"noko-plan-2","id":"demo","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"n","kind":"command","command":{"argv":["/usr/bin/true"],"output":"status"}}],"steps":[{"id":"s","nodeId":"seed"},{"id":"c","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`)
	bundle := bundle_definition_caps()
	expected := definition_caps()
	expected.command = true
	testing.expect(t, bundle.command && !definition_caps().command && bundle.roles == expected.roles &&
		bundle.agent == expected.agent && bundle.kinds == expected.kinds &&
		bundle.dynamic_items == expected.dynamic_items && bundle.dependencies == nil && expected.dependencies == nil)
	for caps in ([4]fp.Capabilities{definition_caps(),local_caps(true),runtime_caps(true,{}),review_caps()}) {
		plan, diagnostic := open_inputs(source,{},caps,context.allocator)
		testing.expect(t, plan == nil && diagnostic.code == .Denied && diagnostic.denial == .Command)
		fp.release(&plan)
	}
	plan, diagnostic := open_inputs(source,{},bundle,context.allocator)
	defer fp.release(&plan)
	view: View
	testing.expect(t, plan != nil && diagnostic.code == .None && project(&plan,&view).code == .None)
	testing.expect_value(t, view.node_count, u32(2))
}
