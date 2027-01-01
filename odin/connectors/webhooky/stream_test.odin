#+test
package webhooky

import "core:crypto/hmac"
import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:testing"
import evs "../../eventsserve"
import hook "../../hookintake"

@(test)
webhooky_canonical_identity_preserves_adjacent_integers :: proc(t: ^testing.T) {
	a := context.allocator
	first, reordered, adjacent: string
	for text, i in ([]string{
		`{"t":-7,"fetched":false,"payload":{"z":[{"b":1,"a":0}],"a":9007199254740993}}`,
		`{"fetched":true,"payload":{"a":9007199254740993,"z":[{"a":0,"b":1}]},"t":-7}`,
		`{"t":-7,"fetched":false,"payload":{"a":9007199254740992,"z":[{"a":0,"b":1}]}}`,
	}) {
		r, result := record_read(transmute([]u8)text, {}, a)
		if !testing.expect_value(t, result, Record_Result.Record) do return
		defer record_destroy(&r)
		wire, token, ok := envelope(&r.doc, r.payload, "relay", r.t, {}, a, a)
		if !testing.expect(t, ok) do return
		defer delete(wire, a)
		switch i {
		case 0: first = token
		case 1: reordered = token
		case 2: adjacent = token
		}
	}
	defer delete(first, a)
	defer delete(reordered, a)
	defer delete(adjacent, a)
	canonical := `{"a":9007199254740993,"z":[{"a":0,"b":1}]}.-7`
	digest := evs.digest_text(evs.digest_bytes(transmute([]u8)canonical))
	testing.expect_value(t, first, fmt.tprintf("relay:%s", string(digest[:])))
	testing.expect_value(t, first, reordered)
	testing.expect(t, first != adjacent)
	for invalid in ([]string{
		`{"t":1,"fetched":false,"payload":{"a":1,"\u0061":2}}`,
		`{"t":9223372036854775808,"fetched":false,"payload":0}`,
		`{"t":1,"payload":0}`,
	}) {
		r, result := record_read(transmute([]u8)invalid, {}, a)
		defer record_destroy(&r)
		testing.expect_value(t, result, Record_Result.Invalid)
	}
	reflection := `{"t":1,"fetched":false,"payload":{"v":"escaped-\u0073ecret"}}`
	r, result := record_read(transmute([]u8)reflection, {"escaped-secret"}, a)
	defer record_destroy(&r)
	testing.expect_value(t, result, Record_Result.Reflected)
}

@(private = "file")
relay_signed_case :: proc(reg: ^hook.Registration, stamp: i64, body, host: string,
                           outer_fetched, change_body, omit_signature: bool, a: mem.Allocator) -> (Record, Record_Result) {
	id := ""
	mac: hmac.Context
	hmac.init(&mac, .SHA256, reg.key[:reg.key_len])
	dot := []u8{'.'}
	if reg.profile == .Svix_V1 {
		id = "Hook-Id: fixture-msg\r\n"
		hmac.update(&mac, transmute([]u8)string("fixture-msg"))
		hmac.update(&mac, dot)
	}
	seconds := fmt.tprintf("%d", stamp)
	hmac.update(&mac, transmute([]u8)seconds)
	hmac.update(&mac, dot)
	hmac.update(&mac, transmute([]u8)body)
	tag: [32]u8
	hmac.final(&mac, tag[:])
	encoded: [44]u8
	value, err := base64.encode_into_buf(encoded[:], tag[:])
	if err != nil do return {}, .Invalid
	signature := fmt.tprintf("Hook-Signature: v1,%s\r\n", string(value)) if !omit_signature else ""
	content := fmt.tprintf("%s ", body) if change_body else body
	raw := fmt.tprintf("POST /hooks/v1 HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nHook-Timestamp: %s\r\n%s%s\r\n%s",
		host, len(content), seconds, id, signature, content)
	out := evs.writer(a, 4096)
	defer delete(out.bytes)
	evs.put(&out, `{"t":7,"fetched":`)
	evs.put(&out, "true" if outer_fetched else "false")
	evs.put(&out, `,"payload":`)
	evs.put_quoted(&out, raw)
	evs.put(&out, "}")
	if out.failed do return {}, .Invalid
	// The Record's numeric t aliases the input document. Give it scratch
	// storage through the end of the test and release the writer independently.
	stable, alloc_err := make([]u8, len(out.bytes), context.temp_allocator)
	if alloc_err != nil do return {}, .Invalid
	copy(stable, out.bytes[:])
	return record_read(stable, {}, a)
}

@(test)
webhooky_verification_uses_original_frame_and_inclusive_clock :: proc(t: ^testing.T) {
	a := context.allocator
	now: i64 = 1_700_000_000
	authority := "127.0.0.1:8443"
	for profile in ([?]string{hook.PROFILE_SVIX, hook.PROFILE_TIMESTAMP_BODY}) {
		registration := fmt.tprintf(`{{"instance":"fixture","source":"relay","scope":"private","kind":"hook","profile":"%s","key":"AAECAwQFBgcICQoLDA0ODw=="}}`, profile)
		reg, err := hook.decode_registration(transmute([]u8)registration, {"fixture", "relay", "private"}, a)
		if !testing.expect_value(t, err, hook.Error.None) do return
		defer hook.registration_wipe(&reg)
		for c in ([?]struct {
			skew: i64,
			host, scope, kind: string,
			outer, inner, include, change_body, omit_signature: bool,
			want: Verify_Result,
		}{
			{-300, authority, "private", "hook", false, false, false, false, false, .Verified},
			{300, authority, "private", "hook", false, false, false, false, false, .Verified},
			{-301, authority, "private", "hook", false, false, false, false, false, .Invalid},
			{301, authority, "private", "hook", false, false, false, false, false, .Invalid},
			{0, "127.0.0.1:8444", "private", "hook", false, false, false, false, false, .Invalid},
			{0, authority, "other", "hook", false, false, false, false, false, .Invalid},
			{0, authority, "private", "other", false, false, false, false, false, .Invalid},
			{0, authority, "private", "hook", false, false, false, true, false, .Invalid},
			{0, authority, "private", "hook", false, false, false, false, true, .Invalid},
			{0, authority, "private", "hook", true, false, false, false, false, .Filtered},
			{0, authority, "private", "hook", false, true, true, false, false, .Filtered},
			{0, authority, "private", "hook", true, false, true, false, false, .Verified},
		}) {
			body := fmt.tprintf(`{{"instance":"fixture","source":"relay","scope":"%s","kind":"%s","t":7,"fetched":%s,"payload":{{"z":2,"a":1}}}}`,
				c.scope, c.kind, "true" if c.inner else "false")
			record, read := relay_signed_case(&reg, now+c.skew, body, c.host, c.outer, c.change_body, c.omit_signature, a)
			if !testing.expect_value(t, read, Record_Result.Record) do return
			defer record_destroy(&record)
			wire, token, evidence, result := verify(&record, &reg, authority, {now, true}, c.include, false, {}, a, a)
			defer delete(wire, a)
			defer delete(token, a)
			testing.expect_value(t, result, c.want)
			if result == .Verified {
				relay_hash := `{"a":1,"z":2}.7`
				hook_hash := `7.{"a":1,"z":2}`
				digest := evs.digest_text(evs.digest_bytes(transmute([]u8)relay_hash))
				testing.expect_value(t, token, fmt.tprintf("relay:%s", string(digest[:])))
				testing.expect_value(t, evidence.canonical, evs.digest_bytes(transmute([]u8)hook_hash))
			} else {
				testing.expect_value(t, evidence, Evidence{})
				testing.expect_value(t, wire, "")
			}
		}
	}
}
