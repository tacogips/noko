package x_writer_consumer

import "core:mem"
import "core:testing"
import "../../../../odin/connectors/x"
import spec "../../../../odin/connectors/x/spec"
import soc "../../../../odin/connectors/soceffects"

@(test)
x_acceptance_protected_chat_projection :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	document :: `mutation { sendEncryptedChatMessage(id:"c1", messageId:"m1",
		encodedMessageCreateEvent:"YQ==", conversationToken:"synthetic-private-chat") { ok payload } }`
	_, public := x.lower_write(document, a)
	testing.expect(t, !public)
	operands, decoded := x.lower_write_input(document, {protected_document = true}, a)
	if !testing.expect_value(t, decoded, x.Write_Diagnostic.Valid) {return}
	_, public_wire := x.build_wire(operands, spec.ORIGIN, "", a)
	testing.expect(t, !public_wire)
	testing.expect(t, !x.write_output_admitted(operands, false))
	testing.expect(t, x.write_output_admitted(operands, true))

	wire, built := x.protected_chat_wire(operands, spec.ORIGIN, a)
	if !testing.expect(t, built) {return}
	testing.expect_value(t, wire.method, soc.Method.POST)
	testing.expect_value(t, wire.authority, "api.x.com")
	testing.expect_value(t, wire.target, "/2/chat/conversations/c1/messages")
	testing.expect_value(t, string(wire.body),
		`{"message_id":"m1","encoded_message_create_event":"YQ==","conversation_token":"synthetic-private-chat"}`)
	seal, sealed := soc.wire_digest(&wire)
	if !testing.expect(t, sealed) {return}

	good :: `{"data":{"message_id":"m1","conversation_id":"c1"}}`
	reply := soc.Response{status = 200, body = transmute([]u8)string(good)}
	receipt, selected := x.match_bound_write(operands, seal, &wire, &reply, {}, a)
	testing.expect(t, receipt == {} && selected == "")
	receipt, selected = x.match_bound_write(operands, seal, &wire, &reply, {private_output = true}, a)
	testing.expect(t, receipt.category == .Complete && receipt.evidence != {})
	testing.expect_value(t, selected, `{"sendEncryptedChatMessage":{"ok":true,"payload":` + good + `}}`)
	for bad in ([?]string{
		`{"data":{"message_id":"m2","conversation_id":"c1"}}`,
		`{"data":{"message_id":"m1","conversation_id":"c2"}}`,
		`{"data":{"message_id":"m1","conversation_id":"c1","echo":"synthetic-private-chat"}}`,
		`{"data":{"message_id":"m1","conversation_id":"c1","echo":"YQ=="}}`,
		`{"data":{"message_id":"m1","conversation_id":"c1","echo":"synthetic-lease"}}`,
	}) {
		reply.body = transmute([]u8)bad
		receipt, selected = x.match_bound_write(operands, seal, &wire, &reply,
			{private_output = true, forbidden = {"synthetic-lease"}}, a)
		testing.expect(t, receipt == {} && selected == "")
	}
	reply.body = transmute([]u8)string(good)
	wire.target = "/2/chat/conversations/c2/messages"
	receipt, selected = x.match_bound_write(operands, seal, &wire, &reply, {private_output = true}, a)
	testing.expect(t, receipt == {} && selected == "")
}
