#+test
package webauth

import "core:testing"

@(private = "file")
SECOND :: NS_PER_SECOND

@(private = "file")
ceremony_id :: proc(byte_value: u8) -> (id: Ceremony_Id) {
	secret: [32]u8
	for &b in secret {b = byte_value}
	_, _ = base64url_encode(id[:], secret[:])
	return
}

@(test)
ceremonies_are_single_use_and_expire_at_the_boundary :: proc(t: ^testing.T) {
	runtime: Runtime
	runtime_init(&runtime)
	defer runtime_destroy(&runtime)
	first, second := ceremony_id(1), ceremony_id(2)
	testing.expect_value(t, begin_login(&runtime, first, {}, 0), Error.None)
	testing.expect_value(t, begin_login(&runtime, first, {}, 0), Error.Unavailable)
	_, used := take_ceremony(&runtime, string(first[:]), .Login, CEREMONY_TTL_SECONDS * SECOND - 1)
	testing.expect_value(t, used, Error.None)
	_, again := take_ceremony(&runtime, string(first[:]), .Login, 1)
	testing.expect_value(t, again, Error.Expired)

	testing.expect_value(t, begin_login(&runtime, second, {}, 0), Error.None)
	_, late := take_ceremony(&runtime, string(second[:]), .Login, CEREMONY_TTL_SECONDS * SECOND)
	testing.expect_value(t, late, Error.Expired)

	testing.expect_value(t, begin_login(&runtime, second, {}, 0), Error.None)
	_, wrong := take_ceremony(&runtime, string(second[:]), .Registration, 1)
	testing.expect_value(t, wrong, Error.Invalid_Request)
	_, gone := take_ceremony(&runtime, string(second[:]), .Login, 1)
	testing.expect_value(t, gone, Error.Expired)
	_, malformed := take_ceremony(&runtime, "short", .Login, 1)
	testing.expect_value(t, malformed, Error.Expired)
	testing.expect_value(t, begin_login(&runtime, first, {}, max(i64)), Error.Unavailable)
}

@(test)
starts_and_pending_ceremonies_are_bounded :: proc(t: ^testing.T) {
	runtime: Runtime
	runtime_init(&runtime)
	defer runtime_destroy(&runtime)
	for _ in 0 ..< MAX_STARTS_PER_MINUTE {
		testing.expect_value(t, admit_start(&runtime, SECOND), Error.None)
	}
	testing.expect_value(t, admit_start(&runtime, SECOND), Error.Capacity)
	testing.expect_value(t, admit_start(&runtime, SECOND + START_WINDOW_SECONDS * SECOND - 1), Error.Capacity)
	testing.expect_value(t, admit_start(&runtime, SECOND + START_WINDOW_SECONDS * SECOND), Error.None)

	small: Runtime
	policy := DEFAULT_POLICY
	policy.max_pending = 1
	runtime_init(&small, policy)
	defer runtime_destroy(&small)
	testing.expect_value(t, admit_start(&small, 0), Error.None)
	testing.expect_value(t, begin_login(&small, ceremony_id(1), {}, 0), Error.None)
	testing.expect_value(t, admit_start(&small, 1), Error.Capacity)
	testing.expect_value(t, admit_start(&small, CEREMONY_TTL_SECONDS * SECOND), Error.None)
}

@(test)
decisions_and_error_statuses_are_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, session_admit_decision(MAX_SESSIONS - 1, MAX_SESSIONS), Error.None)
	testing.expect_value(t, session_admit_decision(MAX_SESSIONS, MAX_SESSIONS), Error.Capacity)
	for bits in 0 ..< 16 {
		exists, enabled := bits & 1 != 0, bits & 2 != 0
		known, revoked := bits & 4 != 0, bits & 8 != 0
		admitted := subject_admit_decision(exists, enabled, known, revoked) == .None
		testing.expect_value(t, admitted, exists && enabled && known && !revoked)
	}
	testing.expect(t, sign_count_admit(0, 0, false, false))
	testing.expect(t, sign_count_admit(1, 2, true, true))
	testing.expect(t, !sign_count_admit(2, 2, false, false))
	testing.expect(t, !sign_count_admit(2, 1, false, false))
	testing.expect(t, !sign_count_admit(2, 0, false, false))
	testing.expect(t, !sign_count_admit(0, 1, false, true))
	statuses := [?]struct {
		err:    Error,
		status: int,
		code:   string,
	} {
		{.Capacity, 429, "capacity"},
		{.Expired, 410, "expired"},
		{.Unauthorized, 401, "unauthorized"},
		{.Not_Found, 401, "unauthorized"},
		{.Invalid_Request, 400, "invalid_request"},
		{.Unavailable, 503, "service_unavailable"},
		{.Invalid_Origin, 503, "service_unavailable"},
	}
	for row in statuses {
		testing.expect_value(t, auth_error_status(row.err), row.status)
		testing.expect_value(t, auth_error_code(row.err), row.code)
	}
}

@(test)
encodings_are_canonical_and_cbor_is_bounded :: proc(t: ^testing.T) {
	out: [8]u8
	text, ok := base64url_encode(out[:], {0xFF})
	testing.expect(t, ok && text == "_w")
	decoded: [8]u8
	n, good := base64url_decode(decoded[:], "_w")
	testing.expect(t, good && n == 1 && decoded[0] == 0xFF)
	for bad in ([]string{"_x", "_w==", "a", "+w"}) {
		_, accepted := base64url_decode(decoded[:], bad)
		testing.expectf(t, !accepted, "accepted %q", bad)
	}
	testing.expect_value(t, rp_id_of("https://noko.example.test:8443"), "noko.example.test")
	refused := [][]u8 {
		{0x9F, 0xFF}, // indefinite array
		{0xA2, 0x01, 0x01, 0x01, 0x02}, // duplicate key
		{0xC0, 0x00}, // tag
		{0xFA, 0, 0, 0, 0}, // float
		{0x5A, 0xFF, 0xFF, 0xFF, 0xFF}, // length past the end
	}
	for data in refused {
		_, _, accepted := cbor_decode(data, context.temp_allocator)
		testing.expectf(t, !accepted, "accepted %x", data)
	}
	deep: [MAX_CBOR_DEPTH + 2]u8
	for &b in deep {b = 0x81}
	deep[len(deep) - 1] = 0
	_, _, too_deep := cbor_decode(deep[:], context.temp_allocator)
	testing.expect(t, !too_deep)
}
