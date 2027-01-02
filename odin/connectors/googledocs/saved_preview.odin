package connector_googledocs

import "core:mem"
import "core:strconv"
import "core:strings"
import review "../productivityreview"
import http "../../../vendor/odin-http-client/odin/http"

// Review output is for the private CLI only. The body stays in the store and
// the URL is the initial product URL, never a resumable session address.
write_saved_preview :: proc(p: ^Prepared, approval: review.Approval, out: ^strings.Builder) -> bool {
	if out == nil || approval.id == {} || approval.confirmation == {} || approval.expires <= approval.issued {return false}
	fields: [4]http.Field
	scratch: [80]u8
	req, ok := saved_request(p, &fields, &scratch)
	if !ok || req.identity.effect != .Change {return false}
	id: [32]u8
	confirm, body, upload: [64]u8
	copy_approval := approval
	body_hash, upload_hash := review.digest(req.body), review.digest(req.upload)
	if !review.hex_encode(copy_approval.id[:], id[:]) || !review.hex_encode(copy_approval.confirmation[:], confirm[:]) ||
	   !review.hex_encode(body_hash[:], body[:]) || !review.hex_encode(upload_hash[:], upload[:]) {return false}
	start := len(out.buf)
	written := false
	defer if !written {
		mem.zero_explicit(raw_data(out.buf[start:]), len(out.buf)-start)
		resize(&out.buf, start)
	}
	view := [][2]string{
		{"operation", req.identity.qualified}, {"account", req.account}, {"role", "writer"},
		{"method", http.method_name(req.method)}, {"resource", req.url}, {"apply", string(id[:])},
		{"confirm", string(confirm[:])}, {"bodySha256", string(body[:])}, {"uploadSha256", string(upload[:])},
	}
	if !emit(out, "{") {return false}
	for field, i in view {
		if i != 0 && !emit(out, ",") {return false}
		if !emit_string(out, field[0]) || !emit(out, ":") || !emit_string(out, field[1]) {return false}
	}
	if !emit(out, `,"options":{`) {return false}
	first := true
	for option in p.request.seen & {.Title, .Name, .Parent_Id, .Type, .Role, .Email, .Domain, .Action} {
		if (!first && !emit(out, ",")) || !emit_string(out, OPTION_NAMES[option][2:]) ||
		   !emit(out, ":") || !emit_string(out, p.request.values[option]) {return false}
		first = false
	}
	number: [24]u8
	written = emit(out, `},"bodyBytes":`) && emit(out, strconv.write_uint(number[:], u64(len(req.body)), 10)) &&
	          emit(out, `,"uploadBytes":`) && emit(out, strconv.write_uint(number[:], u64(len(req.upload)), 10)) &&
	          emit(out, `,"expires":`) && emit(out, strconv.write_int(number[:], approval.expires, 10)) && emit(out, "}\n")
	return written
}
