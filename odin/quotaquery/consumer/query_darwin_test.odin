#+test
package quotaquery_consumer

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import q "../../agentquota"
import query ".."

@(test)
seven_real_bridge_routes :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	cases := [?]struct {
		vendor, route_name, source, document, status: string,
		row_count: u8,
		headroom, seconds: u64,
		reset: q.Optional_U64,
		balance: q.Optional_U64,
	}{
		{"claude-code", "claude", "oauth",
			`{"five_hour":{"utilization":0},"seven_day":{"utilization":125,"resets_at":"2023-11-14T22:13:21Z"},"extra_usage":{"is_enabled":false,"used_credits":125}}`,
			"limit_hit", 2, 0, 18_000, {true, 1_700_000_001_000}, {}},
		{"codex", "codex", "wham",
			`{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":2147483648,"reset_after_seconds":60},"secondary_window":{"used_percent":17,"limit_window_seconds":4294967295,"reset_at":253402300799}},"credits":{"unlimited":true,"balance":"12.5"}}`,
			"available", 2, 75_000_000, 2_147_483_648, {true, 1_700_000_060_000}, {true, 12_500_000}},
		{"codex", "codex", "session", `{"observed_ms":1000,"primary":{"used_percent":100,"window_minutes":300,"resets_in_seconds":60}}`,
			"stale", 1, 0, 18_000, {true, 61_000}, {}},
		{"gemini", "gemini", "status", `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}`,
			"available", 1, 25_000_000, 18_000, {}, {}},
		{"antigravity", "antigravity", "status", `{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}`,
			"available", 1, 25_000_000, 18_000, {}, {}},
		{"muse-acp", "muse", "allowance", `{"allowance":{"fiveHour":{"usedPercent":40},"weekly":{"usedPercent":75}}}`,
			"available", 2, 25_000_000, 18_000, {}, {}},
		{"kiro-acp", "kiro", "text", "Trial credits: 0/0",
			"limit_hit", 1, 0, 0, {}, {true, 0}},
	}
	clock := Clock{origin = time.tick_now(), mono = 1, utc = 1_700_000_000_000}
	owner: query.Owner
	testing.expect_value(t, query.init(&owner, 1, {&clock, sample}), q.Code.Ok)
	defer query.stop(&owner)
	for c, i in cases {
		name := fmt.tprintf("bridge-%d", i)
		exe := fixture(t, root, name, c.route_name, c.source, fmt.tprintf("printf '%%s' '%s'", c.document))
		b := binding("blue", query.vendor_route(c.vendor), query.source_of(c.source), root, exe, 1, 1)
		p := select(t, &owner, &b)
		o := query.supervise(&owner, p, {check = live}, context.allocator)
		testing.expect_value(t, o.code, q.Code.Ok)
		testing.expect_value(t, o.cleanup, q.Cleanup{})
		r := query.prepare(&owner, p, o)
		v, valid := query.view(r)
		testing.expect(t, valid)
		testing.expect_value(t, v.vendor, c.vendor)
		testing.expect_value(t, v.status, c.status)
		testing.expect_value(t, v.snapshot.window_count, c.row_count)
		testing.expect_value(t, v.snapshot.windows[0].duration_seconds, q.Optional_U64{c.seconds != 0, c.seconds})
		testing.expect_value(t, v.snapshot.credits.balance, c.balance)
		testing.expect_value(t, v.headroom, query.Headroom{true, c.headroom, 100_000_000, c.status != "available", c.reset})
		if p.ticket.key.route == .Claude {
			testing.expect_value(t, v.snapshot.windows[0].used_percent, q.Optional_U64{true, 0})
			testing.expect_value(t, v.snapshot.credits.enabled, q.Optional_Bool{true, false})
			testing.expect_value(t, v.snapshot.credits.used, q.Optional_U64{true, 1_250_000})
		}
		if p.ticket.key.source == .Wham {
			testing.expect_value(t, v.snapshot.windows[1].duration_seconds.value, u64(4_294_967_295))
			testing.expect_value(t, v.snapshot.windows[1].reset_ms.value, u64(253_402_300_799_000))
		}
		if p.ticket.key.route == .Kiro { testing.expect(t, !v.snapshot.credits.used_percent.present) }
		published := query.publish(&owner, p, o, fence(p))
		testing.expect_value(t, published, r)
		_, mesh := query.mesh_headroom(published)
		testing.expect_value(t, mesh, c.status != "stale")
		testing.expect_value(t, query.publish(&owner, p, o, fence(p)).code, q.Code.Already_Claimed)
		testing.expect_value(t, query.acquire(&owner, p).code, q.Code.Already_Claimed)
		info, err := os.stat(marker(root, name), context.temp_allocator)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, info.size, i64(1))
	}
}

@(test)
reset_and_age_are_measured_on_each_poll :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	exe := fixture(t, root, "muse", "muse", "allowance", "cat response")
	b := binding("blue", .Muse, .Allowance, root, exe, 7, 5)
	clock := Clock{origin = time.tick_now(), mono = 1}
	owner: query.Owner
	assert(query.init(&owner, 2, {&clock, sample}) == .Ok)
	defer query.stop(&owner)
	cases := [?]struct{utc: u64, body, status: string, hit: bool}{
		{299_999, `{"allowance":{"observedAtMs":0,"window":{"usedPercent":100,"resetsAtMs":300000}}}`, "limit_hit", true},
		{300_000, `{"allowance":{"observedAtMs":0,"window":{"usedPercent":100,"resetsAtMs":300000}}}`, "stale", true},
		{300_001, `{"allowance":{"observedAtMs":0,"window":{"usedPercent":100,"resetsAtMs":300000}}}`, "stale", true},
		{300_001, `{"allowance":{"observedAtMs":1,"window":{"usedPercent":0}}}`, "available", false},
		{300_002, `{"allowance":{"observedAtMs":1,"window":{"usedPercent":0}}}`, "stale", false},
		{300_002, `{"allowance":{"observedAtMs":1,"window":{"usedPercent":0,"resetsAtMs":0}}}`, "stale", false},
	}
	previous: query.Poll
	for c in cases {
		sync.atomic_store(&clock.utc, c.utc)
		assert(os.write_entire_file(fmt.tprintf("%s/response", root), c.body) == nil)
		p := select(t, &owner, &b)
		o := query.acquire(&owner, p)
		r := query.publish(&owner, p, o, fence(p))
		v, ok := query.view(r)
		testing.expect(t, ok)
		testing.expect_value(t, v.status, c.status)
		testing.expect_value(t, v.snapshot.any_limit_hit, c.hit)
		if previous.ticket.serial != 0 {
			testing.expect_value(t, p.ticket.key.generation, previous.ticket.key.generation)
			testing.expect(t, p.ticket.serial > previous.ticket.serial && p.ticket.grant_id > previous.ticket.grant_id)
		}
		previous = p
	}
	// A malformed sibling must invalidate the whole new acquisition.
	assert(os.write_entire_file(fmt.tprintf("%s/response", root),
		`{"allowance":{"window":{"usedPercent":1},"weekly":{"usedPercent":null}}}`) == nil)
	p := select(t, &owner, &b)
	o := query.acquire(&owner, p)
	r := query.publish(&owner, p, o, fence(p))
	testing.expect_value(t, r, query.Result{code = .Malformed})
	testing.expect_value(t, query.prepare(&owner, previous, o).code, q.Code.Superseded)
}

@(test)
checked_projection_keeps_numeric_boundaries_and_nulls :: proc(t: ^testing.T) {
	root := fixture_root(t)
	defer testing.expect_value(t, os.remove_all(root), nil)
	clock := Clock{origin = time.tick_now(), mono = 1, utc = 1000}
	owner: query.Owner
	assert(query.init(&owner, 3, {&clock, sample}) == .Ok)
	defer query.stop(&owner)

	exe := fixture(t, root, "maximum", "muse", "allowance",
		`printf '%s' '{"allowance":{"window":{"usedPercent":1000000000,"resetsAtMs":253402300799999}}}'`)
	b := binding("blue", .Muse, .Allowance, root, exe, 7, 1)
	p := select(t, &owner, &b)
	o := query.acquire(&owner, p)
	r := query.prepare(&owner, p, o)
	v, ok := query.view(r)
	testing.expect(t, ok)
	testing.expect_value(t, v.snapshot.windows[0].used_percent, q.Optional_U64{true, 1_000_000_000_000_000})
	testing.expect_value(t, v.snapshot.windows[0].reset_ms, q.Optional_U64{true, 253_402_300_799_999})
	for bad in ([2]u64{1_000_000_000_000_001, max(u64)}) {
		invalid := r
		invalid.snapshot.windows[0].used_percent.value = bad
		_, accepted := query.view(invalid)
		testing.expect(t, !accepted)
	}

	exe = fixture(t, root, "credit", "codex", "wham",
		`printf '%s' '{"credits":{"has_credits":false,"balance":"0"}}'`)
	b = binding("blue", .Codex, .Wham, root, exe, 7, 2)
	p = select(t, &owner, &b)
	o = query.acquire(&owner, p)
	r = query.publish(&owner, p, o, fence(p))
	v, ok = query.view(r)
	testing.expect(t, ok)
	testing.expect(t, v.snapshot.window_count == 0 && v.snapshot.credits.present && !v.headroom.present)
	testing.expect_value(t, v.snapshot.credits.enabled, q.Optional_Bool{true, false})
	testing.expect_value(t, v.snapshot.credits.balance, q.Optional_U64{true, 0})
	_, mesh := query.mesh_headroom(r)
	testing.expect(t, !mesh)
}
