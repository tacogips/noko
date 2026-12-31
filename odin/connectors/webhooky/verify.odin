package webhooky

import "core:encoding/base64"
import "core:mem"
import "core:strings"
import evs "../../eventsserve"
import hook "../../hookintake"

FRAME_BODY_LIMIT :: 32768
SKEW :: 300
REPLAY_SECONDS :: 600

frame_authority_valid :: proc(value: string) -> bool {
	if !hook.frame_config_valid({value, FRAME_BODY_LIMIT}) do return false
	colon := strings.index_byte(value, ':')
	if colon < 0 do return false
	port, ok := decimal(value[colon+1:], 5)
	if !ok || port == 0 || port > 65535 do return false
	host := value[:colon]
	for i in 0..<4 {
		dot := strings.index_byte(host, '.')
		if (dot < 0) != (i == 3) do return false
		octet := host if dot < 0 else host[:dot]
		n, valid := decimal(octet, 3)
		if !valid || n > 255 do return false
		if dot >= 0 do host = host[dot+1:]
	}
	return true
}

@(private = "file")
decimal :: proc(s: string, max_digits: int) -> (n: int, ok: bool) {
	if len(s) < 1 || len(s) > max_digits || (len(s) > 1 && s[0] == '0') do return 0, false
	for i in 0..<len(s) {
		if s[i] < '0' || s[i] > '9' do return 0, false
		n = n*10 + int(s[i]-'0')
	}
	return n, true
}

// A value handoff for the owner. It retains no signature bytes or secrets.
// The durable replay index additionally binds it to the private source slot.
Evidence :: struct {
	key: hook.Replay_Key,
	signed, canonical: evs.Digest,
	stamp: i64,
}

Verify_Result :: enum u8 { Invalid, Filtered, Verified }

verify :: proc(record: ^Record, reg: ^hook.Registration, authority: string, clock: hook.Clock,
               include_fetched, cancelled: bool, credential: Credentials, scratch, a: mem.Allocator) ->
               (wire, token: string, evidence: Evidence, result: Verify_Result) {
	if !frame_authority_valid(authority) || record.doc.nodes[record.payload].kind != .String ||
	   reg.key_len < hook.KEY_MIN || reg.key_len > hook.KEY_MAX {
		return
	}
	raw := record.doc.nodes[record.payload].text
	variant: [88]u8
	defer mem.zero_explicit(&variant[0], len(variant))
	encoded, err := base64.encode_into_buf(variant[:], reg.key[:reg.key_len])
	if err != nil do return
	secrets := []string{credential.key, credential.secret, string(reg.key[:reg.key_len]), string(encoded)}
	if reflected(raw, secrets) do return
	bytes := transmute([]u8)raw
	frame, ferr := hook.frame_read(bytes, {authority, FRAME_BODY_LIMIT})
	if ferr != .None || frame.state != .Complete do return
	body := hook.frame_body(bytes, frame)
	verified, verr := hook.open_record(reg, &frame.head, body, clock, SKEW, cancelled, scratch)
	if verr != .None do return
	defer hook.record_destroy(&verified)
	if verified.time != record.t || !verified.kind_supported ||
	   hook.recheck(&verified, clock, SKEW, cancelled) != .None {
		return
	}
	inner, ok := evs.parse(verified.payload, scratch)
	if !ok do return
	defer evs.destroy(&inner)
	if reflected_doc(&inner, secrets) do return
	if verified.drop || (record.fetched && !include_fetched) do return "", "", {}, .Filtered
	normalized, id, good := envelope(&inner, 0, hook.name_view(&reg.source), record.t, secrets, scratch, a)
	if !good do return
	evidence = {
		key = verified.replay_key,
		signed = evs.digest_fields({frame.head.stamp_text, string(body)}),
		canonical = verified.digest,
		stamp = verified.stamp,
	}
	return normalized, id, evidence, .Verified
}
