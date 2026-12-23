#+test
package connector_host

// Pure decision tests. No filesystem, no clock, no handler: the effects of an invocation
// are counters.

import "core:testing"

@(private = "file")
pin_a :: proc() -> Digest {
	d: Digest
	for i in 0 ..< DIGEST_BYTES {d[i] = u8(i + 1)}
	return d
}

@(private = "file")
pin_b :: proc() -> Digest {
	d := pin_a()
	d[0] = 99
	return d
}

@(private = "file")
store_x :: proc() -> Digest {
	d: Digest
	d[0] = 7
	return d
}

@(private = "file")
target_x :: proc() -> Digest {
	d: Digest
	d[0] = 9
	return d
}

@(private = "file")
fresh :: proc() -> Slot {
	return Slot{route = 1}
}

@(private = "file")
install :: proc(s: Slot, release: u32, pin: Digest, gen: u64) -> (Slot, Reason) {
	return apply(s, Change_Request{kind = .Install, expected_generation = gen, release = release, new_pin = pin, linked_pin = pin})
}

@(private = "file")
activate :: proc(s: Slot, now, expiry: u64, gen: u64, pin: Digest) -> (Slot, Reason) {
	g := Grant{owner = 501, store = store_x(), expiry = expiry, target = target_x(), input_cap = 100, output_cap = 50}
	return apply(s, Change_Request{kind = .Activate, expected_generation = gen, expected_pin = pin, grant = g, ceilings = {input = 100, output = 50}, now = now})
}

@(private = "file")
request_for :: proc(s: Slot, now: u64) -> Request {
	return Request {
		owner      = 501,
		store      = store_x(),
		route      = s.route,
		release    = s.release,
		pin        = s.pin,
		generation = s.generation,
		target     = target_x(),
		input_size = 10,
		input_cap  = 100,
		output_cap = 50,
		now        = now,
	}
}

@(private = "file")
active_slot :: proc(t: ^testing.T) -> Slot {
	s, r := install(fresh(), 1, pin_a(), 0)
	testing.expect_value(t, r, Reason.None)
	s, r = activate(s, 1000, 2000, 1, pin_a())
	testing.expect_value(t, r, Reason.None)
	return s
}

@(test)
lifecycle_generations_and_floor :: proc(t: ^testing.T) {
	s, r := install(fresh(), 2, pin_a(), 0)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, s.generation, u64(1))
	testing.expect_value(t, s.state, Slot_State.Inactive)
	s, r = activate(s, 1000, 2000, 1, pin_a())
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, s.generation, u64(2))
	testing.expect_value(t, s.grant.generation, u64(2))
	testing.expect_value(t, s.grant.issued, u64(1000))
	s, r = apply(s, Change_Request{kind = .Revoke, expected_generation = 2, expected_pin = pin_a()})
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, s.grant, Grant{})
	testing.expect_value(t, s.state, Slot_State.Revoked)
	// Upgrade needs a strictly newer release.
	_, r = apply(s, Change_Request{kind = .Upgrade, expected_generation = 3, expected_pin = pin_a(), release = 2, new_pin = pin_b(), linked_pin = pin_b()})
	testing.expect_value(t, r, Reason.Downgrade)
	_, r = apply(s, Change_Request{kind = .Upgrade, expected_generation = 3, expected_pin = pin_a(), release = 1, new_pin = pin_b(), linked_pin = pin_b()})
	testing.expect_value(t, r, Reason.Downgrade)
	s, r = activate(s, 1500, 3000, 3, pin_a())
	testing.expect_value(t, r, Reason.None)
	s, r = apply(s, Change_Request{kind = .Remove, expected_generation = 4, expected_pin = pin_a()})
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, s.state, Slot_State.Absent)
	testing.expect_value(t, s.floor, u32(2))
	testing.expect_value(t, s.generation, u64(5))
	testing.expect_value(t, s.grant, Grant{})
	// Reinstall below the tombstone floor is a downgrade, at the floor it gets a fresh generation.
	_, r = install(s, 1, pin_a(), 5)
	testing.expect_value(t, r, Reason.Downgrade)
	s, r = install(s, 2, pin_a(), 5)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, s.generation, u64(6))
}

@(test)
upgrade_clears_grant :: proc(t: ^testing.T) {
	s := active_slot(t)
	n, r := apply(s, Change_Request{kind = .Upgrade, expected_generation = 2, expected_pin = pin_a(), release = 2, new_pin = pin_b(), linked_pin = pin_b()})
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, n.state, Slot_State.Inactive)
	testing.expect_value(t, n.grant, Grant{})
	testing.expect_value(t, n.generation, u64(3))
	// The old approval cannot follow the release.
	testing.expect_value(t, admit(n, Ceilings{100, 50}, request_for(s, 1500)), Reason.Not_Active)
}

@(test)
change_refusals :: proc(t: ^testing.T) {
	s := active_slot(t)
	check :: proc(t: ^testing.T, s: Slot, req: Change_Request, want: Reason, what: string) {
		n, r := apply(s, req)
		testing.expectf(t, r == want, "%s: got %v want %v", what, r, want)
		testing.expectf(t, n == s, "%s: refused change altered the slot", what)
	}
	check(t, s, {kind = .Revoke, expected_generation = 1, expected_pin = pin_a()}, .Stale, "stale generation")
	check(t, s, {kind = .Revoke, expected_generation = 2, expected_pin = pin_b()}, .Substituted, "wrong pin")
	check(t, s, {kind = .Install, expected_generation = 2, expected_pin = pin_a(), release = 1, new_pin = pin_a(), linked_pin = pin_a()}, .Bad_State, "install over active")
	check(t, s, {kind = .Activate, expected_generation = 2, expected_pin = pin_a(), now = 1500}, .Bad_State, "activate active")
	inactive := Slot{route = 1, state = .Inactive, generation = 1, release = 1, floor = 1, pin = pin_a()}
	g := Grant{expiry = 1000, input_cap = 100, output_cap = 50}
	check(t, inactive, {kind = .Activate, expected_generation = 1, expected_pin = pin_a(), grant = g, ceilings = {100, 50}, now = 1000}, .Expired, "equal expiry")
	check(t, inactive, {kind = .Activate, expected_generation = 1, expected_pin = pin_a(), grant = {expiry = 2000, input_cap = 101, output_cap = 50}, ceilings = {100, 50}, now = 1000}, .Limit, "cap over ceiling")
	check(t, inactive, {kind = .Activate, expected_generation = 1, expected_pin = pin_a(), grant = {expiry = 2000, input_cap = 0, output_cap = 50}, ceilings = {100, 50}, now = 1000}, .Limit, "zero cap")
	check(t, inactive, {kind = .Revoke, expected_generation = 1, expected_pin = pin_a()}, .Bad_State, "revoke inactive")
	check(t, fresh(), {kind = .Remove}, .Bad_State, "remove absent")
	check(t, fresh(), {kind = .Install, release = 1, new_pin = pin_a(), linked_pin = pin_b()}, .Substituted, "pin differs from linked")
	check(t, fresh(), {kind = .Install, release = 0, new_pin = pin_a(), linked_pin = pin_a()}, .Downgrade, "release zero")
	maxed := Slot{route = 1, state = .Inactive, generation = max(u64), release = 1, floor = 1, pin = pin_a()}
	check(t, maxed, {kind = .Remove, expected_generation = max(u64), expected_pin = pin_a()}, .Exhausted, "generation overflow")
}

@(test)
admit_binds_every_field :: proc(t: ^testing.T) {
	s := active_slot(t)
	c := Ceilings{100, 50}
	ok := request_for(s, 1500)
	testing.expect_value(t, admit(s, c, ok), Reason.None)
	each :: proc(t: ^testing.T, s: Slot, c: Ceilings, req: Request, want: Reason, what: string) {
		testing.expect_value(t, admit(s, c, req), want)
		if admit(s, c, req) != want {testing.expect(t, false, what)}
	}
	r := ok; r.owner = 502; each(t, s, c, r, .Wrong_Owner, "owner")
	r = ok; r.store[0] = 8; each(t, s, c, r, .Wrong_Store, "store")
	r = ok; r.generation = 1; each(t, s, c, r, .Stale, "generation")
	r = ok; r.route = 0; each(t, s, c, r, .Substituted, "route")
	r = ok; r.release = 2; each(t, s, c, r, .Substituted, "release")
	r = ok; r.pin = pin_b(); each(t, s, c, r, .Substituted, "pin")
	r = ok; r.target[0] = 1; each(t, s, c, r, .Target_Changed, "target")
	r = ok; r.now = 999; each(t, s, c, r, .Clock, "before issue")
	r = ok; r.now = 2000; each(t, s, c, r, .Expired, "equal expiry")
	r = ok; r.now = 1999; each(t, s, c, r, .None, "last second")
	stale := s
	stale.grant.generation = 1
	each(t, stale, c, ok, .Stale, "grant generation")
	for state in ([]Slot_State{.Absent, .Inactive, .Revoked}) {
		n := s
		n.state = state
		each(t, n, c, ok, .Not_Active, "state")
	}
}

@(test)
admit_limits_have_exact_boundaries :: proc(t: ^testing.T) {
	s := active_slot(t)
	c := Ceilings{100, 50}
	r := request_for(s, 1500)
	r.input_size, r.input_cap = 99, 100
	testing.expect_value(t, admit(s, c, r), Reason.None)
	r.input_size = 100
	testing.expect_value(t, admit(s, c, r), Reason.None)
	r.input_size = 101
	testing.expect_value(t, admit(s, c, r), Reason.Limit)
	r.input_size, r.input_cap = 10, 101
	testing.expect_value(t, admit(s, c, r), Reason.Limit)
	r.input_cap, r.output_cap = 100, 51
	testing.expect_value(t, admit(s, c, r), Reason.Limit)
	r.output_cap = 50
	// The grant can never exceed the linked ceiling.
	lower := Ceilings{99, 50}
	testing.expect_value(t, admit(s, lower, r), Reason.Limit)
	r.input_size = max(u64)
	testing.expect_value(t, admit(s, c, r), Reason.Limit)
}

Counter :: struct {
	now:        [8]u64,
	calls_now:  int,
	cancel_at:  int, // cancelled() returns true from this call on, 0 means never
	cancel_n:   int,
	status:     Dispatch_Status,
	dispatched: u32,
	clock_ok:   bool,
}

@(private = "file")
hooks_of :: proc(self: ^Counter) -> Hooks {
	return Hooks {
		ctx = self,
		now = proc(ctx: rawptr) -> (u64, bool) {
			c := (^Counter)(ctx)
			i := min(c.calls_now, len(c.now) - 1)
			c.calls_now += 1
			return c.now[i], c.clock_ok
		},
		cancelled = proc(ctx: rawptr) -> bool {
			c := (^Counter)(ctx)
			c.cancel_n += 1
			return c.cancel_at != 0 && c.cancel_n >= c.cancel_at
		},
		dispatch = proc(ctx: rawptr) -> Dispatch_Status {
			c := (^Counter)(ctx)
			c.dispatched += 1
			return c.status
		},
	}
}

@(private = "file")
counter :: proc() -> Counter {
	c := Counter{clock_ok = true}
	for i in 0 ..< len(c.now) {c.now[i] = 1500}
	return c
}

@(test)
invoke_dispatches_once_and_confirms :: proc(t: ^testing.T) {
	s := active_slot(t)
	c := counter()
	out := decide_invoke(s, {100, 50}, request_for(s, 0), .Ready, hooks_of(&c))
	testing.expect_value(t, out, Outcome{reason = .None, calls = 1, confirmed = true})
	testing.expect_value(t, c.dispatched, u32(1))
}

@(test)
invoke_refusals_run_zero_handlers :: proc(t: ^testing.T) {
	s := active_slot(t)
	base := request_for(s, 0)
	cases := [?]struct {
		name: string,
		mut:  proc(r: ^Request),
		want: Reason,
	} {
		{"owner", proc(r: ^Request) {r.owner = 1}, .Wrong_Owner},
		{"store", proc(r: ^Request) {r.store[1] = 1}, .Wrong_Store},
		{"generation", proc(r: ^Request) {r.generation = 9}, .Stale},
		{"pin", proc(r: ^Request) {r.pin[3] = 0}, .Substituted},
		{"target", proc(r: ^Request) {r.target[2] ~= 1}, .Target_Changed},
		{"oversize", proc(r: ^Request) {r.input_size = 101}, .Limit},
	}
	for tc in cases {
		c := counter()
		r := base
		tc.mut(&r)
		out := decide_invoke(s, {100, 50}, r, .Ready, hooks_of(&c))
		testing.expectf(t, out.reason == tc.want && out.calls == 0 && !out.confirmed, "%s: %v", tc.name, out)
		testing.expectf(t, c.dispatched == 0, "%s dispatched", tc.name)
	}
	// Equal expiry at admission.
	c := counter()
	c.now[0] = 2000
	out := decide_invoke(s, {100, 50}, base, .Ready, hooks_of(&c))
	testing.expect_value(t, out, Outcome{reason = .Expired})
	// Unresolved ambiguity refuses before the clock.
	c = counter()
	out = decide_invoke(s, {100, 50}, base, .Unknown, hooks_of(&c))
	testing.expect_value(t, out, Outcome{reason = .Unknown_Write})
	testing.expect_value(t, c.calls_now, 0)
	// Unavailable clock and observed rollback.
	c = counter()
	c.clock_ok = false
	out = decide_invoke(s, {100, 50}, base, .Ready, hooks_of(&c))
	testing.expect_value(t, out, Outcome{reason = .Clock})
	c = counter()
	c.now[0], c.now[1] = 1600, 1500
	out = decide_invoke(s, {100, 50}, base, .Ready, hooks_of(&c))
	testing.expect_value(t, out.reason, Reason.Clock)
	testing.expect_value(t, c.dispatched, u32(0))
}

@(test)
invoke_cancellation_edges :: proc(t: ^testing.T) {
	s := active_slot(t)
	base := request_for(s, 0)
	// Before entry: no clock, no dispatch.
	c := counter()
	c.cancel_at = 1
	out := decide_invoke(s, {100, 50}, base, .Ready, hooks_of(&c))
	testing.expect_value(t, out, Outcome{reason = .Cancelled})
	testing.expect_value(t, c.calls_now, 0)
	// After admission, before dispatch.
	c = counter()
	c.cancel_at = 2
	out = decide_invoke(s, {100, 50}, base, .Ready, hooks_of(&c))
	testing.expect_value(t, out, Outcome{reason = .Cancelled})
	testing.expect_value(t, c.dispatched, u32(0))
	// During the call: one call, never confirmed.
	c = counter()
	c.cancel_at = 3
	out = decide_invoke(s, {100, 50}, base, .Ready, hooks_of(&c))
	testing.expect_value(t, out, Outcome{reason = .Cancelled, calls = 1})
	// The handler reports it was cancelled.
	c = counter()
	c.status = .Cancelled
	out = decide_invoke(s, {100, 50}, base, .Ready, hooks_of(&c))
	testing.expect_value(t, out, Outcome{reason = .Cancelled, calls = 1})
}

@(test)
invoke_completion_edges :: proc(t: ^testing.T) {
	s := active_slot(t)
	base := request_for(s, 0)
	// Expiry on return: the handler ran once but nothing is confirmed.
	c := counter()
	c.now[0], c.now[1], c.now[2] = 1500, 1500, 2000
	out := decide_invoke(s, {100, 50}, base, .Ready, hooks_of(&c))
	testing.expect_value(t, out, Outcome{reason = .Expired, calls = 1})
	for tc in ([]struct {
			status: Dispatch_Status,
			reason: Reason,
		}{{.Handler_Failed, .Handler}, {.Limit, .Limit}, {.Allocation, .Allocation}}) {
		c = counter()
		c.status = tc.status
		out = decide_invoke(s, {100, 50}, base, .Ready, hooks_of(&c))
		testing.expect_value(t, out, Outcome{reason = tc.reason, calls = 1})
	}
}

@(test)
unknown_publication_blocks_until_reopen :: proc(t: ^testing.T) {
	old := active_slot(t)
	next, _ := apply(old, Change_Request{kind = .Revoke, expected_generation = 2, expected_pin = pin_a()})
	cell := Cell{slot = old}
	amb, r, confirmed := publish_result(cell, next, .Ambiguous)
	cell = amb
	testing.expect_value(t, r, Reason.Unknown_Write)
	testing.expect(t, !confirmed)
	testing.expect_value(t, cell.mode, Mode.Unknown)
	// Nothing proceeds on an unresolved ambiguity.
	_, r2, c2 := publish_result(cell, next, .Done)
	testing.expect_value(t, r2, Reason.Unknown_Write)
	testing.expect(t, !c2)
	_, why := reopen(cell, .Other)
	testing.expect_value(t, why, Reason.Corrupt)
	won, why2 := reopen(cell, .New)
	testing.expect_value(t, why2, Reason.None)
	testing.expect_value(t, won.slot, next)
	kept, why3 := reopen(cell, .Old)
	testing.expect_value(t, why3, Reason.None)
	testing.expect_value(t, kept.slot, old)
	// A failed publication keeps the old head and confirms nothing.
	f, rf, cf := publish_result(Cell{slot = old}, next, .Failed)
	testing.expect_value(t, f.slot, old)
	testing.expect_value(t, rf, Reason.IO)
	testing.expect(t, !cf)
	_, why4 := reopen(Cell{slot = old}, .New)
	testing.expect_value(t, why4, Reason.Bad_State)
}

@(test)
civil_time_vectors :: proc(t: ^testing.T) {
	good := [?]struct {
		text: string,
		unix: u64,
	}{{"1970-01-02T00:00:00Z", 86400}, {"2000-02-29T12:00:00Z", 951825600}, {"2024-12-31T23:59:59Z", 1735689599}, {"2038-01-19T03:14:08Z", 2147483648}}
	for g in good {
		v, ok := parse_utc(g.text)
		testing.expectf(t, ok && v == g.unix, "%s -> %d", g.text, v)
		buf: [20]u8
		testing.expect_value(t, format_utc(g.unix, buf[:]), g.text)
	}
	for bad in ([]string{"", "1970-01-01T00:00:00Z", "2023-02-29T00:00:00Z", "2024-13-01T00:00:00Z", "2024-01-01 00:00:00Z", "2024-01-01T24:00:00Z", "2024-01-01T00:00:00+00:00", "2024-1-01T00:00:00Z", "1969-12-31T23:59:59Z"}) {
		_, ok := parse_utc(bad)
		testing.expectf(t, !ok, "%q", bad)
	}
}

@(test)
decimal_vectors :: proc(t: ^testing.T) {
	for good in ([]string{"1", "10", "18446744073709551615"}) {
		_, ok := parse_decimal(good, false)
		testing.expectf(t, ok, "%s", good)
	}
	for bad in ([]string{"", "0", "01", "+1", "-1", "1 ", "18446744073709551616", "99999999999999999999", "1e3"}) {
		_, ok := parse_decimal(bad, false)
		testing.expectf(t, !ok, "%q", bad)
	}
	v, ok := parse_decimal("0", true)
	testing.expect(t, ok && v == 0)
	_, ok = parse_decimal("00", true)
	testing.expect(t, !ok)
}

@(test)
codec_round_trip_and_strict_decode :: proc(t: ^testing.T) {
	h := Header{owner = 501, device = 5, inode = 77, watermark = 123}
	for i in 0 ..< 16 {h.incarnation[i] = u8(i + 1)}
	img := fresh_image(h)
	buf: [IMAGE_BYTES]u8
	testing.expect_value(t, encode(img, buf[:]), IMAGE_BYTES)
	back, why := decode(buf[:])
	testing.expect_value(t, why, Reason.None)
	testing.expect(t, back == img)
	// Canonical: re-encoding gives the same bytes.
	again: [IMAGE_BYTES]u8
	_ = encode(back, again[:])
	testing.expect(t, buf == again)
	// Every single byte flip, a truncation and a trailing byte are corrupt.
	for i in 0 ..< IMAGE_BYTES {
		bad := buf
		bad[i] ~= 1
		_, w := decode(bad[:])
		testing.expectf(t, w == .Corrupt, "flip at %d", i)
	}
	_, w := decode(buf[:IMAGE_BYTES - 1])
	testing.expect_value(t, w, Reason.Corrupt)
	long: [IMAGE_BYTES + 1]u8
	copy(long[:], buf[:])
	_, w = decode(long[:])
	testing.expect_value(t, w, Reason.Corrupt)
	_, w = decode(nil)
	testing.expect_value(t, w, Reason.Corrupt)
	// Store identity depends on owner, device, inode and incarnation.
	id := store_id(h)
	for variant in 0 ..< 4 {
		g := h
		switch variant {
		case 0: g.owner += 1
		case 1: g.device += 1
		case 2: g.inode += 1
		case 3: g.incarnation[15] ~= 1
		}
		testing.expectf(t, store_id(g) != id, "variant %d", variant)
	}
}

@(test)
parse_is_closed :: proc(t: ^testing.T) {
	p: Parsed
	hex := "0102030405060708091011121314151617181920212223242526272829303132"
	good := [][]string {
		{"list"},
		{"create", "--store", "/s"},
		{"install", "--store", "/s", "--store-id", hex, "--operation", "noko.pdf.info", "--release", "1", "--generation", "0", "--pin", hex},
		{"revoke", "--store", "/s", "--store-id", hex, "--operation", "noko.pdf.info", "--generation", "2", "--pin", hex},
		{"-h"},
		{"invoke", "--help"},
	}
	for g in good {testing.expectf(t, parse(g, &p), "%v", g)}
	bad := [][]string {
		{},
		{"unknown"},
		{"list", "extra"},
		{"create"},
		{"create", "--store"},
		{"create", "--store", "/s", "--store", "/s"},
		{"create", "--store=/s"},
		{"create", "--store", "/s", "--file", "x"},
		{"create", "--store", "-x"},
		{"revoke", "--store", "/s", "--store-id", hex, "--operation", "noko.pdf.info", "--generation", "01", "--pin", hex},
		{"revoke", "--store", "/s", "--store-id", hex, "--operation", "noko.pdf.info", "--generation", "2", "--pin", "zz"},
		{"revoke", "--store", "/s", "--store-id", hex, "--operation", "noko.pdf.info", "--generation", "2", "--pin", hex, "--authorize-read"},
		{"invoke", "--store", "/s", "--store-id", hex, "--operation", "noko.pdf.info", "--generation", "2", "--pin", hex, "--directory", "/d", "--file", "a", "--authorize-read"},
		{"-h", "list"},
		{"list", "--help", "x"},
	}
	for b in bad {testing.expectf(t, !parse(b, &p), "%v", b)}
	// Activation alone accepts the read approval and requires every field.
	act := []string{"activate", "--store", "/s", "--store-id", hex, "--operation", "noko.pdf.info", "--generation", "1", "--pin", hex, "--directory", "/d", "--file", "a.pdf", "--content-digest", hex, "--expires", "2038-01-19T03:14:08Z"}
	testing.expect(t, !parse(act, &p))
	full := make([dynamic]string, context.temp_allocator)
	append(&full, ..act)
	append(&full, "--authorize-read")
	testing.expect(t, parse(full[:], &p))
	testing.expect_value(t, p.expires, u64(2147483648))
}
