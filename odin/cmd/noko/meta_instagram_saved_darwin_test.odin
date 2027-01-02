#+build darwin
#+test
package main

import "core:mem"
import "core:testing"
import instagram "../../connectors/instagram/spec"
import ig_host "../../connectors/instagram/host"
import meta "../../connectors/metamarketing/spec"
import fp "../../flowplan"
import rh "../../runhost"

@(test)
instagram_saved_adapter_projects_read_without_allowing_preview_io :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"media","entryStepId":"start","nodes":[` +
		`{"id":"start","kind":"literal","text":"read media"},` +
		`{"id":"media","kind":"native","native":{"op":"instagram.media.list","version":1,"account":"ir","operands":{"login":"instagram","accountId":"123","limit":2}}}],` +
		`"steps":[{"id":"start","nodeId":"start"},{"id":"read","nodeId":"media"}],` +
		`"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"read"}}]}`
	candidate, id, accepted := register_candidate(transmute([]u8)string(source), "")
	defer delete(candidate)
	defer delete(id)
	if !testing.expect(t, accepted && id == "media" && string(candidate) == source) {return}
	plan, note := fp.compile(candidate, nil, context.allocator)
	defer fp.release(&plan)
	if !testing.expect_value(t, note.code, fp.Code.None) {return}
	coord, valid := rh.catalog_token_parse("01010101010101010101010101010101/media/3")
	if !testing.expect(t, valid) {return}
	preview, op, native_view, found := rh.native_service_preview(&plan, coord, 1)
	view, typed := native_view.(fp.Instagram_View)
	if !testing.expect(t, found && typed && op == .Instagram && preview.step == "read") {return}
	grant := rh.Instagram_Grant{operation = .Media_List, account = "ir"}
	command, admitted := instagram_saved_command(view, &grant, false)
	operands, read := command.operands.(instagram.Read)
	testing.expect(t, admitted && read && command.mode == .Read && command.login == .Instagram)
	testing.expect_value(t, operands.selection.values[.Target_Account], "123")
	testing.expect_value(t, operands.selection.values[.Limit], "2")

	// The sentinel prevents private I/O even if the saved preview gate regresses.
	prior := instagram_open_host
	defer instagram_open_host = prior
	instagram_open_host = proc(_: ^rh.Native_Dispatch, _: bool, _: ^ig_host.Environment, _: mem.Allocator) -> bool {
		return false
	}
	testing.expect_value(t, instagram_workflow_preview(view, &grant, preview), 2)
}

@(test)
metamarketing_saved_adapter_refuses_plan_review_command :: proc(t: ^testing.T) {
	view := fp.Meta_Marketing_View{version = 1, operation = .Plan_Reconcile, account = "fw",
		operands = meta.Write{target_account = "act_123", api_version = "v25.0", input = {path = "p.json", length = 19, sha256 = {0 = 1}}}}
	grant := rh.Meta_Marketing_Grant{operation = .Plan_Reconcile, account = "fw"}
	_, preview := metamarketing_saved_command(view, &grant, true)
	testing.expect(t, !preview)
	grant.rights = {reader_account = "fr", reader_grant = "graph.get", related_count = 1,
		related = {0 = {operation = "plan.apply", account = "fw"}}, read = {count = 1, paths = {0 = "p.json"}}}
	_, bound := metamarketing_saved_command(view, &grant, false)
	testing.expect(t, !bound)
}
