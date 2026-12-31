#+build darwin
package imagenative

import dd "../../desktopdelivery"

@(private)
APPROVAL_PROFILE2_MAGIC :: "NOKOIMA2"

// Like the other profile values, Open exposes any borrowed bytes as strings.
@(private)
Approval_Profile2_Open :: struct {
	channel, child: dd.ID,
	argv: dd.Digest,
	grant: Engine_Grant,
	request_bytes, policy_bytes: string,
	produced: Approval_Produced,
	verified: Approval_Verified,
	approval: Engine_Approval,
}

@(private)
approval_profile2_tag :: proc($T: typeid, tag: u8) -> bool {
	when T == Approval_Profile2_Open do return tag == 1
	else when T == Approval_Call do return 2 <= tag && tag <= 8
	else when T == Approval_Reply do return 130 <= tag && tag <= 137
	else do #assert(false, "unsupported Profile 2 message type")
}

@(private)
approval_profile2_fields :: proc(c: ^Approval_Cursor, v: $T) -> T {
	approval_literal(c, APPROVAL_PROFILE2_MAGIC)
	when T == Approval_Profile2_Open {
		// The shared body traversal only reads these views.
		o := approval_open_fields(c, {
			v.channel, v.child, v.argv, v.grant,
			transmute([]u8)v.request_bytes, transmute([]u8)v.policy_bytes,
			v.produced, v.verified, v.approval,
		})
		return {
			o.channel, o.child, o.argv, o.grant, string(o.request_bytes), string(o.policy_bytes),
			o.produced, o.verified, o.approval,
		}
	} else when T == Approval_Call {
		return approval_call_fields(c, v)
	} else when T == Approval_Reply {
		return approval_reply_fields(c, v)
	}
}

// Passive payload decoder. The required type fixes the message direction.
// All returned strings borrow bytes, which must stay immutable and live
// while the result is used.
@(private)
approval_profile2_decode :: proc($T: typeid, bytes: string) -> (T, dd.Error) {
	if len(bytes) > IMAGE_APPROVAL_PAYLOAD_MAX do return {}, .Bounds
	header_size :: len(APPROVAL_PROFILE2_MAGIC)
	if len(bytes) <= header_size || bytes[:header_size] != APPROVAL_PROFILE2_MAGIC {
		return {}, .Record
	}
	if !approval_profile2_tag(T, bytes[header_size]) do return {}, .Record
	input := transmute([]u8)bytes
	c := Approval_Cursor{input = input, reading = true, limit = len(input)}
	value := approval_profile2_fields(&c, T{})
	if c.bad || c.at != len(input) do return {}, .Record
	c = {input = input, comparing = true, limit = len(input)}
	approval_profile2_fields(&c, value)
	if c.bad || c.at != len(input) do return {}, .Record
	return value, .None
}

// A nil destination measures the payload. Otherwise the caller owns the
// destination and supplies storage disjoint from all borrowed fields.
@(private)
approval_profile2_encode :: proc(buffer: []u8, value: $T) -> (int, dd.Error) {
	when T == Approval_Call || T == Approval_Reply {
		tag := u8(value.opcode)
		// Reply values carry the untagged request opcode.
		if tag >= 128 do return 0, .Record
		when T == Approval_Reply do tag |= 128
		if !approval_profile2_tag(T, tag) do return 0, .Record
	}
	count := Approval_Cursor{limit = IMAGE_APPROVAL_PAYLOAD_MAX}
	approval_profile2_fields(&count, value)
	if count.bad do return 0, .Record
	if buffer == nil do return count.at, .None
	if len(buffer) < count.at do return 0, .Bounds
	c := Approval_Cursor{output = buffer, limit = count.at}
	approval_profile2_fields(&c, value)
	if c.bad || c.at != count.at do return 0, .Record
	return c.at, .None
}
