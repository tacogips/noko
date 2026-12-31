#+test
package providertransport

// Pure fixtures for the trust frames. No native call, descriptor or clock.

import "core:mem"
import "core:testing"

@(private = "file")
ID :: Trust_Id{generation = 0x0102030405060708, dest = .Anthropic, attempt = 1}

@(private = "file")
chain :: proc(sizes: ..int) -> (out: [][]u8) {
	out = make([][]u8, len(sizes), context.temp_allocator)
	for n, i in sizes {
		out[i] = make([]u8, n, context.temp_allocator)
		for j in 0 ..< n { out[i][j] = u8(i + j + 1) }
	}
	return
}

@(private = "file")
encode :: proc(certs: [][]u8, id := ID) -> []u8 {
	n, _ := trust_request_size(certs)
	b := make([]u8, n, context.temp_allocator)
	trust_request_encode(b, id, certs)
	return b
}

@(test)
request_round_trips_leaf_first :: proc(t: ^testing.T) {
	certs := chain(10, 20, 30)
	b := encode(certs)
	out: [TRUST_MAX_CERTS][]u8
	id, n, ok := trust_request_decode(b, &out)
	testing.expect(t, ok && n == 3 && id == ID)
	for i in 0 ..< 3 { testing.expect(t, mem.compare(out[i], certs[i]) == 0) }
	testing.expect_value(t, b[14], u8(Destination.Anthropic))
}

@(test)
request_bounds_are_enforced :: proc(t: ^testing.T) {
	_, ok := trust_request_size(nil)
	testing.expect(t, !ok)
	_, ok = trust_request_size(chain(0))
	testing.expect(t, !ok)
	_, ok = trust_request_size(chain(1, 0))
	testing.expect(t, !ok)
	sizes: [TRUST_MAX_CERTS + 1]int
	for i in 0 ..< len(sizes) { sizes[i] = 1 }
	_, ok = trust_request_size(chain(..sizes[:TRUST_MAX_CERTS]))
	testing.expect(t, ok)
	_, ok = trust_request_size(chain(..sizes[:]))
	testing.expect(t, !ok)
	_, ok = trust_request_size(chain(TRUST_MAX_DER))
	testing.expect(t, ok)
	_, ok = trust_request_size(chain(TRUST_MAX_DER - 1, 2))
	testing.expect(t, !ok)
	_, ok = trust_request_size(chain(TRUST_MAX_DER + 1))
	testing.expect(t, !ok)
}

@(test)
request_decode_rejects_damage :: proc(t: ^testing.T) {
	good := encode(chain(8, 9))
	out: [TRUST_MAX_CERTS][]u8
	for cut in 0 ..< len(good) {
		_, _, ok := trust_request_decode(good[:cut], &out)
		testing.expectf(t, !ok, "truncated at %d", cut)
	}
	extra := make([]u8, len(good) + 1, context.temp_allocator)
	copy(extra, good)
	_, _, ok := trust_request_decode(extra, &out)
	testing.expect(t, !ok)
	for at in ([?]int{0, 4, 5, 14}) {
		bad := make([]u8, len(good), context.temp_allocator)
		copy(bad, good)
		bad[at] ~= 0xff
		_, _, ok = trust_request_decode(bad, &out)
		testing.expectf(t, !ok, "flipped %d", at)
	}
	zero := make([]u8, len(good), context.temp_allocator)
	copy(zero, good)
	zero[TRUST_ID_BYTES + 1] = 0 // count zero
	_, _, ok = trust_request_decode(zero, &out)
	testing.expect(t, !ok)
	huge := make([]u8, len(good), context.temp_allocator)
	copy(huge, good)
	huge[TRUST_REQUEST_HEAD] = 0x7f // first length far beyond the frame
	_, _, ok = trust_request_decode(huge, &out)
	testing.expect(t, !ok)
}

@(test)
reply_binds_every_identity_field :: proc(t: ^testing.T) {
	r: [TRUST_REPLY_BYTES]u8
	trust_reply_encode(&r, ID, .Trusted)
	v, ok := trust_reply_decode(r[:], ID)
	testing.expect(t, ok && v == .Trusted)
	for other in ([?]Trust_Id{
		{generation = ID.generation + 1, dest = ID.dest, attempt = ID.attempt},
		{generation = ID.generation, dest = .OpenAi, attempt = ID.attempt},
		{generation = ID.generation, dest = ID.dest, attempt = 2},
	}) {
		_, ok = trust_reply_decode(r[:], other)
		testing.expect(t, !ok)
	}
	_, ok = trust_reply_decode(r[:TRUST_REPLY_BYTES - 1], ID)
	testing.expect(t, !ok)
	long: [TRUST_REPLY_BYTES + 1]u8
	copy(long[:], r[:])
	_, ok = trust_reply_decode(long[:], ID)
	testing.expect(t, !ok)
	r[TRUST_ID_BYTES] = 0 // not a closed verdict code
	_, ok = trust_reply_decode(r[:], ID)
	testing.expect(t, !ok)
	r[TRUST_ID_BYTES] = 4
	_, ok = trust_reply_decode(r[:], ID)
	testing.expect(t, !ok)
	trust_reply_encode(&r, ID, .Denied)
	r[5] = TRUST_KIND_REQUEST // wrong kind
	_, ok = trust_reply_decode(r[:], ID)
	testing.expect(t, !ok)
}

@(test)
typed_trust_frames_keep_the_operation_identity :: proc(t: ^testing.T) {
	dests := [?]Destination{.OpenRouter, .OpenRouter_Decisions, .OpenRouter_Extractions, .TypeSafe_SystemOne}
	der := [1]u8{0x30}
	request: [TRUST_REQUEST_HEAD + 4 + len(der)]u8
	reply: [TRUST_REPLY_BYTES]u8
	certs: [TRUST_MAX_CERTS][]u8
	for dest in dests {
		id := Trust_Id{generation = ID.generation, dest = dest, attempt = ID.attempt}
		testing.expect(t, trust_request_encode(request[:], id, {der[:]}))
		decoded, count, ok := trust_request_decode(request[:], &certs)
		testing.expect(t, ok && count == 1 && decoded == id)
		trust_reply_encode(&reply, decoded, .Trusted)
		for other in dests {
			want := Trust_Id{generation = id.generation, dest = other, attempt = id.attempt}
			verdict, accepted := trust_reply_decode(reply[:], want)
			testing.expect(t, accepted == (other == dest))
			testing.expect_value(t, verdict, Trust_Verdict.Trusted if other == dest else .Failed)
		}
	}
	for tag in ([?]u8{0, 9, 255}) {
		unknown := Trust_Id{generation = ID.generation, dest = Destination(tag), attempt = ID.attempt}
		testing.expect(t, !trust_request_encode(request[:], unknown, {der[:]}))
		request[14] = tag
		_, _, ok := trust_request_decode(request[:], &certs)
		testing.expect(t, !ok)
		reply[14] = tag
		_, ok = trust_reply_decode(reply[:], unknown)
		testing.expect(t, !ok)
	}
}

@(private = "file")
failing_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
request_make_reports_allocation_failure_and_balances :: proc(t: ^testing.T) {
	certs := chain(5)
	_, ok, failed := trust_request_make(ID, certs, mem.Allocator{procedure = failing_alloc})
	testing.expect(t, !ok && failed)
	_, ok, failed = trust_request_make(ID, nil, context.allocator)
	testing.expect(t, !ok && !failed)

	// The test allocator tracks leaks and bad frees for this one.
	b, ok2, f2 := trust_request_make(ID, certs, context.allocator)
	testing.expect(t, ok2 && !f2 && len(b) > 0)
	trust_request_free(b, context.allocator)
	_, _, _ = trust_request_make(ID, certs, context.temp_allocator)
}
