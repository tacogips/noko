#+test
package runhost

import fpl "../flowplan"
import rs "../runstate"
import "core:testing"

@(test)
plan_project_prefixes_and_bounds_the_incoming_bytes :: proc(t: ^testing.T) {
	dst: [32]u8
	n, code := plan_project(transmute([]u8)string(INHERITED), true, "in", dst[:], context.allocator)
	testing.expect_value(t, code, "")
	testing.expect_value(t, string(dst[:n]), "ask-in")
	// A destination that cannot hold both pieces refuses and launches nothing.
	small: [5]u8
	_, small_code := plan_project(transmute([]u8)string(INHERITED), true, "in", small[:], context.allocator)
	testing.expect_value(t, small_code, "projection")
	// The same admission refusal text as create.
	_, denied := plan_project(transmute([]u8)string(INHERITED), false, "in", dst[:], context.allocator)
	testing.expect_value(t, denied, "denied")
}

@(test)
plan_digests_are_stable_and_report_codes :: proc(t: ^testing.T) {
	a, ca := plan_digests(transmute([]u8)string(INHERITED), true, context.allocator)
	b, cb := plan_digests(transmute([]u8)string(INHERITED), true, context.allocator)
	testing.expect_value(t, ca, "")
	testing.expect_value(t, cb, "")
	testing.expect(t, a == b && a.agents == 1)
	_, cj := plan_digests(transmute([]u8)string(`{"format":"noko-plan-1"`), true, context.allocator)
	testing.expect_value(t, cj, "invalid_json")
}

@(test)
plan_pin_matches_needs_both_digests :: proc(t: ^testing.T) {
	info := Binding_Info{header = rs.Header{identity = {definition = arr32(1)}}, version = .Plan_1, kind = .Ordinary}
	testing.expect(t, plan_pin_matches(info, arr32(2), arr32(1), arr32(2)))
	testing.expect(t, !plan_pin_matches(info, arr32(2), arr32(1), arr32(3)))
	testing.expect(t, !plan_pin_matches(info, arr32(2), arr32(4), arr32(2)))
	testing.expect(t, !plan_pin_matches(info, nil, arr32(1), arr32(2)))
	legacy := info
	legacy.version = .Legacy
	testing.expect(t, plan_pin_matches(legacy, nil, arr32(9), arr32(9)))
}

@(test)
plan_material_needs_source_pin_and_session_to_agree :: proc(t: ^testing.T) {
	m := Plan_Material {
		source_digest = arr32(1),
		definition    = arr32(1),
		revision      = arr32(1),
		instance      = arr32(2),
		has_pin       = true,
		file_pin      = arr32(2),
		session_pin   = arr32(2),
	}
	testing.expect(t, plan_material_ok(m))
	bad := m
	bad.source_digest = arr32(7)
	testing.expect(t, !plan_material_ok(bad))
	bad = m
	bad.file_pin = arr32(7)
	testing.expect(t, !plan_material_ok(bad))
	bad = m
	bad.revision = arr32(7)
	testing.expect(t, !plan_material_ok(bad))
	legacy := m
	legacy.has_pin = false
	legacy.file_pin = {}
	testing.expect(t, plan_material_ok(legacy))
}

@(test)
named_sink_checks_provenance_and_plan_lifetime :: proc(t: ^testing.T) {
	prefix :: `{"format":"noko-plan-1","id":"r","entryStepId":"s",
	"parameters":[{"name":"p","type":"text","default":"{}"}],
	"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"nodes":[`
	cases := [?]struct{source: string, want: Named_Value}{
		{prefix + `{"id":"n","kind":"literal","text":"{}"}]}`, .Text},
		{prefix + `{"id":"n","kind":"literal","text":{"param":"p"}}]}`, .Invalid},
		{prefix + `{"id":"n","kind":"fail"}]}`, .Absent},
	}
	for c in cases {
		plan, d := fpl.compile(transmute([]u8)c.source, nil, context.allocator)
		if !testing.expect_value(t, d.code, fpl.Code.None) {continue}
		kind, allowed := named_sink(&plan, 0)
		testing.expect(t, kind == c.want && allowed == (c.want != .Invalid))
		seed, ready := named_preflight(&plan)
		testing.expect(t, seed == "" && ready == (c.want != .Invalid))
		kind, allowed = named_sink(&plan, fpl.Step_Index(max(u32)))
		testing.expect(t, kind == .Invalid && !allowed)
		fpl.release(&plan)
		kind, allowed = named_sink(&plan, 0)
		testing.expect(t, kind == .Invalid && !allowed)
		seed, ready = named_preflight(&plan)
		testing.expect(t, seed == "" && !ready)
	}
	kind, allowed := named_sink(nil, 0)
	testing.expect(t, kind == .Invalid && !allowed)
	seed, ready := named_preflight(nil)
	testing.expect(t, seed == "" && !ready)
}

@(test)
named_preflight_borrows_only_the_exact_pass_seed :: proc(t: ^testing.T) {
	// Declare the sink first so its index is zero and entry is not zero.
	prefix :: `{"format":"noko-plan-1","id":"r","entryStepId":"a",
	"parameters":[{"name":"p","type":"text","default":"{}"}],
	"steps":[{"id":"b","nodeId":"pass"},{"id":"a","nodeId":"seed"}],
	"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}],
	"nodes":[{"id":"pass","kind":"pass"},{"id":"seed","kind":"literal","text":`
	cases := [?]struct{source, seed: string, want: Named_Value}{
		{prefix + `"{}"}]}`, "{}", .Object},
		{prefix + `"[]"}]}`, "[]", .Object}, // Only the caller's codec validates object syntax.
		{prefix + `{"param":"p"}}]}`, "", .Invalid},
	}
	for c in cases {
		plan, d := fpl.compile(transmute([]u8)c.source, nil, context.allocator)
		defer fpl.release(&plan)
		if !testing.expect_value(t, d.code, fpl.Code.None) {continue}
		kind, ok := named_sink(&plan, 0)
		testing.expect(t, kind == c.want && ok == (c.want == .Object))
		kind, ok = named_sink(&plan, 1)
		testing.expect(t, kind == .Invalid && !ok)
		seed, ready := named_preflight(&plan)
		testing.expect(t, seed == c.seed && ready == (c.want == .Object))
		if ready {
			entry, found := fpl.step(&plan, 1)
			if !testing.expect(t, found) {continue}
			original, read := fpl.literal(&plan, entry.node)
			testing.expect(t, read.code == .None && raw_data(seed) == raw_data(original))
		}
	}
}

@(test)
named_preflight_requires_every_finish_to_have_an_approved_shape :: proc(t: ^testing.T) {
	prefix :: `{"format":"noko-plan-1","id":"r","entryStepId":"a",
	"nodes":[{"id":"seed","kind":"literal","text":"yes"},{"id":"text","kind":"literal","text":"{}"},`
	suffix :: `],"steps":[{"id":"a","nodeId":"seed"},{"id":"b","nodeId":"text"},{"id":"c","nodeId":"other"}],
	"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"yes"}},
	{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}}]}`
	cases := [?]struct{source: string, want: Named_Value}{
		{prefix + `{"id":"other","kind":"literal","text":"no"}` + suffix, .Text},
		{prefix + `{"id":"other","kind":"fail"}` + suffix, .Absent},
		{prefix + `{"id":"other","kind":"pass"}` + suffix, .Invalid},
		{prefix + `{"id":"other","kind":"agent"}` + suffix, .Invalid},
	}
	for c in cases {
		plan, d := fpl.compile(transmute([]u8)c.source, nil, context.allocator)
		defer fpl.release(&plan)
		if !testing.expect_value(t, d.code, fpl.Code.None) {continue}
		kind, ok := named_sink(&plan, 1)
		testing.expect(t, kind == .Text && ok)
		kind, ok = named_sink(&plan, 2)
		testing.expect(t, kind == c.want && ok == (c.want != .Invalid))
		seed, ready := named_preflight(&plan)
		testing.expect(t, seed == "" && ready == (c.want != .Invalid))
	}
}

@(test)
named_sink_refuses_workers_joins_and_forwarded_results :: proc(t: ^testing.T) {
	header :: `{"format":"noko-plan-1","id":"r","entryStepId":"a",`
	linear :: header + `"nodes":[{"id":"seed","kind":"literal","text":"{}"},{"id":"work","kind":"agent"}`
	linear_steps :: `],"steps":[{"id":"a","nodeId":"seed"},{"id":"b","nodeId":"work"}`
	first :: `"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},`
	wave :: header + `"nodes":[{"id":"seed","kind":"literal","text":"{}"},{"id":"pass","kind":"pass"}],
	"steps":[{"id":"a","nodeId":"seed"},{"id":"b","nodeId":"seed"},{"id":"c","nodeId":"pass"}`
	fanout :: `"transitions":[{"fromStepId":"a","target":{"kind":"fanout","targetStepId":"b","joinStepId":"c",
	"fanoutDecl":{"items":["{}"],"concurrency":1}}}`
	cases := [?]struct{source: string, third: Named_Value, ready: bool}{
		{linear + `,{"id":"pass","kind":"pass"}` + linear_steps + `,{"id":"c","nodeId":"pass"}],` + first +
			`{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}}]}`, .Invalid, false},
		{linear + linear_steps + `,{"id":"c","nodeId":"seed"}],` + first +
			`{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}}]}`, .Text, true},
		{wave + `],` + fanout + `]}`, .Invalid, false},
		{wave + `,{"id":"d","nodeId":"seed"}],` + fanout +
			`,{"fromStepId":"c","target":{"kind":"local","toStepId":"d"}}]}`, .Invalid, true},
	}
	for c in cases {
		plan, d := fpl.compile(transmute([]u8)c.source, nil, context.allocator)
		defer fpl.release(&plan)
		if !testing.expect_value(t, d.code, fpl.Code.None) {continue}
		kind, ok := named_sink(&plan, 1)
		testing.expect(t, kind == .Invalid && !ok)
		kind, ok = named_sink(&plan, 2)
		testing.expect(t, kind == c.third && ok == (c.third != .Invalid))
		seed, ready := named_preflight(&plan)
		testing.expect(t, seed == "" && ready == c.ready)
	}
}
