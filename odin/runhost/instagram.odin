package runhost

import fp "../flowplan"
import ig "../connectors/instagram/spec"

@(private)
instagram_exact_file :: proc(grants: Social_File_Grants, path: string) -> bool {
 expected: Social_File_Grants
 if path != "" {expected.count = 1; expected.paths[0] = path}
 return expected == grants
}

// Pure admission for an exact checked view and the corresponding grant arm.
instagram_workflow_rights :: proc(view: fp.Instagram_View, grant: ^Instagram_Grant, preview: bool) -> bool {
 if grant == nil || view.version != ig.VERSION || grant.operation != view.operation ||
    grant.account != view.account || !ig.account_alias(view.account) ||
    !ig.saved(view.operation) || ig.validate(view.operation, view.operands) != .Ok {return false}
 id, _, operands, file := ig.parts(view.operands)
 path := operands.values[.Input]
 if path != "" && file == {} {return false}
 rights := grant.rights
 if rights.paid || rights.create != {} || rights.headers != {} {return false}
 if id == .Decode {
  if !instagram_exact_file(rights.body, path) || rights.read != {} {return false}
 } else if !instagram_exact_file(rights.read, path) || rights.body != {} {return false}
 if id == .OEmbed {
  extra := rights.related[0]
  if rights.related_count != 1 || extra.operation != "oembed.get" ||
     !ig.account_alias(extra.account) || extra.account == grant.account {return false}
 } else if rights.related_count != 0 {return false}
 for i in int(rights.related_count)..<len(rights.related) {
  if rights.related[i] != {} {return false}
 }
 if id == .Upload || id == .Publish {
  if !ig.account_alias(rights.reader_account) || !ig.predecessor_grant(id, rights.reader_grant) {return false}
  if id == .Upload && grant.account == operands.values[.Upload_Account] {return false}
 } else if rights.reader_account != "" || rights.reader_grant != "" {return false}
 if preview || ig.get(id).effect != .Mutation {return grant.approval == {}}
 return ig.hex_text(grant.approval.apply, 32) && ig.hex_text(grant.approval.confirm, 64) &&
        grant.approval.assertions == Social_Assertions{yes = true}
}
