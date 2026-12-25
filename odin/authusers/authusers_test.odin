#+test
package authusers

import "core:strings"
import "core:testing"

@(private = "file")
digest_at :: proc(index: int) -> (d: Digest) {
	for i in 0 ..< len(d) {d[i] = 'A'}
	d[0] = u8('A' + index % 26)
	d[1] = u8('A' + index / 26 % 26)
	d[2] = u8('A' + index / 676 % 26)
	return
}

@(private = "file")
id_at :: proc(index: int) -> (id: Id) {
	id[0] = u8(index)
	id[1] = u8(index >> 8)
	id[15] = 1
	return
}

@(private = "file")
SECOND :: i64(1_000_000_000)

@(test)
names_are_trimmed_and_bounded :: proc(t: ^testing.T) {
	testing.expect_value(t, trim_name(" \t\u00a0ada\u3000\n"), "ada")
	testing.expect_value(t, trim_name("\u2003 \u2028"), "")
	long := strings.repeat("a", 101)
	defer delete(long)
	testing.expect(t, valid_name(long[:100]))
	testing.expect(t, !valid_name(long))
	testing.expect(t, valid_name("Ada \"L\" \\ é"))
	for name in ([?]string{"", " ada", "ada ", "a\tb", "a\x7fb", "a\u0085b", "a\u009fb"}) {
		testing.expectf(t, !valid_name(name), "admitted %q", name)
	}
}

@(test)
origins_are_admitted_exactly :: proc(t: ^testing.T) {
	admitted := [?][2]string {
		{"https://noko.example.test", "https://noko.example.test"},
		{"https://Noko.Example.TEST:443", "https://noko.example.test"},
		{"https://noko.example.test:8443", "https://noko.example.test:8443"},
		{"http://localhost", "http://localhost"},
		{"http://localhost:80", "http://localhost"},
		{"http://LocalHost:8787", "http://localhost:8787"},
		{"https://localhost:65535", "https://localhost:65535"},
	}
	for pair in admitted {
		origin, ok := parse_origin(pair[0])
		testing.expectf(t, ok, "refused %q", pair[0])
		testing.expect_value(t, origin_text(&origin), pair[1])
	}
	refused := [?]string {
		"", "noko.example.test", "ftp://a.test", "HTTPS://a.test", "http://a.test", "https://", "https://127.0.0.1",
		"https://[::1]", "https://a.0x7f", "https://a..test", "https://a.test.", "https://-a.test", "https://a-.test",
		"https://a_b.test", "https://a.test:", "https://a.test:0", "https://a.test:65536", "https://a.test:x",
		"https://user@a.test", "https://a.test/", "https://a.test/p", "https://a.test?q", "https://a.test#f",
		"https://a%2e.test", "https://a.test\\", "https://a.test ", " https://a.test", "https://a.test\n",
		"https://é.test",
	}
	for value in refused {
		_, ok := parse_origin(value)
		testing.expectf(t, !ok, "admitted %q", value)
	}
	label := strings.repeat("a", 64)
	defer delete(label)
	at_limit := strings.concatenate({"https://", label[:63]})
	defer delete(at_limit)
	over := strings.concatenate({"https://", label})
	defer delete(over)
	_, fits := parse_origin(at_limit)
	_, too_long := parse_origin(over)
	testing.expect(t, fits && !too_long)
	// A 253 byte host is admitted and 254 bytes are refused.
	longest := strings.concatenate({"https://", label[:63], ".", label[:63], ".", label[:63], ".", label[:61]})
	defer delete(longest)
	beyond := strings.concatenate({longest, "a"})
	defer delete(beyond)
	_, longest_ok := parse_origin(longest)
	_, beyond_ok := parse_origin(beyond)
	testing.expect(t, longest_ok && !beyond_ok)
}

@(test)
expiry_is_strict :: proc(t: ^testing.T) {
	state: State
	defer destroy(&state)
	start := 1000 * SECOND
	late: State
	defer destroy(&late)
	testing.expect_value(t, invite(&late, "ada", id_at(1), digest_at(0), start), Change{.Ok, true})
	testing.expect_value(t, invite(&late, "ada", id_at(1), digest_at(0), start + 901 * SECOND), Change{.Ok, true})
	testing.expect_value(t, len(late.invitations), 1)
	testing.expect_value(t, invite(&state, "ada", id_at(1), digest_at(0), start), Change{.Ok, true})
	testing.expect_value(t, state.invitations[0].expires, start + 900 * SECOND)
	// One second before the deadline the first invitation survives.
	testing.expect_value(t, invite(&state, "ada", id_at(2), digest_at(1), start + 899 * SECOND), Change{.Ok, true})
	testing.expect_value(t, len(state.invitations), 2)
	testing.expect_value(t, invite(&state, "ada", id_at(2), digest_at(0), start + 899 * SECOND), Change{.Collision, false})
	// At the deadline it is pruned.
	testing.expect_value(t, invite(&state, "ada", id_at(2), digest_at(2), start + 900 * SECOND), Change{.Ok, true})
	testing.expect_value(t, len(state.invitations), 2)
	testing.expect_value(t, invite(&state, "ada", id_at(2), digest_at(3), start + 1801 * SECOND), Change{.Ok, true})
	testing.expect_value(t, len(state.invitations), 1)
	testing.expect_value(t, len(state.users), 1)
	testing.expect_value(t, state.users[0].id, id_at(1))
	testing.expect_value(t, invite(&state, "ada", id_at(1), digest_at(4), max(i64) - INVITE_TTL_NS + 1), Change{.Invalid_Request, false})
	testing.expect_value(t, len(state.invitations), 1)
	testing.expect_value(t, invite(&state, "ada", id_at(1), digest_at(4), max(i64) - INVITE_TTL_NS), Change{.Ok, true})
}

@(test)
capacity_bounds_refuse_without_change :: proc(t: ^testing.T) {
	state: State
	defer destroy(&state)
	testing.expect_value(t, invite(&state, "ada", id_at(1), digest_at(0), SECOND).outcome, Outcome.Ok)
	for i in 1 ..< MAX_INVITATIONS {
		append(&state.invitations, Invitation{digest_at(i), id_at(1), 5000 * SECOND})
	}
	// 256 survivors refuse, and the refused call keeps the expired entry.
	append(&state.invitations, Invitation{digest_at(900), id_at(1), 2 * SECOND})
	state.invitations[0].expires = 5000 * SECOND
	before := len(state.invitations)
	testing.expect_value(t, invite(&state, "ada", id_at(1), digest_at(300), 10 * SECOND), Change{.Capacity, false})
	testing.expect_value(t, len(state.invitations), before)
	// 255 survivors accept one more.
	state.invitations[0].expires = 2 * SECOND
	testing.expect_value(t, invite(&state, "ada", id_at(1), digest_at(300), 10 * SECOND), Change{.Ok, true})
	testing.expect_value(t, len(state.invitations), MAX_INVITATIONS)

	full: State
	defer destroy(&full)
	names: [dynamic]string
	defer {
		for name in names {delete(name)}
		delete(names)
	}
	for i in 0 ..< MAX_USERS - 1 {
		b := strings.builder_make()
		strings.write_string(&b, "user-")
		strings.write_int(&b, i)
		append(&names, strings.to_string(b))
		append(&full.users, User{id_at(i + 1), names[i], true})
	}
	testing.expect_value(t, invite(&full, "last", id_at(2000), digest_at(1), SECOND), Change{.Ok, true})
	testing.expect_value(t, invite(&full, "over", id_at(2001), digest_at(2), SECOND), Change{.Capacity, false})
	testing.expect_value(t, invite(&full, "last", id_at(2001), digest_at(2), SECOND), Change{.Ok, true})
	testing.expect_value(t, len(full.users), MAX_USERS)
	testing.expect(t, valid_state(&full))
}

@(test)
revocation_is_idempotent_and_preserves_peers :: proc(t: ^testing.T) {
	state: State
	defer destroy(&state)
	testing.expect_value(t, invite(&state, "ada", id_at(1), digest_at(0), SECOND).outcome, Outcome.Ok)
	testing.expect_value(t, invite(&state, "bob", id_at(2), digest_at(1), SECOND).outcome, Outcome.Ok)
	testing.expect_value(t, invite(&state, "eve", id_at(1), digest_at(2), SECOND), Change{.Collision, false})
	append(&state.credentials, Credential{id = "k-ada", user = id_at(1), revoked = false}, Credential{id = "k-bob", user = id_at(2), revoked = false})
	testing.expect_value(t, revoke_user(&state, "nobody"), Change{.Missing, false})
	testing.expect_value(t, revoke_user(&state, "ada "), Change{.Missing, false})
	testing.expect_value(t, revoke_user(&state, "ada"), Change{.Ok, true})
	testing.expect_value(t, revoke_user(&state, "ada"), Change{.Ok, false})
	testing.expect(t, !state.users[0].enabled && state.users[1].enabled)
	testing.expect_value(t, len(state.invitations), 1)
	testing.expect_value(t, state.invitations[0].user, id_at(2))
	testing.expect(t, !state.credentials[0].revoked && !state.credentials[1].revoked)
	testing.expect_value(t, invite(&state, "ada", id_at(3), digest_at(3), SECOND), Change{.Disabled, false})
	testing.expect_value(t, revoke_key(&state, "k-none"), Change{.Missing, false})
	testing.expect_value(t, revoke_key(&state, "k-ada"), Change{.Ok, true})
	testing.expect_value(t, revoke_key(&state, "k-ada"), Change{.Ok, false})
	testing.expect(t, state.credentials[0].revoked && !state.credentials[1].revoked)
	testing.expect(t, valid_state(&state))
}

@(test)
time_and_id_text_round_trip :: proc(t: ^testing.T) {
	cases := [?]struct {
		ns:   i64,
		text: string,
	} {
		{0, "1970-01-01T00:00:00Z"},
		{1_800_000_000 * SECOND, "2027-01-15T08:00:00Z"},
		{951_827_696 * SECOND + 120_000_000, "2000-02-29T12:34:56.120Z"},
		{SECOND + 1_000, "1970-01-01T00:00:01.000001Z"},
		{SECOND + 1, "1970-01-01T00:00:01.000000001Z"},
	}
	for item in cases {
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		write_time(&b, item.ns, "Z")
		testing.expect_value(t, strings.to_string(b), item.text)
		ns, ok := parse_time(item.text)
		testing.expect(t, ok && ns == item.ns)
	}
	for text in ([?]string{"2027-02-29T00:00:00Z", "2027-01-15T24:00:00Z", "2027-01-15T08:00:00", "2027-01-15T08:00:00+01:00", "9999-01-01T00:00:00Z", "2027-01-15T08:00:00.Z"}) {
		_, ok := parse_time(text)
		testing.expectf(t, !ok, "admitted %q", text)
	}
	text := "00112233-4455-6677-8899-aabbccddeeff"
	id, ok := parse_id(text)
	testing.expect(t, ok)
	formatted := format_id(id)
	testing.expect_value(t, string(formatted[:]), text)
	_, short := parse_id(text[1:])
	testing.expect(t, !short)
	testing.expect(t, valid_digest("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE"))
	testing.expect(t, !valid_digest("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB"))
	testing.expect(t, !valid_digest("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="))
}
