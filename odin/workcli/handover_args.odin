package workcli

// Bounded decoding of the two signed inputs of a handover edit. The CLI takes
// a canonical request and a detached signature as lowercase hex. It never
// reads, derives or stores a private key.

import wb "../workboard"
import wp "../workplan"

SIGNATURE_HEX_LEN :: 2 * len(wb.Signature)

@(private)
hex_nibble :: proc "contextless" (c: u8) -> (v: u8, ok: bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

// Strict lowercase hex into dst, whose length is exactly half the text.
hex_decode :: proc "contextless" (text: string, dst: []u8) -> bool {
	if len(text) != 2 * len(dst) {return false}
	for i in 0 ..< len(dst) {
		hi, hok := hex_nibble(text[2 * i])
		lo, lok := hex_nibble(text[2 * i + 1])
		if !hok || !lok {return false}
		dst[i] = hi << 4 | lo
	}
	return true
}

// Decode and check one signed handover request for the named operation. The
// payload and finding of the result borrow from `wire`, which the caller owns
// and releases. On failure `wire` is left empty. The signature itself is only
// checked by the store, under its lock, so no caller holds a verified flag.
parse_signed :: proc(op: wp.Operation, request_hex, signature_hex: string, wire: ^[dynamic]u8) -> (req: wp.Handover_Req, why: Usage) {
	if len(request_hex) == 0 || len(request_hex) % 2 != 0 || len(request_hex) > 2 * wp.MAX_SIGNED_WIRE {return {}, .Invalid_Request}
	if len(signature_hex) != SIGNATURE_HEX_LEN {return {}, .Invalid_Signature}
	sig: wb.Signature
	if !hex_decode(signature_hex, sig[:]) {return {}, .Invalid_Signature}
	if err := resize(wire, len(request_hex) / 2); err != .None {return {}, .Out_Of_Memory}
	bytes := wire^[:]
	if !hex_decode(request_hex, bytes) {
		clear(wire)
		return {}, .Invalid_Request
	}
	signed, ok := wb.request_parse(bytes)
	if !ok || signed.action != wp.operation_action(op) {
		clear(wire)
		return {}, .Invalid_Request
	}
	return wp.Handover_Req{signed = signed, sig = sig}, .None
}

@(private)
parsed_release :: proc(p: ^Parsed) {
	delete(p.wire)
	p.wire = nil
}
