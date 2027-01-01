#+test
package x

import "core:mem"
import "core:strings"
import "core:testing"
import soc "../soceffects"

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

@(test)
x_writer_rules_graphql_aliases_and_partial_in_both_modes :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	query_start :: `{"query":"mutation Check($dry:Boolean,$all:Boolean,$add:String,$delete:String) {` +
	               ` result:updateStreamRules(dryRun:$dry,deleteAll:$all,addJSON:$add,deleteJSON:$delete) { `
	variables_end :: `,"add":"[{\"value\":\"cats\",\"tag\":\"t\"}]","delete":"{\"ids\":[\"1\"]}"}}`
	full :: "when:sent rows:rules { key:id value tag } page:pageInfo { count:resultCount nextToken previousToken newestId oldestId } " +
	        "counts:summary { created rejected:notCreated deleted notDeleted valid invalid } issues:errors { code:status detail title type }"
	for selection in ([?]struct {fields, partial, clean: string}{
		{full,
		 `{"result":{"when":"now","rows":[{"key":"2","value":"cats","tag":"t"}],"page":{"count":1,"nextToken":null,"previousToken":"p","newestId":"2","oldestId":"1"},"counts":{"created":1,"rejected":2,"deleted":3,"notDeleted":4,"valid":null,"invalid":null},"issues":[{"code":400,"detail":null,"title":null,"type":null}]}}`,
		 `{"result":{"when":null,"rows":[{"key":"2","value":"cats","tag":null}],"page":{"count":9,"nextToken":"n","previousToken":null,"newestId":null,"oldestId":null},"counts":{"created":0,"rejected":null,"deleted":null,"notDeleted":null,"valid":0,"invalid":0},"issues":null}}`},
		{"counts:summary { created }", `{"result":{"counts":{"created":1}}}`, `{"result":{"counts":{"created":0}}}`},
	}) {
		for dry in ([?]bool{false, true}) {
			flags := `"dry":true,"all":false` if dry else `"dry":false,"all":true`
			document, err := strings.concatenate({
				query_start, selection.fields, ` } }","variables":{`, flags, variables_end,
			}, a)
			if !testing.expect_value(t, err, mem.Allocator_Error.None) {continue}
			o, diagnostic := lower_write_input(document, {}, a)
			if !testing.expectf(t, diagnostic == .Valid, "GraphQL lowering returned %v for %s", diagnostic, document) {continue}
			right := spec.Right{76, "rules.validate"} if dry else spec.Right{41, "update_stream_rules"}
			wire: soc.Wire
			built: bool
			if dry {
				wire, built = rule_validation_wire(o, right, spec.ORIGIN, a)
			} else {
				wire, built = build_wire(o, spec.ORIGIN, "", a)
			}
			if !testing.expectf(t, built, "Could not build wire for %s", document) {continue}
			target := "/2/tweets/search/stream/rules?dry_run=true&delete_all=false" if dry else
			          "/2/tweets/search/stream/rules?dry_run=false&delete_all=true"
			testing.expect_value(t, wire.method, soc.Method.POST)
			testing.expect_value(t, wire.target, target)
			testing.expect_value(t, string(wire.body), `{"add":[{"value":"cats","tag":"t"}],"delete":{"ids":["1"]}}`)
			testing.expect_value(t, wire.limits.body, u64(1_048_576))
			testing.expect_value(t, wire.limits.error_body, u64(16_384))
			seal, sealed := soc.wire_digest(&wire)
			if !testing.expect(t, sealed) {continue}
			for v in ([?]struct {body, expected: string, category: soc.Category}{
				{`{"data":[{"id":"2","value":"cats","tag":"t","hidden":true}],"meta":{"sent":"now","summary":{"created":1,"not_created":2,"deleted":3,"not_deleted":4},"previous_token":"p","newest_id":"2","oldest_id":"1"},"errors":[{"status":400,"title":"canary","detail":"private rule text","type":"problem"}]}`, selection.partial, .Partial},
				{`{"data":[{"id":"2","value":"cats"}],"sent":"decoy","meta":{"sent":1,"summary":{"created":0,"valid":0,"invalid":0},"result_count":9,"next_token":"n"},"errors":[]}`, selection.clean, .Complete},
			}) {
				response := writer_test_response(v.body)
				if dry {
					page, selected, accepted := rule_validation_reply(o, right, &response, {}, a)
					testing.expect(t, accepted && page.items == 1 && page.partial == (v.category == .Partial))
					testing.expect_value(t, selected, v.expected)
				} else {
					receipt, selected := match_bound_write(o, seal, &wire, &response, {}, a)
					testing.expect_value(t, receipt.category, v.category)
					testing.expect_value(t, selected, v.expected)
				}
			}
		}
	}
}

@(test)
x_writer_rules_graphql_omitted_optional_variables_stay_absent :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	for v in ([?]struct {document, body: string}{
		{`{"query":"mutation M($add:String,$dry:Boolean,$all:Boolean){r:updateStreamRules(addJSON:$add,deleteJSON:\"{\\\"ids\\\":[\\\"1\\\"]}\",dryRun:$dry,deleteAll:$all){ when:sent }}","variables":{}}`,
		 `{"delete":{"ids":["1"]}}`},
		{`{"query":"mutation M($delete:String,$dry:Boolean){r:updateStreamRules(addJSON:\"[]\",deleteJSON:$delete,dryRun:$dry){ when:sent }}"}`,
		 `{"add":[]}`},
	}) {
		o, valid := lower_write(v.document, a)
		if !testing.expect(t, valid, v.document) {continue}
		wire, built := build_wire(o, spec.ORIGIN, "", a)
		testing.expect(t, built && wire.method == .POST)
		testing.expect_value(t, wire.target, "/2/tweets/search/stream/rules")
		testing.expect_value(t, string(wire.body), v.body)
	}
}

@(test)
x_writer_rules_graphql_explicit_null_is_invalid :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	// Keep a sibling body in every case so omitting the tested argument still
	// leaves an otherwise valid rule update.
	route :: "/2/tweets/search/stream/rules"
	for v in ([?]struct {name, kind, sibling, escaped_sibling, value, target, body: string}{
		{"addJSON", "String", `deleteJSON:"{}"`, `deleteJSON:\"{}\"`, `"[]"`, route, `{"add":[],"delete":{}}`},
		{"deleteJSON", "String", `addJSON:"[]"`, `addJSON:\"[]\"`, `"{}"`, route, `{"add":[],"delete":{}}`},
		{"dryRun", "Boolean", `addJSON:"[]"`, `addJSON:\"[]\"`, "false", route + "?dry_run=false", `{"add":[]}`},
		{"deleteAll", "Boolean", `addJSON:"[]"`, `addJSON:\"[]\"`, "false", route + "?delete_all=false", `{"add":[]}`},
	}) {
		literal, literal_err := strings.concatenate({`mutation {updateStreamRules(`, v.sibling, ",", v.name, ":"}, a)
		if !testing.expect_value(t, literal_err, mem.Allocator_Error.None) {continue}
		variable, variable_err := strings.concatenate({`{"query":"mutation M($v:`, v.kind, `){updateStreamRules(`,
			v.escaped_sibling, ",", v.name, `:$v){sent}}","variables":{"v":`}, a)
		if !testing.expect_value(t, variable_err, mem.Allocator_Error.None) {continue}
		for carrier in ([?]struct {prefix, suffix: string}{
			{literal, `){sent}}`},
			{variable, `}}`},
		}) {
			document, err := strings.concatenate({carrier.prefix, "null", carrier.suffix}, a)
			if !testing.expect_value(t, err, mem.Allocator_Error.None) {continue}
			_, status := lower_write_input(document, {}, a)
			testing.expectf(t, status == .Invalid, "Explicit null should return Invalid, got %v for %s", status, document)

			control, control_err := strings.concatenate({carrier.prefix, v.value, carrier.suffix}, a)
			if !testing.expect_value(t, control_err, mem.Allocator_Error.None) {continue}
			o, control_status := lower_write_input(control, {}, a)
			if !testing.expectf(t, control_status == .Valid, "Positive control returned %v for %s", control_status, control) {continue}
			wire, built := build_wire(o, spec.ORIGIN, "", a)
			testing.expectf(t, built && wire.method == .POST && wire.target == v.target && string(wire.body) == v.body,
				"Expected POST %s with %s, got %v %s with %s (built=%v) for %s",
				v.target, v.body, wire.method, wire.target, string(wire.body), built, control)
		}
	}
}

@(test)
x_writer_rules_graphql_document_bound_and_selection :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	for document in ([?]string{
		`mutation {updateStreamRules(addJSON:"[]"){sent{status}}}`,
		`mutation {updateStreamRules(addJSON:"[]"){rules}}`,
		`mutation {updateStreamRules(addJSON:"[]"){summary{badCounter}}}`,
		`mutation {updateStreamRules(addJSON:"[]"){same:sent same:summary{created}}}`,
		`{"query":"mutation M($dry:Boolean){updateStreamRules(addJSON:\"[]\",dryRun:$dry){sent}}","variables":{"dry":"false"}}`,
	}) {
		_, status := lower_write_input(document, {}, a)
		testing.expect(t, status == .Invalid, document)
	}
	source, err := make([]u8, 262_145, a)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return}
	for &byte in source {byte = ' '}
	copy(source, `mutation {updateStreamRules(addJSON:"[]"){sent}}`)
	_, at_limit := lower_write_input(string(source[:262_144]), {}, a)
	_, over_limit := lower_write_input(string(source), {}, a)
	testing.expect_value(t, at_limit, Write_Diagnostic.Valid)
	testing.expect_value(t, over_limit, Write_Diagnostic.Invalid)
}

@(test)
x_writer_rules_graphql_missing_members_keep_only_supplied_operands :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)

	envelope :: `{"query":"mutation M($dry:Boolean){updateStreamRules(dryRun:$dry,addJSON:\"[]\"){sent}}"`
	for document in ([?]string{
		`mutation M($dry:Boolean){updateStreamRules(dryRun:$dry,addJSON:"[]"){sent}}`,
		envelope + `}`,
		envelope + `,"variables":null}`,
		envelope + `,"variables":{}}`,
		`{"query":"mutation M($dry:Boolean,$add:String){updateStreamRules(dryRun:$dry,addJSON:$add){sent}}","variables":{"add":"[]"}}`,
	}) {
		o, status := lower_write_input(document, {}, a)
		if !testing.expect(t, status == .Valid, document) {continue}
		testing.expect_value(t, o.timeout_ms, 30000)
		right, mode, admitted := write_right(o)
		testing.expect(t, admitted && mode == .Write && right == (spec.Right{41, "update_stream_rules"}))
		wire, built := build_wire(o, spec.ORIGIN, "", a)
		testing.expect(t, built && wire.method == .POST, document)
		testing.expect_value(t, wire.target, "/2/tweets/search/stream/rules")
		testing.expect_value(t, string(wire.body), `{"add":[]}`)
	}
	for document in ([?]string{
		`{"query":"mutation M($dry:Boolean,$add:String){updateStreamRules(dryRun:$dry,addJSON:$add){sent}}","variables":{"add":"[]","dry":null}}`,
		`{"query":"mutation M($dry:Boolean,$add:String){updateStreamRules(addJSON:$add,dryRun:$dry){sent}}","variables":{"add":"[]","\u0064ry":null}}`,
		`mutation M($add:String,$delete:String){updateStreamRules(addJSON:$add,deleteJSON:$delete,deleteAll:true){sent}}`,
	}) {
		_, status := lower_write_input(document, {}, a)
		testing.expect(t, status == .Invalid, document)
	}
}

@(test)
x_writer_rules_graphql_cli_pairs_aliases_null_and_grants :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)

	envelope :: `{"query":"mutation M($v:Boolean,$add:String){r:updateStreamRules(deleteAll:$v,dryRun:$v,addJSON:$add){when:sent rows:rules{key:id}}}","variables":{"add":"[]","v":`
	route :: "/2/tweets/search/stream/rules"
	args := [?]string{"graphql", "query", "", "--account", "writer", "--grant", "", "--timeout-ms", "1234", "--pretty", "--plan"}
	for v in ([?]struct {value, grant, target: string, verb: Verb, right_id: u16}{
		{"true", "rules.validate", route + "?dry_run=true&delete_all=true", .Read, 76},
		{"false", "update_stream_rules", route + "?dry_run=false&delete_all=false", .Plan, 41},
	}) {
		document, err := strings.concatenate({envelope, v.value, `}}`}, a)
		if !testing.expect_value(t, err, mem.Allocator_Error.None) {continue}
		args[2], args[6] = document, v.grant
		count := len(args)-1 if v.verb == .Read else len(args)
		invocation, parsed := cli_parse(args[:count], nil, a)
		if testing.expect(t, parsed, document) {
			cmd := invocation.command
			testing.expect(t, invocation.pretty && cmd.id == .update_stream_rules && cmd.verb == v.verb)
			testing.expect_value(t, cmd.primary, spec.Right{v.right_id, v.grant})
			testing.expect_value(t, cmd.operands.timeout_ms, 1234)
			testing.expect_value(t, cmd.operands.projection.root_alias, "r")
			wire, built := operation_wire(&cmd, spec.ORIGIN, "", a)
			testing.expect(t, built && wire.method == .POST, document)
			testing.expect_value(t, wire.target, v.target)
			testing.expect_value(t, string(wire.body), `{"add":[]}`)
		}
		literal_null, literal_err := strings.concatenate({
			`mutation {r:updateStreamRules(deleteAll:null,dryRun:`, v.value, `,addJSON:"[]"){when:sent rows:rules{key:id}}}`,
		}, a)
		if !testing.expect_value(t, literal_err, mem.Allocator_Error.None) {continue}
		for invalid in ([?]string{envelope + `null}}`, literal_null}) {
			args[2] = invalid
			rejected, accepted := cli_parse(args[:count], nil, a)
			testing.expect(t, !accepted && !rejected.unsupported, invalid)
		}
	}
}

@(test)
x_writer_rules_graphql_preserves_grammar_and_carrier_validation :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)

	for document in ([?]string{
		`mutation M($dry:Boolean=false){updateStreamRules(addJSON:"[]",dryRun:$dry){sent}}`,
		`mutation {updateStreamRules(addJSON:"[]"){sent ...Fields}} fragment Fields on StreamRulesMutationResult {sent}`,
		`mutation {updateStreamRules(addJSON:"[]"){sent ... on StreamRulesMutationResult {sent}}}`,
		`mutation {updateStreamRules(addJSON:"[]"){sent}} fragment Fields on StreamRulesMutationResult {sent}`,
		`mutation {updateStreamRules(addJSON:"[]"){sent} extra:updateStreamRules(addJSON:"[]"){sent}}`,
		`mutation {updateStreamRules(addJSON:"[]",unknown:false){sent}}`,
		`mutation M($v:Boolean){updateStreamRules(addJSON:"[]",dryRun:$v,dryRun:false){sent}}`,
		`mutation M($v:Boolean,$v:Boolean){updateStreamRules(addJSON:"[]",dryRun:$v){sent}}`,
		`mutation M($v:Boolean){updateStreamRules(addJSON:"[]"){sent}}`,
		`mutation {updateStreamRules(addJSON:"[]",dryRun:$v){sent}}`,
		`mutation M($v:Boolean!){updateStreamRules(addJSON:"[]",dryRun:$v){sent}}`,
		`{"query":"mutation M($v:Boolean!){updateStreamRules(addJSON:\"[]\",dryRun:$v){sent}}","variables":{"v":null}}`,
		`{"query":"mutation M($v:String){updateStreamRules(addJSON:\"[]\",dryRun:$v){sent}}","variables":{"v":"false"}}`,
		`{"query":"mutation M($v:Boolean){updateStreamRules(addJSON:\"[]\",dryRun:$v){sent}}","variables":{"v":false,"unknown":true}}`,
		`{"query":"mutation M($v:Boolean){updateStreamRules(addJSON:\"[]\",dryRun:$v){sent}}","variables":{"v":false,"\u0076":true}}`,
		`{"query":"mutation {updateStreamRules(addJSON:\"[]\"){sent}}","extra":true}`,
		`{"query":"mutation M($v:String){updateStreamRules(addJSON:$v,deleteJSON:\"{}\"){sent}}","variables":{"v":[null]}}`,
		`{"query":"mutation M($v:String){updateStreamRules(addJSON:$v,deleteJSON:\"{}\"){sent}}","variables":{"v":{"field":null}}}`,
		`{"query":"mutation M($v:Boolean){updateStreamRules(addJSON:\"[]\",dryRun:$v){sent}}","variables":{"v":[null]}}`,
		`{"query":"mutation M($v:Boolean){updateStreamRules(addJSON:\"[]\",dryRun:$v){sent}}","variables":{"v":{"field":null}}}`,
		`mutation {updateStreamRules(addJSON:"null",deleteJSON:"{}"){sent}}`,
		`mutation {updateStreamRules(addJSON:"{\"a\":null,\"\\u0061\":1}",deleteJSON:"{}"){sent}}`,
	}) {
		_, status := lower_write_input(document, {}, a)
		testing.expect(t, status == .Invalid, document)
	}

	document := `mutation {updateStreamRules(addJSON:"[{\"value\":\"cats\",\"extra\":[null]}]",deleteJSON:"{\"extra\":null}"){sent}}`
	o, valid := lower_write(document, a)
	if !testing.expect(t, valid, document) {return}
	wire, built := build_wire(o, spec.ORIGIN, "", a)
	testing.expect(t, built && wire.method == .POST)
	testing.expect_value(t, wire.target, "/2/tweets/search/stream/rules")
	testing.expect_value(t, string(wire.body), `{"add":[{"value":"cats","extra":[null]}],"delete":{"extra":null}}`)
}

@(test)
x_writer_graphql_other_root_keeps_optional_nulls :: proc(t: ^testing.T) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	for document in ([?]string{
		`mutation {updateStreamRules:createDirectMessage(participantId:"42",text:"Hi",attachments:null){id}}`,
		`{"query":"mutation M($a:[PostAttachmentInput!]){updateStreamRules:createDirectMessage(participantId:\"42\",text:\"Hi\",attachments:$a){id}}","variables":{"a":null}}`,
	}) {
		o, status := lower_write_input(document, {}, a)
		if !testing.expect(t, status == .Valid, document) {continue}
		testing.expect_value(t, o.id, spec.ID.create_direct_message)
		testing.expect_value(t, o.projection.root_alias, "updateStreamRules")
		wire, built := build_wire(o, spec.ORIGIN, "", a)
		testing.expect(t, built && wire.method == .POST)
		testing.expect_value(t, wire.target, "/2/dm_conversations/with/42/messages")
		testing.expect_value(t, string(wire.body), `{"text":"Hi"}`)
	}
}
