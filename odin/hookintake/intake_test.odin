#+test
package hookintake

import "core:crypto/hmac"
import "core:fmt"
import "core:testing"
import policy "./policy"

AUTH :: "127.0.0.1:4000"
NOW :: i64(1_700_000_000)

// Invented synthetic key bytes. Never a real credential.
test_key :: proc() -> (k: [32]u8) {
	for i in 0 ..< 32 {
		k[i] = u8(i + 1)
	}
	return
}

b64_enc :: proc(src: []u8) -> string {
	table := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	out := make([]u8, (len(src) + 2) / 3 * 4, context.temp_allocator)
	o := 0
	for i := 0; i < len(src); i += 3 {
		b0 := u32(src[i])
		b1 := u32(src[i + 1]) if i + 1 < len(src) else 0
		b2 := u32(src[i + 2]) if i + 2 < len(src) else 0
		v := b0 << 16 | b1 << 8 | b2
		out[o] = table[(v >> 18) & 63]
		out[o + 1] = table[(v >> 12) & 63]
		out[o + 2] = table[(v >> 6) & 63] if i + 1 < len(src) else '='
		out[o + 3] = table[v & 63] if i + 2 < len(src) else '='
		o += 4
	}
	return string(out)
}

sign :: proc(key: []u8, id, stamp, body: string, svix: bool) -> string {
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, key)
	if svix {
		hmac.update(&ctx, transmute([]u8)id)
		hmac.update(&ctx, []u8{'.'})
	}
	hmac.update(&ctx, transmute([]u8)stamp)
	hmac.update(&ctx, []u8{'.'})
	hmac.update(&ctx, transmute([]u8)body)
	tag: [32]u8
	hmac.final(&ctx, tag[:])
	return fmt.tprintf("v1,%s", b64_enc(tag[:]))
}

reg_json :: proc(profile: string) -> string {
	key := test_key()
	return fmt.tprintf(`{{"instance":"inst","source":"src","scope":"scp","kind":"push","profile":"%s","key":"%s"}}`, profile, b64_enc(key[:]))
}

make_reg :: proc(t: ^testing.T, profile: string) -> Registration {
	text := reg_json(profile)
	reg, err := decode_registration(transmute([]u8)text, {"inst", "src", "scp"}, context.temp_allocator)
	testing.expect_value(t, err, Error.None)
	return reg
}

cfg :: proc() -> Frame_Config {
	return {authority = AUTH, body_limit = 4096}
}

request :: proc(body, stamp, id_line, sig: string) -> string {
	return fmt.tprintf(
		"POST /hooks/v1 HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nHook-Timestamp: %s\r\n%sHook-Signature: %s\r\n\r\n%s",
		AUTH,
		len(body),
		stamp,
		id_line,
		sig,
		body,
	)
}

envelope :: proc(fields: string) -> string {
	return fmt.tprintf(`{{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,%s}}`, fields)
}

open :: proc(t: ^testing.T, reg: ^Registration, raw: string, clock := Clock{NOW, true}) -> (rec: Record, err: Error) {
	buf := transmute([]u8)raw
	f, ferr := frame_read(buf, cfg())
	if ferr != .None {
		return {}, ferr
	}
	testing.expect_value(t, f.state, Frame_State.Complete)
	return open_record(reg, &f.head, frame_body(buf, f), clock, 300, false, context.temp_allocator)
}

@(test)
registration_is_strict :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	reg := make_reg(t, PROFILE_SVIX)
	testing.expect_value(t, reg.key_len, 32)
	testing.expect_value(t, reg.profile, Profile.Svix_V1)
	bad := []string {
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","profile":"svix-v1"}`,
		`{"instance":"inst","instance":"inst","source":"src","scope":"scp","kind":"push","profile":"svix-v1","key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","profile":"other","key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","profile":"svix-v1","key":"AAAA"}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","profile":"svix-v1","key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","x":"y"}`,
		``,
	}
	for text in bad {
		_, err := decode_registration(transmute([]u8)text, {"inst", "src", "scp"}, context.temp_allocator)
		testing.expect_value(t, err, Error.Bad_Registration)
	}
	good := reg_json(PROFILE_SVIX)
	_, err := decode_registration(transmute([]u8)good, {"inst", "src", "other"}, context.temp_allocator)
	testing.expect_value(t, err, Error.Registration_Mismatch)
	registration_wipe(&reg)
	testing.expect_value(t, reg.key_len, 0)
}

@(test)
frame_reads_fragments_and_refuses_surplus :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	body := `{"a":1}`
	raw := request(body, "1700000000", "Hook-Id: m1\r\n", "v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
	buf := transmute([]u8)raw
	f, err := frame_read(buf[:10], cfg())
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, f.state, Frame_State.Need_Head)
	f, err = frame_read(buf[:len(buf) - 1], cfg())
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, f.state, Frame_State.Need_Body)
	longer := fmt.tprintf("%sX", raw)
	_, err = frame_read(transmute([]u8)longer, cfg())
	testing.expect_value(t, err, Error.Bad_Request)
}

@(test)
head_refuses_ambiguous_shapes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	good := "POST /hooks/v1 HTTP/1.1\r\nHost: 127.0.0.1:4000\r\nContent-Type: application/json\r\nContent-Length: 7\r\nHook-Timestamp: 1700000000\r\nHook-Signature: v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n\r\n"
	_, err := parse_head(transmute([]u8)good, cfg())
	testing.expect_value(t, err, Error.None)

	Case :: struct {
		from, to: string,
		want:     Error,
	}
	cases := []Case {
		{"POST /hooks/v1", "POST /hooks/v2", .Bad_Request},
		{"POST /hooks/v1", "POST /hooks/v1?x=1", .Bad_Request},
		{"Host: 127.0.0.1:4000", "Host: 127.0.0.1:4001", .Bad_Request},
		{"Content-Length: 7", "Content-Length: 07", .Bad_Request},
		{"Content-Length: 7", "Content-Length: 0", .Bad_Request},
		{"Content-Length: 7", "Content-Length: +7", .Bad_Request},
		{"Content-Length: 7", "Content-Length: 4097", .Too_Large},
		{"Content-Length: 7", "Content-Length: 99999999999", .Too_Large},
		{"Content-Length: 7", "Content-Length: 7\r\nContent-Length: 7", .Bad_Request},
		{"Content-Length: 7", "content-length: 7\r\nCONTENT-LENGTH: 7", .Bad_Request},
		{"Content-Length: 7", "Content-Length: 7\r\nTransfer-Encoding: chunked", .Bad_Request},
		{"Content-Length: 7", "Content-Length: 7\r\nContent-Encoding: gzip", .Bad_Request},
		{"Content-Length: 7", "Content-Length: 7\r\n folded", .Bad_Request},
		{"Content-Length: 7", "Content-Length : 7", .Bad_Request},
		{"application/json", "text/plain", .Bad_Request},
		{"Hook-Timestamp: 1700000000", "Hook-Timestamp: 01700000000", .Bad_Timestamp},
		{"Hook-Timestamp: 1700000000", "Hook-Timestamp: -5", .Bad_Timestamp},
		{"Hook-Timestamp: 1700000000", "Hook-Timestamp: 9223372036854775808", .Bad_Timestamp},
		{"Hook-Signature: v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", "Hook-Signature: v1,AAAA", .Bad_Signature_Header},
		{"Hook-Signature: v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", "Hook-Signature: v2,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", .Unauthorized},
		{"Hook-Signature: v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", "Hook-Signature: v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=  v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", .Bad_Signature_Header},
	}
	for c in cases {
		text, _ := replace_once(good, c.from, c.to)
		_, e := parse_head(transmute([]u8)text, cfg())
		testing.expectf(t, e == c.want, "case %q got %v want %v", c.to, e, c.want)
	}
}

replace_once :: proc(s, from, to: string) -> (string, bool) {
	for i := 0; i + len(from) <= len(s); i += 1 {
		if s[i:i + len(from)] == from {
			return fmt.tprintf("%s%s%s", s[:i], to, s[i + len(from):]), true
		}
	}
	return s, false
}

@(test)
svix_profile_accepts_rotation_and_refuses_tampering :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	reg := make_reg(t, PROFILE_SVIX)
	key := test_key()
	stamp := fmt.tprintf("%d", NOW)
	body := envelope(`"t":5,"payload":{"b":1,"a":2}`)
	good := sign(key[:], "msg_1", stamp, body, true)
	other := sign(key[:], "msg_2", stamp, body, true)
	raw := request(body, stamp, "Hook-Id: msg_1\r\n", fmt.tprintf("%s v1,%s", other, good[3:]))
	rec, err := open(t, &reg, raw)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, replay_key_view(&rec.replay_key), "msg_1")
	testing.expect_value(t, string(rec.canonical), `{"a":2,"b":1}`)
	req, ok := admit_request(&rec)
	testing.expect(t, ok)
	testing.expect_value(t, len(req.relay_id), 64)
	record_destroy(&rec)

	// Altered whitespace with the old tag.
	spaced, _ := replace_once(body, `"t":5`, `"t": 5`)
	raw = request(spaced, stamp, "Hook-Id: msg_1\r\n", good)
	_, err = open(t, &reg, raw)
	testing.expect_value(t, err, Error.Unauthorized)

	// Missing, bad and wrong ID.
	_, err = open(t, &reg, request(body, stamp, "", good))
	testing.expect_value(t, err, Error.Missing_Id)
	_, err = open(t, &reg, request(body, stamp, "Hook-Id: a.b\r\n", good))
	testing.expect_value(t, err, Error.Bad_Id)
	_, err = open(t, &reg, request(body, stamp, "Hook-Id: msg_2\r\n", good))
	testing.expect_value(t, err, Error.Unauthorized)
}

@(test)
timestamp_body_profile_forbids_id_and_binds_digest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	reg := make_reg(t, PROFILE_TIMESTAMP_BODY)
	key := test_key()
	stamp := fmt.tprintf("%d", NOW)
	body := envelope(`"t":5,"payload":[1]`)
	sig := sign(key[:], "", stamp, body, false)
	rec, err := open(t, &reg, request(body, stamp, "", sig))
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, rec.replay_key.len, HEX_LEN)
	record_destroy(&rec)
	_, err = open(t, &reg, request(body, stamp, "Hook-Id: x\r\n", sig))
	testing.expect_value(t, err, Error.Forbidden_Id)
}

@(test)
freshness_endpoints_are_inclusive :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	reg := make_reg(t, PROFILE_TIMESTAMP_BODY)
	key := test_key()
	body := envelope(`"t":5,"payload":null`)
	check :: proc(t: ^testing.T, reg: ^Registration, key: []u8, body: string, stamp: i64, clock: Clock, want: Error) {
		text := fmt.tprintf("%d", stamp)
		sig := sign(key, "", text, body, false)
		rec, err := open(t, reg, request(body, text, "", sig), clock)
		testing.expect_value(t, err, want)
		record_destroy(&rec)
	}
	check(t, &reg, key[:], body, NOW - 300, {NOW, true}, .None)
	check(t, &reg, key[:], body, NOW + 300, {NOW, true}, .None)
	check(t, &reg, key[:], body, NOW - 301, {NOW, true}, .Stale)
	check(t, &reg, key[:], body, NOW + 301, {NOW, true}, .Stale)
	check(t, &reg, key[:], body, NOW, {NOW, false}, .Time_Unavailable)
	check(t, &reg, key[:], body, 0, {max(i64), true}, .Stale)
}

@(test)
canonical_form_matches_core_cases :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	reg := make_reg(t, PROFILE_TIMESTAMP_BODY)
	key := test_key()
	stamp := fmt.tprintf("%d", NOW)
	run :: proc(t: ^testing.T, reg: ^Registration, key: []u8, stamp, body: string) -> (rec: Record, err: Error) {
		sig := sign(key, "", stamp, body, false)
		return open(t, reg, request(body, stamp, "", sig))
	}
	a, ea := run(t, &reg, key[:], stamp, envelope(`"t":7,"payload":{"z":{"y":1,"x":"x"},"n":123456789012345678901234567890,"arr":[3,1,2]}`))
	b, eb := run(t, &reg, key[:], stamp, envelope("\"payload\" : { \"arr\" : [3, 1, 2],\n \"n\":123456789012345678901234567890, \"z\":{\"x\":\"x\",\"y\":1} } , \"t\":7"))
	testing.expect_value(t, ea, Error.None)
	testing.expect_value(t, eb, Error.None)
	testing.expect_value(t, string(a.canonical), `{"arr":[3,1,2],"n":123456789012345678901234567890,"z":{"x":"x","y":1}}`)
	testing.expect_value(t, string(a.canonical), string(b.canonical))
	testing.expect_value(t, a.relay_id, b.relay_id)
	// Reordered arrays differ.
	c, _ := run(t, &reg, key[:], stamp, envelope(`"t":7,"payload":{"arr":[1,2,3],"n":123456789012345678901234567890,"z":{"x":"x","y":1}}`))
	testing.expect(t, a.relay_id != c.relay_id)
	// A different time changes the ID.
	d, _ := run(t, &reg, key[:], stamp, envelope(`"t":8,"payload":{"arr":[3,1,2],"n":123456789012345678901234567890,"z":{"x":"x","y":1}}`))
	testing.expect(t, a.relay_id != d.relay_id)
	record_destroy(&a)
	record_destroy(&b)
	record_destroy(&c)
	record_destroy(&d)
}

@(test)
json_refusals_after_authentication :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	reg := make_reg(t, PROFILE_TIMESTAMP_BODY)
	key := test_key()
	stamp := fmt.tprintf("%d", NOW)
	bodies := []string {
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1,"payload":{"a":1,"a":2}}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1,"t":2,"payload":1}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1.5,"payload":1}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":-0,"payload":1}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":9223372036854775808,"payload":1}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":"no","t":1,"payload":1}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1,"payload":1,"extra":1}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1,"payload":"\ud800"}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1,"payload":01}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1,"payload":[1,]}`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1,"payload":1} x`,
		`{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1,"payload":"` + "\xff" + `"}`,
	}
	for body in bodies {
		sig := sign(key[:], "", stamp, body, false)
		_, err := open(t, &reg, request(body, stamp, "", sig))
		testing.expectf(t, err == .Bad_Json, "body %q got %v", body, err)
	}
	deep := fmt.tprintf(`{{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":false,"t":1,"payload":%s1%s}}`, repeat("[", 32), repeat("]", 32))
	sig := sign(key[:], "", stamp, deep, false)
	_, err := open(t, &reg, request(deep, stamp, "", sig))
	testing.expect_value(t, err, Error.Bad_Json)
}

repeat :: proc(s: string, n: int) -> string {
	out := make([]u8, len(s) * n, context.temp_allocator)
	for i in 0 ..< n {
		copy(out[i * len(s):], s)
	}
	return string(out)
}

@(test)
scope_kind_and_fetched_follow_the_gate :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	reg := make_reg(t, PROFILE_TIMESTAMP_BODY)
	key := test_key()
	stamp := fmt.tprintf("%d", NOW)
	wrong_scope := `{"instance":"inst","source":"src","scope":"zzz","kind":"push","fetched":false,"t":1,"payload":1}`
	sig := sign(key[:], "", stamp, wrong_scope, false)
	_, err := open(t, &reg, request(wrong_scope, stamp, "", sig))
	testing.expect_value(t, err, Error.Forbidden)

	odd_kind := `{"instance":"inst","source":"src","scope":"scp","kind":"other","fetched":false,"t":1,"payload":{"s":1}}`
	sig = sign(key[:], "", stamp, odd_kind, false)
	rec, e2 := open(t, &reg, request(odd_kind, stamp, "", sig))
	testing.expect_value(t, e2, Error.None)
	req, ok := admit_request(&rec)
	testing.expect(t, ok)
	testing.expect(t, !req.kind_supported)
	testing.expect_value(t, len(req.payload), 0)
	record_destroy(&rec)

	fetched := `{"instance":"inst","source":"src","scope":"scp","kind":"push","fetched":true,"t":1,"payload":{"s":1}}`
	sig = sign(key[:], "", stamp, fetched, false)
	rec, e2 = open(t, &reg, request(fetched, stamp, "", sig))
	testing.expect_value(t, e2, Error.None)
	testing.expect(t, rec.drop)
	_, ok = admit_request(&rec)
	testing.expect(t, !ok)
	record_destroy(&rec)
}

@(test)
bridge_maps_facts_without_deciding :: proc(t: ^testing.T) {
	req := Admit_Request {
		kind           = "push",
		time           = 5,
		digest         = {0 = 1, 1 = 2},
		kind_supported = true,
	}
	same := Stored_Row {
		found  = true,
		kind   = "push",
		time   = 5,
		digest = {0 = 1, 1 = 2},
	}
	st := Stored_State {
		key_quota     = 4,
		outcome_quota = 4,
		next_position = 1,
	}
	f := admit_facts(&req, {}, same, st, false)
	testing.expect(t, f.relay_found && f.relay_same && !f.replay_found)
	testing.expect_value(t, policy.admit_decide(f), policy.Admit_Verdict.Alias)
	changed := same
	changed.time = 6
	f = admit_facts(&req, changed, {}, st, false)
	testing.expect_value(t, policy.admit_decide(f), policy.Admit_Verdict.Conflict)
}

@(test)
error_statuses_are_fixed :: proc(t: ^testing.T) {
	testing.expect_value(t, error_status(.Unauthorized), policy.Status.Unauthorized)
	testing.expect_value(t, error_status(.Too_Large), policy.Status.Too_Large)
	testing.expect_value(t, error_status(.Forbidden), policy.Status.Forbidden)
	testing.expect_value(t, error_status(.Bad_Json), policy.Status.Bad_Request)
	testing.expect_value(t, error_status(.Time_Unavailable), policy.Status.Unavailable)
	for e in Error {
		testing.expect(t, len(error_slug(e)) > 0)
	}
}
