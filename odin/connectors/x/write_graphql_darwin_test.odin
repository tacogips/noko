package x

import "core:mem"
import "core:testing"
import "spec"

@(test)
x_writer_graphql_uses_checked_operands_and_projection :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	doc := `{"query":"mutation M($recipient: ID!, $message: String!) { result: createDirectMessage(participantId: $recipient, text: $message) { event: id eventType } }","variables":{"recipient":"42","message":"Hi"}}`
	o, ok := lower_write(doc, a)
	if !testing.expect(t, ok) {return}
	right, mode, authorized := write_right(o)
	testing.expect(t, authorized && right == (spec.Right{44, "create_direct_message"}) && mode == .Write)
	wire, built := build_wire(o, spec.ORIGIN, "", a)
	testing.expect(t, built && wire.target == "/2/dm_conversations/with/42/messages" && string(wire.body) == `{"text":"Hi"}`)
	response := writer_test_response(`{"data":{"dm_event_id":"81"}}`)
	receipt, result := match_write_reply(o, &response, {}, a)
	testing.expect(t, receipt.category == .Complete)
	testing.expect_value(t, result, `{"result":{"event":"81","eventType":"MessageCreate"}}`)
	first, first_ok := write_projection_digest(o)
	plain, plain_ok := lower_write(`mutation { createDirectMessage(participantId:"42",text:"Hi"){ id eventType } }`, a)
	second, second_ok := write_projection_digest(plain)
	testing.expect(t, first_ok && plain_ok && second_ok && first != second)

	for document in ([?]string{
		`mutation {createDirectMessage(participantId:"42",text:"Hi"){id} deleteDirectMessage(eventId:"81"){id}}`,
		`mutation {createDirectMessage(participantId:"42",text:"Hi"){id} } mutation {initializeChatGroup {ok}}`,
		`mutation {createDirectMessage(participantId:"42",text:"Hi"){id id}}`,
		`mutation {createDirectMessage(participantId:"42",text:"Hi"){same:id same:text}}`,
		`mutation {createDirectMessage(participantId:"42",text:"Hi"){id {text}}}`,
		`mutation {createDirectMessage(participantId:"42",text:"Hi"){payload}}`,
		`mutation {createDirectMessage(participantId:"42",text:"Hi",text:"Bye"){id}}`,
		`mutation {createDirectMessage(participantId:"42",text:"Hi",grant:"create_post"){id}}`,
		`mutation {createDirectMessage(participantId:"42",text:null){id}}`,
		`{"query":"mutation M($id:String!){deleteDirectMessage(eventId:$id){id}}","variables":{"id":"81"}}`,
		`{"query":"mutation M($id:ID){deleteDirectMessage(eventId:$id){id}}","variables":{"id":"81"}}`,
		`{"query":"mutation M($id:ID!){deleteDirectMessage(eventId:$id){id}}","variables":{"id":81}}`,
		`{"query":"mutation M($id:ID!){deleteDirectMessage(eventId:$id){id}}","variables":{"id":"81","extra":1}}`,
		`{"query":"mutation {initializeChatGroup {ok}}","variables":{},"extra":true}`,
		`{"query":"mutation {initializeChatGroup {ok}}","variables":[]}`,
		`mutation {sendEncryptedChatMessage(id:"c1",messageId:"m1",encodedMessageCreateEvent:"YQ=="){ok}}`,
	}) {
		_, status := lower_write_input(document, {}, a)
		testing.expect(t, status == .Invalid, document)
	}
	for document in ([?]string{`query {accountMe {id}}`, `mutation {missingRoot {ok}}`}) {
		_, status := lower_write_input(document, {}, a)
		testing.expect_value(t, status, Write_Diagnostic.Unsupported)
	}
}

@(test)
x_writer_graphql_rule_and_file_carriers :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	rules, valid := lower_write(`mutation { checks:updateStreamRules(addJSON:"[{\"value\":\"fixture\"}]",dryRun:true) { tallies:summary { counter:notCreated valid } rules { id } } }`, a)
	if !testing.expect(t, valid) {return}
	response := writer_test_response(`{"data":[{"id":"2","value":"fixture","tag":"hidden"}],"meta":{"summary":{"not_created":1,"valid":2,"deleted":3}}}`)
	page, selected, matched := rule_validation_reply(rules, {76, "rules.validate"}, &response, {}, a)
	testing.expect(t, matched && page.items == 1 && !page.partial)
	testing.expect_value(t, selected, `{"checks":{"tallies":{"counter":1,"valid":2},"rules":[{"id":"2"}]}}`)
	_, _, wrong := rule_validation_reply(rules, {41, "update_stream_rules"}, &response, {}, a)
	testing.expect(t, !wrong)

	doc := `{"query":"mutation M($a:[PostAttachmentInput!]) {createDirectMessage(participantId:\"42\",text:\"Hi\",attachments:$a){id}}","variables":{"a":[{"kind":"image","filePath":"/private/synthetic.png"}]}}`
	ref := spec.File_Ref{path = "/private/synthetic.png", length = 97, sha256 = {0 = 1}}
	o, status := lower_write_input(doc, {files = {ref}}, a)
	testing.expect(t, status == .Valid && len(o.attachments) == 1)
	wire, built := publish_wire(o, spec.ORIGIN, "", {"71"}, a)
	testing.expect(t, built && string(wire.body) == `{"text":"Hi","attachments":[{"media_id":"71"}]}`)
	ref.path = "/private/substitution.png"
	_, mismatch := lower_write_input(doc, {files = {ref}}, a)
	testing.expect_value(t, mismatch, Write_Diagnostic.Invalid)
	_, unbound := lower_write_input(doc, {}, a)
	testing.expect_value(t, unbound, Write_Diagnostic.Invalid)

	doc = `mutation { uploadMedia(filePath:"/private/synthetic.png",mediaCategory:"tweet_image",additionalOwners:[]){ok payload} }`
	ref.path = "/private/synthetic.png"
	o, status = lower_write_input(doc, {files = {ref}}, a)
	if !testing.expect(t, status == .Valid) {return}
	owners, supplied := spec.value(&o, "additionalOwners").([]string)
	testing.expect(t, supplied && len(owners) == 0)
	_, wire_allowed := build_wire(o, spec.ORIGIN, "", a)
	testing.expect(t, !wire_allowed)
}

@(test)
x_writer_targets_bound_to_ordered_resource_coordinates :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)

	first, first_ok := writer_test_input(.delete_account_activity_subscription, `{"webhookId":"a/b","userId":"c"}`, "ok", a)
	second, second_ok := writer_test_input(.delete_account_activity_subscription, `{"webhookId":"a","userId":"b/c"}`, "ok", a)
	left, left_handled, left_ok := write_target(first, a)
	right, right_handled, right_ok := write_target(second, a)
	testing.expect(t, first_ok && second_ok && left_handled && right_handled && left_ok && right_ok && left != right)

	dm, decoded := writer_test_input(.create_direct_message_conversation, `{"participantIds":["42","43"],"text":"Hi"}`, "id", a)
	other, decoded_other := writer_test_input(.create_direct_message_conversation, `{"participantIds":["42","43"],"text":"Changed"}`, "id", a)
	swapped, decoded_swapped := writer_test_input(.create_direct_message_conversation, `{"participantIds":["43","42"],"text":"Hi"}`, "id", a)
	alpha, alpha_handled, alpha_ok := write_target(dm, a)
	beta, beta_handled, beta_ok := write_target(other, a)
	gamma, gamma_handled, gamma_ok := write_target(swapped, a)
	testing.expect(t, decoded && decoded_other && decoded_swapped && alpha_handled && beta_handled && gamma_handled &&
		alpha_ok && beta_ok && gamma_ok && alpha == beta && alpha != gamma)
}
