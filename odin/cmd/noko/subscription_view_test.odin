#+test
package main

import "core:strings"
import "core:testing"
import q "../../agentquota"
import qq "../../quotaquery"

@(test)
subscription_projection_preserves_exact_values_and_nulls :: proc(t: ^testing.T) {
	result := qq.Result{code = .Ok, snapshot = {
		key = {route = .Codex, source = .Wham, transport = .Process, account = 41, generation = 2},
		observed_ms = 100, received_ms = 100, freshness = .Fresh,
		window_count = 1, windows = {{name = .Primary, duration_seconds = {true, 4294967295},
			used_percent = {true, 1000000000000000}, remaining_percent = {true, 0},
			hit = true, reset_ms = {true, 253402300799999}}, {}},
		any_limit_hit = true, earliest_reset_ms = {true, 253402300799999},
		credits = {present = true, unit = .Provider_Credits, enabled = {true, false}, balance = {true, 0}},
	}, headroom = {present = true, remaining_denominator = 100000000,
		rate_limited = true, reset_ms = {true, 253402300799999}}}
	wanted := `{"vendor":"codex","status":"limit_hit","sample":{"route":"codex","source":"wham","observed_ms":100,"received_ms":100,"freshness":"fresh","any_limit_hit":true,"earliest_reset_ms":253402300799999,"windows":[{"name":"primary","duration_seconds":4294967295,"used_percent":1000000000000000,"remaining_percent":0,"hit":true,"reset_ms":253402300799999,"expired":false}],"credits":{"unit":"provider_credits","enabled":false,"unlimited":null,"used":null,"limit":null,"balance":0,"used_percent":null,"reset_ms":null,"expired":null}},"headroom":{"remaining_numerator":0,"remaining_denominator":100000000,"rate_limited":true,"reset_ms":253402300799999}}`
	checked, valid := view(result)
	if !testing.expect(t, valid) {return}
	buf: [SUBSCRIPTION_VALUE_LIMIT]u8
	buf[0], buf[len(wanted) + 1] = 'x', 'y'
	value, fits := project(checked, buf[1:1 + len(wanted)])
	testing.expect(t, fits)
	testing.expect_value(t, string(value), wanted)
	testing.expect_value(t, buf[0], u8('x'))
	testing.expect_value(t, buf[len(wanted) + 1], u8('y'))
	mesh, exists := qq.mesh_headroom(result)
	testing.expect(t, exists && mesh.route == .Codex && mesh.remaining == 0 && mesh.rate_limited)
	testing.expect_value(t, mesh.reset_ms, q.Optional_U64{true, 253402300799999})

	for i in 0 ..< len(wanted) {buf[i] = 'x'}
	value, fits = project(checked, buf[:len(wanted) - 1])
	testing.expect(t, !fits && value == nil)
	for byte in buf[:len(wanted)] {
		if !testing.expect_value(t, byte, u8('x')) {break}
	}

	outside_bounds := [?]u64{1000000000000001, max(u64)}
	for invalid in outside_bounds {
		outside := result
		outside.snapshot.windows[0].used_percent.value = invalid
		_, valid = view(outside)
		testing.expect(t, !valid)
		forged := checked
		forged.snapshot = outside.snapshot
		value, fits = project(forged, buf[:])
		testing.expect(t, !fits && value == nil)
	}

	bad := result
	bad.cleanup.lost = true
	_, valid = view(bad)
	testing.expect(t, !valid)
	testing.expect_value(t, subscription_result_code(bad), q.Code.Cleanup_Failed)
}

@(test)
subscription_projection_marks_stale_credit_only_samples :: proc(t: ^testing.T) {
	result := qq.Result{code = .Ok, snapshot = {
		key = {route = .Claude, source = .OAuth, transport = .Process, account = 1, generation = 1},
		observed_ms = 8, received_ms = 8, freshness = .Stale, earliest_reset_ms = {true, 8},
		credits = {present = true, unit = .USD, unlimited = {true, false}, reset_ms = {true, 8}},
	}}
	checked, valid := view(result)
	if !testing.expect(t, valid) {return}
	buf: [SUBSCRIPTION_VALUE_LIMIT]u8
	projected, fits := project(checked, buf[:])
	testing.expect(t, fits)
	testing.expect(t, strings.has_prefix(string(projected), `{"vendor":"claude-code","status":"stale",`))
	testing.expect(t, strings.contains(string(projected), `"windows":[],"credits":{"unit":"usd","enabled":null,"unlimited":false`))
	testing.expect(t, strings.has_suffix(string(projected), `"reset_ms":8,"expired":true}},"headroom":null}`))
	_, appears := qq.mesh_headroom(result)
	testing.expect(t, !appears)
}
