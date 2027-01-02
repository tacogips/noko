package x_saved_consumer

import "core:mem"
import "core:strings"
import "core:testing"
import spec "../../../../odin/connectors/x/spec"
import fp "../../../../odin/flowplan"
import rh "../../../../odin/runhost"

BEGIN :: `{"format":"noko-plan-2","id":"x-accept","entryStepId":"start","nodes":[{"id":"literal","kind":"literal","text":"go"},{"id":"native","kind":"native","native":`
END :: `}],"steps":[{"id":"start","nodeId":"literal"},{"id":"effect","nodeId":"native"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"effect"}}]}`
PAIR :: rh.Social_Approval{
	apply = "10101010101010101010101010101010",
	confirm = "abababababababababababababababababababababababababababababababab",
}

@(test)
x_acceptance_saved_rule_grant_and_mode :: proc(t: ^testing.T) {
	for source in ([?]string{
		`{"op":"x.update_stream_rules","version":1,"account":"xw","operands":{"select":"summary","addJSON":"[{\"value\":\"a\"}]","dryRun":true}}`,
		`{"op":"x.update_stream_rules","version":1,"account":"xw","operands":{"select":"summary","addJSON":"[{\"value\":\"a\"}]","dryRun":false}}`,
		`{"op":"x.update_stream_rules","version":1,"account":"xw","operands":{"select":"summary","addJSON":"[{\"value\":\"a\"}]"}}`,
	}) {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		text, alloc := strings.concatenate({BEGIN, source, END}, a)
		if !testing.expect(t, alloc == nil) {return}
		plan, diagnostic := fp.compile(transmute([]u8)text, nil, a)
		defer fp.release(&plan)
		if !testing.expect_value(t, diagnostic.code, fp.Code.None) {continue}
		_, op, tagged, loaded := rh.native_service_preview(&plan,
			{authority = {0 = 1}, id = "x-accept", sequence = 1}, fp.Step_Index(1))
		view, typed := tagged.(fp.X_View)
		if !testing.expect(t, loaded && typed && op == .X) {continue}
		validation := strings.contains(source, `"dryRun":true`)
		correct := spec.Right{76, "rules.validate"} if validation else spec.Right{41, "update_stream_rules"}
		other_right := spec.Right{41, "update_stream_rules"} if validation else spec.Right{76, "rules.validate"}
		grant := rh.X_Grant{operation = .update_stream_rules, account = "xw", primary = correct}
		preview, preview_valid := rh.x_workflow_command(view, &grant, true)
		testing.expect_value(t, preview_valid && preview.verb == .Plan, !validation)
		testing.expect_value(t, rh.x_workflow_rights(view, &grant, false), validation)
		grant.approval = PAIR
		testing.expect_value(t, rh.x_workflow_rights(view, &grant, false), !validation)
		grant.approval.confirm = ""
		testing.expect(t, !rh.x_workflow_rights(view, &grant, false))
		grant.approval = {} if validation else PAIR
		wrong := grant
		wrong.primary = other_right
		testing.expect(t, !rh.x_workflow_rights(view, &wrong, false))
		wrong.primary = {correct.id, other_right.name}
		testing.expect(t, !rh.x_workflow_rights(view, &wrong, false))
		wrong = grant
		wrong.rights.related[0] = {other_right.name, "xw"}
		wrong.rights.related_count = 1
		testing.expect(t, !rh.x_workflow_rights(view, &wrong, false))
		wrong = grant
		wrong.account = "other"
		testing.expect(t, !rh.x_workflow_rights(view, &wrong, false))
	}
}

@(test)
x_acceptance_saved_selector_presence :: proc(t: ^testing.T) {
	text :: BEGIN +
		`{"op":"x.hide_reply","version":1,"account":"xw","operands":{"postId":"42","hidden":false,"select":"ok","origin":"api.twitter.com","credential":"oauth1"}}` +
		END
	plan, diagnostic := fp.compile(transmute([]u8)string(text), nil, context.allocator)
	defer fp.release(&plan)
	if !testing.expect_value(t, diagnostic.code, fp.Code.None) {return}
	_, _, native, found := rh.native_service_preview(&plan,
		{authority = {0 = 1}, id = "x-accept", sequence = 1}, fp.Step_Index(1))
	view, typed := native.(fp.X_View)
	if !testing.expect(t, found && typed) {return}
	pinned, valid := spec.decode_choices(.hide_reply, "api.twitter.com", "oauth1")
	if !testing.expect(t, valid) {return}
	testing.expect_value(t, view.choices, pinned)
	grant := rh.X_Grant{operation = .hide_reply, account = "xw", primary = {48, "hide_reply"}, choices = pinned}
	_, admitted := rh.x_workflow_command(view, &grant, true)
	testing.expect(t, admitted)
	for choices in ([?][2]string{{"", "oauth1"}, {"api.twitter.com", ""},
		{"api.x.com", "oauth1"}, {"api.twitter.com", "bearer"}}) {
		mutated, ok := spec.decode_choices(.hide_reply, choices[0], choices[1])
		if !testing.expect(t, ok) {continue}
		grant.choices = mutated
		_, accepted := rh.x_workflow_command(view, &grant, true)
		testing.expect(t, !accepted)
	}
}
