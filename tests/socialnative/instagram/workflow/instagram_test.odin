package instagram_workflow_test

import "core:testing"
import "core:strings"
import fp "../../../../odin/flowplan"
import rh "../../../../odin/runhost"
import spec "../../../../odin/connectors/instagram/spec"

BEGIN :: `{"format":"noko-plan-2","id":"instagram-fixture","entryStepId":"start","nodes":[{"id":"start","kind":"literal","text":"fixture"},{"id":"ig","kind":"native","native":`
END :: `}],"steps":[{"id":"start","nodeId":"start"},{"id":"read","nodeId":"ig"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"read"}}]}`

@(test)
instagram_saved_read_lowers_and_checks_exact_rights :: proc(t: ^testing.T) {
 source := BEGIN + `{"op":"instagram.media.list","version":1,"account":"ir","operands":{"login":"instagram","target-account":"123","limit":2,"after":"next_="}}` + END
 plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
 defer fp.release(&plan)
 if !testing.expect_value(t, diagnostic.code, fp.Code.None) {return}
 op, scoped, projected := fp.native(&plan, 1)
 view, typed := scoped.(fp.Instagram_View)
 if !testing.expect(t, projected && typed && op == .Instagram) {return}
 grant := rh.Instagram_Grant{operation = .Media_List, account = "ir"}
 testing.expect(t, rh.instagram_workflow_rights(view, &grant, true))
 testing.expect(t, rh.instagram_workflow_rights(view, &grant, false))
 read, read_ok := view.operands.(spec.Read)
 testing.expect(t, read_ok && read.selection.values[.After] == "next_=")
 grant.rights.related[0] = {operation = "media.list", account = "ir"}
 testing.expect(t, !rh.instagram_workflow_rights(view, &grant, false))
}

@(test)
instagram_saved_mutation_checks_file_and_yes :: proc(t: ^testing.T) {
 source := BEGIN + `{"op":"instagram.moderate.reply","version":1,"account":"iw","operands":{"login":"facebook","target-account":"123","comment-id":"456","input":{"path":"reply.json","length":20,"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}}` + END
 plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
 defer fp.release(&plan)
 if !testing.expect_value(t, diagnostic.code, fp.Code.None) {return}
 op, scoped, projected := fp.native(&plan, 1)
 view, typed := scoped.(fp.Instagram_View)
 if !testing.expect(t, projected && typed && op == .Instagram) {return}
 grant := rh.Instagram_Grant{operation = .Reply, account = "iw"}
 testing.expect(t, !rh.instagram_workflow_rights(view, &grant, true))
 grant.rights.read.count, grant.rights.read.paths[0] = 1, "reply.json"
 testing.expect(t, rh.instagram_workflow_rights(view, &grant, true))
 grant.approval.apply = "12345678901234567890123456789012"
 grant.approval.confirm = "1234567890123456789012345678901212345678901234567890123456789012"
 testing.expect(t, !rh.instagram_workflow_rights(view, &grant, true))
 testing.expect(t, !rh.instagram_workflow_rights(view, &grant, false))
 grant.approval.assertions.yes = true
 testing.expect(t, rh.instagram_workflow_rights(view, &grant, false))
 grant.rights.read.paths[0] = "other.json"
 testing.expect(t, !rh.instagram_workflow_rights(view, &grant, false))
}

@(test)
instagram_disallows_conflicting_saved_cursor_aliases :: proc(t: ^testing.T) {
 source := BEGIN + `{"op":"instagram.media.list","version":1,"account":"ir","operands":{"login":"instagram","target-account":"123","after":"valid","cursor":"valid"}}` + END
 plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
 defer fp.release(&plan)
 testing.expect(t, diagnostic.code != .None)
}

@(test)
instagram_saved_media_target_spellings :: proc(t: ^testing.T) {
 cases := [?]struct {operands: string, valid: bool}{
  {`{"login":"instagram","target-account":"123","limit":2}`, true},
  {`{"login":"instagram","account-id":"123","limit":2}`, true},
  {`{"login":"instagram","accountId":"123","limit":2}`, true},
  {`{"target-account":"123","limit":2}`, false},
  {`{"account-id":"123","limit":2}`, false},
  {`{"accountId":"123","limit":2}`, false},
  {`{"login":"instagram","target-account":"123","account-id":"123"}`, false},
  {`{"login":"instagram","target-account":"123","accountId":"123"}`, false},
  {`{"login":"instagram","account-id":"123","accountId":"123"}`, false},
 }
 for item in cases {
  source, allocated := strings.concatenate({
   BEGIN, `{"op":"instagram.media.list","version":1,"account":"ir","operands":`, item.operands, "}", END,
  }, context.allocator)
  if !testing.expect(t, allocated == nil) {return}
  defer delete(source)
  plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
  defer fp.release(&plan)
  if !testing.expect_value(t, diagnostic.code == .None, item.valid) || !item.valid {continue}
  op, scoped, projected := fp.native(&plan, 1)
  view, typed := scoped.(fp.Instagram_View)
  if !testing.expect(t, projected && typed && op == .Instagram) {continue}
  id, login, selection, _ := spec.parts(view.operands)
  testing.expect_value(t, id, spec.ID.Media_List)
  testing.expect_value(t, login, spec.Login.Instagram)
  testing.expect_value(t, selection.values[.Target_Account], "123")
  testing.expect_value(t, selection.values[.Limit], "2")
 }
}
