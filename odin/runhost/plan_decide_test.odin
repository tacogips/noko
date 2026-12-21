#+test
package runhost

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
