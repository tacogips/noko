#+test

#+build darwin
package imagenative

import di ".."
import "core:testing"

@(private)
approval_profile2_expect_pair :: proc(t: ^testing.T, $V2, $V1: typeid, v1: string) {
	mixed, mixed_error := approval_profile2_decode(V2, v1)
	testing.expect_value(t, mixed_error, .Record)
	testing.expect_value(t, mixed, V2{})
	_, old_error := approval_decode(V1, transmute([]u8)v1)
	testing.expect_value(t, old_error, .None)

	frame: [8192]u8
	n := len(v1)
	copy(frame[:], transmute([]u8)v1)
	frame[7] = '2'
	v2 := string(frame[:n])
	_, legacy_error := approval_decode(V1, frame[:n])
	testing.expect_value(t, legacy_error, .Record)
	value, read_error := approval_profile2_decode(V2, v2)
	testing.expect_value(t, read_error, .None)
	if read_error != .None do return

	measured, measure_error := approval_profile2_encode(nil, value)
	testing.expect_value(t, measure_error, .None)
	testing.expect_value(t, measured, n)
	output: [8192]u8
	short, short_error := approval_profile2_encode(output[:n-1], value)
	testing.expect_value(t, short_error, .Bounds)
	testing.expect_value(t, short, 0)
	testing.expect_value(t, output, [8192]u8{})
	output[n] = 0xff
	written, write_error := approval_profile2_encode(output[:], value)
	testing.expect_value(t, write_error, .None)
	testing.expect_value(t, written, n)
	testing.expect_value(t, string(output[:8]), "NOKOIMA2")
	testing.expect_value(t, string(output[8:n]), v1[8:])
	testing.expect_value(t, string(frame[:8]), "NOKOIMA2")
	testing.expect_value(t, string(frame[8:n]), v1[8:])
	testing.expect_value(t, output[n], u8(0xff))

	for cut in 0..<n {
		partial, err := approval_profile2_decode(V2, v2[:cut])
		if !testing.expect(t, err == .Record && partial == V2{}, "proper prefix must return an empty result") do break
	}
	trailing, trailing_error := approval_profile2_decode(V2, string(output[:n+1]))
	testing.expect_value(t, trailing_error, .Record)
	testing.expect_value(t, trailing, V2{})
}

@(test)
approval_profile2_open_vectors_and_immutable_borrows :: proc(t: ^testing.T) {
	for v1 in ([?]string{approval_vector_open_produce, approval_vector_open_verify, approval_vector_open_handoff}) {
		approval_profile2_expect_pair(t, Approval_Profile2_Open, Approval_Open, v1)
	}

	// Decode a string literal, whose backing memory may be read-only.
	frame: string = "NOKOIMA2" + approval_vector_open_handoff[8:]
	value, read_error := approval_profile2_decode(Approval_Profile2_Open, frame)
	testing.expect_value(t, read_error, .None)
	if read_error != .None do return
	request_at := len(approval_vector_envelope) + len(approval_vector_handoff_grant) + 4
	policy_at := request_at + len(approval_vector_request) + 4
	testing.expect_value(t, value.request_bytes, string(approval_vector_request))
	testing.expect_value(t, value.policy_bytes, string(approval_vector_policy))
	testing.expect(t, raw_data(value.request_bytes) == raw_data(frame[request_at:]))
	testing.expect(t, raw_data(value.policy_bytes) == raw_data(frame[policy_at:]))
	testing.expect_value(t, value.approval.binding.destination.leaf, "approved")
	// An invalid Open takes the no-write path even with available output.
	value.policy_bytes = value.request_bytes
	output := [8192]u8{0 = 0xcc}
	size, write_error := approval_profile2_encode(output[:], value)
	testing.expect_value(t, size, 0)
	testing.expect_value(t, write_error, .Record)
	testing.expect_value(t, output, [8192]u8{0 = 0xcc})
}

@(test)
approval_profile2_call_and_reply_vectors :: proc(t: ^testing.T) {
	// Independent v1 header and body fixtures. Change only the tag and
	// use the required effect for the fixed App_Zip Dispatch/Accepted vectors.
	calls := [?]struct {tag: u8, body: string}{
		{2, approval_vector_produced}, {3, approval_vector_verified},
		{4, approval_vector_approval}, {5, approval_vector_grant}, {6, ""},
		{7, approval_vector_dispatch}, {8, approval_vector_accepted},
	}
	for call in calls {
		bytes: [8192]u8
		copy(bytes[:62], transmute([]u8)string(approval_vector_reply[:62]))
		bytes[8] = call.tag
		if call.tag == 7 || call.tag == 8 do bytes[61] = u8(di.Effect.App_Accept)
		copy(bytes[62:], transmute([]u8)call.body)
		approval_profile2_expect_pair(t, Approval_Call, Approval_Call, string(bytes[:62+len(call.body)]))
	}
	for tag in 130..=137 {
		bytes: [len(approval_vector_reply)]u8
		copy(bytes[:], transmute([]u8)string(approval_vector_reply))
		bytes[8] = u8(tag)
		approval_profile2_expect_pair(t, Approval_Reply, Approval_Reply, string(bytes[:]))
	}
}

@(test)
approval_profile2_rejects_magic_direction_tags_and_terminal :: proc(t: ^testing.T) {
	reply_bytes: [len(approval_vector_reply)]u8
	copy(reply_bytes[:], transmute([]u8)string(approval_vector_reply))
	reply_bytes[7] = '2'
	for at in 0..<8 {
		saved := reply_bytes[at]
		reply_bytes[at] = 'X'
		reply, err := approval_profile2_decode(Approval_Reply, string(reply_bytes[:]))
		testing.expect_value(t, err, .Record)
		testing.expect_value(t, reply, Approval_Reply{})
		reply_bytes[at] = saved
	}
	call, wrong_call := approval_profile2_decode(Approval_Call, string(reply_bytes[:]))
	testing.expect_value(t, wrong_call, .Record)
	testing.expect_value(t, call, Approval_Call{})
	open, wrong_open := approval_profile2_decode(Approval_Profile2_Open, string(reply_bytes[:]))
	testing.expect_value(t, wrong_open, .Record)
	testing.expect_value(t, open, Approval_Profile2_Open{})
	for tag in ([?]u8{0, 1, 6, 9, 128, 129, 138, 255}) {
		reply_bytes[8] = tag
		reply, err := approval_profile2_decode(Approval_Reply, string(reply_bytes[:]))
		testing.expect_value(t, err, .Record)
		testing.expect_value(t, reply, Approval_Reply{})
	}
	for tag in ([?]u8{0, 1, 9, 10, 128, 134, 255}) {
		reply_bytes[8] = tag
		decoded, err := approval_profile2_decode(Approval_Call, string(reply_bytes[:62]))
		testing.expect_value(t, err, .Record)
		testing.expect_value(t, decoded, Approval_Call{})
	}

	for v1 in ([?]string{approval_vector_terminal, approval_vector_refusal}) {
		bare, v1_error := approval_decode(Approval_Call, transmute([]u8)v1)
		testing.expect_value(t, v1_error, .None)
		if v1_error != .None do continue
		bytes: [8192]u8
		copy(bytes[:], transmute([]u8)v1)
		bytes[7] = '2'
		for magic_sixth in ([?]u8{'A', 'T'}) {
			bytes[6] = magic_sixth
			decoded, err := approval_profile2_decode(Approval_Call, string(bytes[:len(v1)]))
			testing.expect_value(t, err, .Record)
			testing.expect_value(t, decoded, Approval_Call{})
		}
		output := [8192]u8{0 = 0xcc}
		n, err := approval_profile2_encode(output[:], bare)
		testing.expect_value(t, err, .Record)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, output, [8192]u8{0 = 0xcc})
	}
	reply, decode_error := approval_decode(Approval_Reply, transmute([]u8)string(approval_vector_reply))
	testing.expect_value(t, decode_error, .None)
	if decode_error != .None do return
	for tag in ([?]u8{1, 10, 134, 255}) {
		reply.opcode = Approval_Opcode(tag)
		n, err := approval_profile2_encode(nil, reply)
		testing.expect_value(t, err, .Record)
		testing.expect_value(t, n, 0)
	}
}

@(test)
approval_profile2_payload_and_body_bounds :: proc(t: ^testing.T) {
	buffer, alloc := make([]u8, IMAGE_APPROVAL_PAYLOAD_MAX+1, context.allocator)
	testing.expect(t, alloc == nil)
	if alloc != nil do return
	defer delete(buffer, context.allocator)

	v1 := string(approval_vector_open_produce)
	copy(buffer[:], transmute([]u8)v1)
	buffer[7] = '2'
	for size in ([?]int{IMAGE_APPROVAL_PAYLOAD_MAX, IMAGE_APPROVAL_PAYLOAD_MAX+1}) {
		value, err := approval_profile2_decode(Approval_Profile2_Open, string(buffer[:size]))
		testing.expect_value(t, err, .Bounds if size > IMAGE_APPROVAL_PAYLOAD_MAX else .Record)
		testing.expect_value(t, value, Approval_Profile2_Open{})
	}
	request_length_at := len(approval_vector_envelope) + len(approval_vector_grant)
	policy_length_at := request_length_at + 4 + len(approval_vector_request)
	for bound in ([?]struct{offset, max_length: int}{
		{request_length_at, IMAGE_APPROVAL_REQUEST_MAX}, {policy_length_at, IMAGE_APPROVAL_POLICY_MAX},
	}) {
		for size in ([?]int{0, bound.max_length+1}) {
			copy(buffer[8:], transmute([]u8)v1[8:])
			for &b, i in buffer[bound.offset:bound.offset+4] do b = u8((size >> uint(8 * (3-i))) & 255)
			value, err := approval_profile2_decode(Approval_Profile2_Open, string(buffer[:len(v1)]))
			testing.expect_value(t, err, .Record)
			testing.expect_value(t, value, Approval_Profile2_Open{})
		}
	}

	copy(buffer[:], transmute([]u8)string(approval_vector_reply))
	buffer[7], buffer[8] = '2', 6
	frame := buffer[:62]
	for i in 57..<61 do frame[i] = 0
	current, zero_sequence := approval_profile2_decode(Approval_Call, string(frame))
	testing.expect_value(t, zero_sequence, .Record)
	testing.expect_value(t, current, Approval_Call{})
	frame[58] = 1 // 65536
	exact, exact_sequence := approval_profile2_decode(Approval_Call, string(frame))
	testing.expect_value(t, exact_sequence, .None)
	testing.expect_value(t, exact.sequence, u32(65536))
	frame[60] = 1
	over, over_sequence := approval_profile2_decode(Approval_Call, string(frame))
	testing.expect_value(t, over_sequence, .Record)
	testing.expect_value(t, over, Approval_Call{})
}
