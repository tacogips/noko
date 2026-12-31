package instagram_host

import "core:mem"
import ig ".."
import spec "../spec"
import writer "../writer"
import sa "../../socialauth"
import soc "../../soceffects"

@(private)
prior_access :: proc(request: ^Request, allocator: mem.Allocator) -> (soc.Access, bool) {
 command := request.command
 // Standalone status proofs are exact grants on the original alias.
 if command.reader_account != command.account {return {}, false}
 previous := spec.resolve(command.reader_grant)
 if !spec.predecessor_grant(command.operation, command.reader_grant) {return {}, false}
 _, login, selected, _ := spec.parts(command.operands)
 target := selected.values[.Target_Account]
 root := ""
 if spec.get(previous).bounds.file_bytes != 0 {root = request.env.root_name}
 old_command := spec.Command{operation = previous}
 old_need := need(old_command, ig.profile(login, .Writer), ig.origin(login), .Bearer,
                  command.reader_account, target, root)
 old_binding, _ := sa.bind(request.env.auth_env, old_need, allocator)
 defer sa.binding_destroy(&old_binding)
 if !old_binding.valid || !ig.identity_matches(sa.binding_identity(&request.primary), sa.binding_identity(&old_binding)) ||
    sa.binding_snapshot(&request.primary) != sa.binding_snapshot(&old_binding) {return {}, false}
 old := request.access
 old.operation = u16(previous)
 old.generation = request.primary_generation
 old.rights = ig.digest("noko.instagram.predecessor-status.v1", command.reader_grant, command.reader_account, target)
 return old, true
}

@(private)
reopen_prior :: proc(request: ^Request, intent: soc.Intent_ID, allocator: mem.Allocator) -> (writer.Predecessor, bool) {
 command := request.command
 old, bound := prior_access(request, allocator)
 if !bound {return {}, false}
 previous := spec.ID(old.operation)
 _, _, selected, _ := spec.parts(command.operands)
 target := selected.values[.Target_Account]
 active := request.access
 request.access = old
 _, result := soc.status(&request.effects, old, intent, nil, allocator)
 request.access = active
 if result.category != .Complete || !result.durable || result.confirmed != 1 || result.evidence == {} ||
    result.correlation_len == 0 || int(result.correlation_len) > len(result.correlation) {return {}, false}
 container := selected.values[.Creation_Id]
 if string(result.correlation[:result.correlation_len]) != container {return {}, false}
 proof := writer.Predecessor{
  intent = intent, owner = old.owner, generation = old.generation, operation = previous,
  container = container, complete = true,
 }
 if command.operation == .Upload {
  if previous != .Create || selected.values[.Offset] == "" {return {}, false}
  offset, valid := spec.decimal(selected.values[.Offset])
  uri := selected.values[.Uri]
  if !valid || offset != 0 ||
     writer.predecessor_evidence(.Create, old.generation, target, container, uri, 0) != result.evidence {return {}, false}
  proof.resumable, proof.session = true, uri
 } else if previous == .Create {
  if writer.predecessor_evidence(.Create, old.generation, target, container, "", 0) != result.evidence {return {}, false}
 } else {
  if result.acknowledged == 0 || result.evidence != writer.predecessor_evidence(
      .Upload, old.generation, target, container, "", result.acknowledged) {return {}, false}
  proof.resumable = true
  proof.acknowledged = result.acknowledged
  proof.file.length = result.acknowledged
 }
 return proof, true
}
