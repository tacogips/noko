#+test
package meshrules

import "core:testing"

@(test)
health_boundaries_are_exact :: proc(t: ^testing.T) {
	cases := [?]struct {
		age:    i64,
		health: Health,
		stale:  bool,
	} {
		{0, .Online, false},
		{24_999, .Online, false},
		{25_000, .Suspected, false},
		{34_999, .Suspected, false},
		{35_000, .Offline, false},
		{44_999, .Offline, false},
		{45_000, .Offline, false},
		{45_001, .Offline, true},
	}
	now := i64(1_000_000_000)
	for c in cases {
		testing.expect_value(t, age_ms(now, now - c.age), c.age)
		testing.expect_value(t, health_of_age(c.age), c.health)
		testing.expect_value(t, is_stale(now, now - c.age), c.stale)
	}
}

@(test)
age_saturates_at_signed_extremes :: proc(t: ^testing.T) {
	testing.expect_value(t, age_ms(max(i64), min(i64)), max(i64))
	testing.expect_value(t, age_ms(min(i64), max(i64)), 0)
	testing.expect_value(t, age_ms(max(i64), -1), max(i64))
	testing.expect_value(t, age_ms(max(i64), 0), max(i64))
	testing.expect_value(t, age_ms(max(i64) - 1, -1), max(i64))
	testing.expect_value(t, age_ms(0, min(i64)), max(i64))
	testing.expect_value(t, age_ms(-1, min(i64)), max(i64))
	testing.expect_value(t, age_ms(5, 9), 0)
}

@(test)
names_and_tags_follow_the_local_grammar :: proc(t: ^testing.T) {
	for good in ([]string{"a", "local", "Env-1", "a.b_c"}) {
		testing.expectf(t, env_valid(good), "env %q", good)
	}
	for bad in ([]string{"", ".", "..", "a/b", "a b", "a:b", "a\n", "é"}) {
		testing.expectf(t, !env_valid(bad), "env %q", bad)
	}
	for good in ([]string{"nodekey:abc", "peer-test", "A:b:c"}) {
		testing.expectf(t, peer_valid(good), "peer %q", good)
	}
	for bad in ([]string{"", ":a", "a:", "a::b", "a:..", "a b", "a/b"}) {
		testing.expectf(t, !peer_valid(bad), "peer %q", bad)
	}
	for good in ([]string{"rust", "auth:cursor", "a.b_c-1"}) {
		testing.expectf(t, tag_valid(good), "tag %q", good)
	}
	for bad in ([]string{"", "Rust", "a b", "a=b", "a,b"}) {
		testing.expectf(t, !tag_valid(bad), "tag %q", bad)
	}
	bytes: [TAG_MAX + 1]u8
	for &b in bytes {
		b = 'a'
	}
	long := string(bytes[:])
	testing.expect(t, tag_valid(long[:TAG_MAX]))
	testing.expect(t, !tag_valid(long))
	many: [65]string
	for &m in many {
		m = "a"
	}
	testing.expect(t, tags_valid(many[:64]))
	testing.expect(t, !tags_valid(many[:]))
	testing.expect(t, !tags_valid(nil))
}

@(test)
socket_addresses_and_tailnet_ranges :: proc(t: ^testing.T) {
	cases := [?]struct {
		text:    string,
		parses:  bool,
		tailnet: bool,
	} {
		{"100.64.0.1:4444", true, true},
		{"100.127.255.255:0", true, true},
		{"100.63.255.255:1", true, false},
		{"100.128.0.0:1", true, false},
		{"127.0.0.1:443", true, false},
		{"0.0.0.0:443", true, false},
		{"[::]:443", true, false},
		{"[::1]:443", true, false},
		{"[fd7a:115c:a1e0::1]:65535", true, true},
		{"[fd7a:115c:a1e0:ffff:ffff:ffff:ffff:ffff]:1", true, true},
		{"[fd7a:115c:a1df::1]:1", true, false},
		{"[fd7a:115c:a1e1::1]:1", true, false},
		{"[::ffff:100.64.0.1]:1", true, true},
		{"[::ffff:100.63.0.1]:1", true, false},
		{"[::100.64.0.1]:1", true, false},
		{"100.64.0.1:65536", false, false},
		{"100.64.0.1", false, false},
		{"100.64.0.1:", false, false},
		{"100.64.0.1:1x", false, false},
		{"100.064.0.1:1", false, false},
		{"100.64.0:1", false, false},
		{"100.64.0.1.2:1", false, false},
		{"host:1", false, false},
		{"fd7a:115c:a1e0::1:1", false, false},
		{"[fd7a:115c:a1e0::1%1]:1", false, false},
		{"[1:2:3:4:5:6:7]:1", false, false},
		{"[1:2:3:4:5:6:7:8:9]:1", false, false},
		{"[1::2::3]:1", false, false},
		{"[100.64.0.1]:1", false, false},
		{"", false, false},
	}
	for c in cases {
		a, ok := parse_socket_addr(c.text)
		testing.expectf(t, ok == c.parses, "parse %q", c.text)
		if ok {
			testing.expectf(t, is_tailnet(a) == c.tailnet, "tailnet %q", c.text)
		}
	}
}

@(test)
init_decision_table :: proc(t: ^testing.T) {
	for bits in 0 ..< 32 {
		f := Init_Facts {
			exists    = bits & 1 != 0,
			same_role = bits & 2 != 0,
			same_env  = bits & 4 != 0,
			reset     = bits & 8 != 0,
			active    = bits & 16 != 0,
		}
		want := Refusal.None
		if f.reset && f.active {
			want = .Active_Work
		} else if f.exists && !f.reset && !f.same_role {
			want = .Role_Change
		} else if f.exists && !f.reset && !f.same_env {
			want = .Env_Change
		}
		v := decide_init(f)
		testing.expect_value(t, v.refusal, want)
		testing.expect_value(t, v.clear, want == .None && f.reset)
	}
}

@(test)
add_decision_table :: proc(t: ^testing.T) {
	ok := Add_Facts {
		initialized   = true,
		opposite_role = true,
		local_is_main = true,
		has_addr      = true,
	}
	testing.expect_value(t, decide_add(ok), Add_Verdict{insert = true})
	f := ok
	f.enrolled, f.same_identity = true, true
	testing.expect_value(t, decide_add(f), Add_Verdict{})
	f = ok
	f.local_is_main, f.has_addr = false, false
	testing.expect_value(t, decide_add(f), Add_Verdict{insert = true})
	f = ok
	f.initialized = false
	testing.expect_value(t, decide_add(f).refusal, Refusal.Not_Initialized)
	f = ok
	f.is_local_env = true
	testing.expect_value(t, decide_add(f).refusal, Refusal.Same_Env)
	f = ok
	f.opposite_role = false
	testing.expect_value(t, decide_add(f).refusal, Refusal.Same_Role)
	f = ok
	f.has_addr = false
	testing.expect_value(t, decide_add(f).refusal, Refusal.Addr_Required)
	f = ok
	f.enrolled = true
	testing.expect_value(t, decide_add(f).refusal, Refusal.Env_Conflict)
	f = ok
	f.peer_id_taken = true
	testing.expect_value(t, decide_add(f).refusal, Refusal.Peer_Id_Conflict)
	f = ok
	f.binding_conflict = true
	testing.expect_value(t, decide_add(f).refusal, Refusal.Binding_Conflict)
	testing.expect_value(t, decide_policy(true), Refusal.None)
	testing.expect_value(t, decide_policy(false), Refusal.Not_Enrolled)
}
