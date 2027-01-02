package gmail_action_contracts

import "core:fmt"
import "core:testing"
import ga "../../../../odin/connectors/gmail/spec"
import fp "../../../../odin/flowplan"
import ph "../../../../odin/planhost"
import rh "../../../../odin/runhost"

@(private)
PLAN_BEGIN :: `{"format":"noko-plan-2","id":"fixture","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"start"},{"id":"gmail","kind":"native","native":`
@(private)
PLAN_END :: `}],"steps":[{"id":"start","nodeId":"seed"},{"id":"use","nodeId":"gmail"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"use"}}]}`
@(private)
ID :: "123456789abcdef0123456789abcdef0"
@(private)
TAG :: ID + ID

@(test)
gmail_action_saved_source_contract :: proc(t: ^testing.T) {
	for c in ([]struct{source: string, op: ga.ID, first: int}{
		{`{"op":"gmail.digest","version":1,"account":"local","operands":{"q":"in:inbox","first":100}}`, .Digest, 100},
		{`{"op":"gmail.messages_search","version":1,"account":"local","operands":{"q":"in:inbox"}}`, .Messages_Search, 0},
		{`{"op":"gmail.insert_message","version":1,"account":"local","operands":{"rawSha256":"` + TAG + `","deleted":false,"labelIds":["one","two"]}}`, .Insert_Message, 0},
		{`{"op":"gmail.send_draft","version":1,"account":"local","operands":{"id":"d1"}}`, .Send_Draft, 0},
		{`{"op":"gmail.profile","version":"1","account":"local","operands":{}}`, .Invalid, 0},
		{`{"op":"gmail.digest","version":1,"account":"local","operands":{"q":"in:inbox","first":0}}`, .Invalid, 0},
		{`{"op":"gmail.digest","version":1,"account":"local","operands":{"q":"in:inbox","first":101}}`, .Invalid, 0},
		{`{"op":"gmail.messages_list","version":1,"account":"local","operands":{"q":"one","\u0071":"two"}}`, .Invalid, 0},
		{`{"op":"gmail.messages_list","version":1,"account":"local","operands":{"q":{"param":"query"}}}`, .Invalid, 0},
		{`{"op":"gmail.messages_list","version":1,"account":"local","operands":{"q":"nul\u0000"}}`, .Invalid, 0},
		{`{"op":"gmail.send_forward","version":1,"account":"local","operands":{"mailSha256":"` + TAG + `","message":"m1","as-attachment":false}}`, .Invalid, 0},
		{`{"op":"gmail.insert_message","version":1,"account":"local","operands":{"rawSha256":"` + TAG + `","neverMarkSpam":false}}`, .Invalid, 0},
	}) {
		src := fmt.tprintf("%s%s%s", PLAN_BEGIN, c.source, PLAN_END)
		plan, diagnostic := ph.open_inputs(transmute([]u8)src, {}, ph.stored_native_caps(), context.allocator)
		defer fp.release(&plan)
		if c.op == .Invalid {
			testing.expect(t, diagnostic.code != .None && diagnostic.code != .Invalid_Entry && plan == nil)
			continue
		}
		if !testing.expect_value(t, diagnostic.code, fp.Code.None) {continue}
		route, routing := fp.route(&plan, 0, "start")
		next, local := route.(fp.Next)
		if !testing.expect(t, routing.code == .None && local && next.step == 1) {continue}
		effect, found := fp.step(&plan, next.step)
		if !testing.expect(t, found && effect.id == "use" && effect.role == .Ordinary && effect.route == .Finish) {continue}
		op, native, admitted := fp.native(&plan, effect.node)
		view, typed := native.(fp.Gmail_Action_View)
		if !testing.expect(t, admitted && typed && op == .Gmail_Action && fp.gmail_action_view_valid(view)) {continue}
		testing.expect_value(t, view.operation, c.op)
		testing.expect_value(t, view.selection.first, c.first)
		if c.op == .Insert_Message {
			testing.expect_value(t, view.selection.values[.Deleted], "false")
			testing.expect_value(t, view.selection.values[.Label_Ids], `["one","two"]`)
		}
	}
}

@(test)
gmail_action_cli_selector_contract :: proc(t: ^testing.T) {
	prefix := []string{"--store", "/private/fixture/runs", "--run-id", "1", "--authorize-launch", "--connector-grant"}
	for c in ([]struct{tail: []string, valid: bool}{
		{{"gmail.digest@local", "--connector-store-read"}, true},
		{{"gmail.digest@local", "--connector-store-read", "--connector-store-read"}, false},
		{{"gmail.digest@local"}, false},
		{{"gmail.profile@local", "--connector-store-read"}, false},
		{{"gmail.collect@local", "--connector-store-read"}, false},
		{{"gmail.resume@local"}, true},
		{{"gmail.draft_create@local", "--connector-apply", ID, "--connector-confirm", TAG}, true},
		{{"gmail.attachment_get@local", "--connector-create-grant", "/private/fixture/file"}, true},
		{{"gmail.attachment_get@local", "--connector-create-grant", "/private/fixture//file"}, false},
		{{"gmail.send_reply@local", "--connector-apply", ID, "--connector-confirm", TAG,
		  "--allow-send", "--connector-reader-grant", "message_get"}, true},
		{{"gmail.send_reply@local", "--connector-apply", ID, "--connector-confirm", TAG,
		  "--allow-send", "--connector-reader-grant", "draft_get"}, false},
		{{"gmail.send_message@local", "--connector-apply", ID, "--connector-confirm", TAG,
		  "--allow-send", "--connector-reader-grant", "message_get"}, false},
		{{"gmail.trash_message@local", "--connector-apply", ID, "--connector-confirm", TAG,
		  "--allow-modify", "--connector-target", "m1"}, true},
		{{"gmail.trash_message@local", "--connector-apply", ID, "--connector-confirm", TAG,
		  "--allow-modify", "--allow-delete", "--connector-target", "m1"}, false},
		{{"gmail.import_message@local", "--connector-apply", ID, "--connector-confirm", TAG, "--allow-insert"}, false},
		{{"gmail.import_message@local", "--connector-apply", ID, "--connector-confirm", TAG, "--allow-import"}, true},
		{{"gmail.insert_message@local@other", "--connector-apply", ID, "--connector-confirm", TAG, "--allow-insert"}, false},
	}) {
		words: [32]string
		n := copy(words[:], prefix)
		n += copy(words[n:], c.tail)
		_, result := rh.parse("resume", words[:n])
		testing.expectf(t, (result == .Ok) == c.valid, "unexpected selector result for %v", c.tail)
	}
}

@(test)
gmail_action_typed_grant_checks_the_selected_save_and_targets :: proc(t: ^testing.T) {
	view := fp.Gmail_Action_View{version = ga.VERSION, operation = .Attachment_Get, account = "local"}
	view.selection.values[.Id] = "p1"
	view.selection.values[.Message] = "m1"
	view.selection.values[.Save] = "/private/fixture/file"
	g := rh.Gmail_Action_Grant{operation = view.operation, account = view.account, has_create = true,
		create_grant = view.selection.values[.Save]}
	grant: rh.Service_Grant = g
	testing.expect(t, rh.native_service_grant_matches(&grant, .Gmail_Action, view))
	g.create_grant = "/private/fixture/other"
	grant = g
	testing.expect(t, !rh.native_service_grant_matches(&grant, .Gmail_Action, view))
	testing.expect(t, !rh.native_service_grant_matches(&grant, .Gmail_Collect, view))
	view.operation, view.selection = .Batch_Delete_Messages, {}
	view.selection.values[.Ids] = "m2,m1"
	g = {operation = view.operation, account = view.account, allowance = .Delete,
		has_target = true, target = "m2,m1", apply = ID, confirm = TAG}
	grant = g
	testing.expect(t, rh.native_service_grant_matches(&grant, .Gmail_Action, view))
	g.target = "m1,m2"
	grant = g
	testing.expect(t, !rh.native_service_grant_matches(&grant, .Gmail_Action, view))
}
