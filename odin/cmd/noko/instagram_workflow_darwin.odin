package main

import "core:crypto/hash"
import "core:mem"
import fp "../../flowplan"
import rh "../../runhost"
import ig "../../connectors/instagram"
import spec "../../connectors/instagram/spec"
import host "../../connectors/instagram/host"

@(private)
instagram_preview_digest :: proc(p: rh.Native_Connector_Preview) -> ([32]u8, bool) {
 if !rh.catalog_coord_valid(p.snapshot) || p.source == {} || p.instance == {} || !rh.catalog_id_valid(p.step) {
  return {}, false
 }
 p := p
 h: hash.Context
 hash.init(&h, .SHA256)
 ig.frame_text(&h, "noko.instagram.snapshot.v1")
 ig.frame(&h, p.snapshot.authority[:])
 ig.frame_text(&h, p.snapshot.id)
 sequence := i64le(p.snapshot.sequence)
 ig.frame(&h, ([^]u8)(&sequence)[:size_of(sequence)])
 ig.frame(&h, p.source[:])
 ig.frame(&h, p.instance[:])
 ig.frame_text(&h, rh.NATIVE_CATALOG_OWNER)
 ig.frame_text(&h, p.step)
 return ig.finish(&h), true
}

@(private)
instagram_saved_command :: proc(view: fp.Instagram_View, grant: ^rh.Instagram_Grant,
                                preview: bool) -> (spec.Command, bool) {
 if !rh.instagram_workflow_rights(view, grant, preview) {return {}, false}
 id, login, _, _ := spec.parts(view.operands)
 command := spec.Command{
  operation = id, login = login, operands = view.operands, account = grant.account,
  read_grant = grant.rights.read.paths[0], body_grant = grant.rights.body.paths[0],
  related_account = grant.rights.related[0].account,
  reader_account = grant.rights.reader_account, reader_grant = grant.rights.reader_grant,
  intent = grant.approval.apply, confirm = grant.approval.confirm, yes = grant.approval.assertions.yes,
 }
 switch spec.get(id).effect {
 case .Read: command.mode = .Read
 case .Verify: command.mode = .Verify
 case .Mutation: command.mode = .Preview if preview else .Apply
 case .Invalid: return {}, false
 }
 return command, true
}

@(private)
instagram_snapshot_preview :: proc(command: ^spec.Command) -> int {
 return with_service_step(command.snapshot, command.step, command, instagram_snapshot_visit)
}

@(private)
instagram_snapshot_visit :: proc(user: rawptr, coordinate: rh.Native_Connector_Preview,
                                 op: fp.Native_Op, value: fp.Native_View) -> int {
 command := (^spec.Command)(user)
 view, typed := value.(fp.Instagram_View)
 if !typed || op != .Instagram || command.operation != view.operation || command.account != view.account {return 2}
 grant := rh.Instagram_Grant{operation = view.operation, account = view.account}
 if command.read_grant != "" {grant.rights.read.count = 1; grant.rights.read.paths[0] = command.read_grant}
 if command.body_grant != "" {grant.rights.body.count = 1; grant.rights.body.paths[0] = command.body_grant}
 if command.related_account != "" {
  grant.rights.related_count = 1
  grant.rights.related[0] = {spec.get(command.operation).name, command.related_account}
 }
 grant.rights.reader_account, grant.rights.reader_grant = command.reader_account, command.reader_grant
 return instagram_workflow_preview(view, &grant, coordinate)
}

@(private)
instagram_workflow_preview :: proc(view: fp.Instagram_View, grant: ^rh.Instagram_Grant,
                                   preview: rh.Native_Connector_Preview) -> int {
 command, admitted := instagram_saved_command(view, grant, true)
 coordinate, pinned := instagram_preview_digest(preview)
 if !admitted || !pinned || command.mode != .Preview {return 2}
 return instagram_execute_cli(command, coordinate)
}

@(private)
instagram_workflow_bind :: proc(view: fp.Instagram_View, grant: ^rh.Instagram_Grant,
                                preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
 command, admitted := instagram_saved_command(view, grant, false)
 coordinate, pinned := instagram_preview_digest(preview)
 if !admitted || !pinned {return {}, false}
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena)
 defer mem.dynamic_arena_destroy(&arena)
 allocator := mem.dynamic_arena_allocator(&arena)
 env: host.Environment
 if !instagram_open(&env, nil, true, allocator) {return {}, false}
 commitment, bound := host.bind_physical(&env, command, coordinate, fresh, allocator)
 closed := instagram_close_host(&env)
 if !bound || !closed {return {}, false}
 return commitment, true
}

@(private)
instagram_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
 if !rh.native_service_dispatch_valid(dispatch) || dispatch.op != .Instagram || dispatch.grant == nil {
  return 0, .Refused
 }
 view, typed := dispatch.view.(fp.Instagram_View)
 grant, granted := dispatch.grant.service.(rh.Instagram_Grant)
 if !typed || !granted {return 0, .Refused}
 command, admitted := instagram_saved_command(view, &grant, false)
 coordinate, pinned := instagram_preview_digest(dispatch.connector.preview)
 if !admitted || !pinned || dispatch.live == nil || !dispatch.live(dispatch.live_ctx) ||
    dispatch.active == nil || !dispatch.active(dispatch.live_ctx) || dispatch.service_binding == {} {return 0, .Refused}
 // Binding uses the active gate without recursively invoking host liveness.
 binding_env: host.Environment
 if !instagram_open(&binding_env, dispatch, true, allocator) {return 0, .Refused}
 binding, same := host.bind_physical(&binding_env, command, coordinate, true, allocator)
 binding_closed := instagram_close_host(&binding_env)
 if !same || !binding_closed || binding != dispatch.service_binding {return 0, .Refused}
 launch: [32]u8
 if command.mode == .Apply {
  sealed: bool
  launch, sealed = rh.native_social_launch_commitment(dispatch)
  if !sealed {return 0, .Refused}
 }
 env: host.Environment
 if !instagram_open(&env, dispatch, false, allocator) {return 0, .Refused}
 reply := host.execute(&env, command, coordinate, launch, out, allocator)
 if !instagram_close_host(&env) {return 0, .Lost}
 if reply.code == 0 && reply.outcome.category == .Complete &&
    (command.mode != .Apply || reply.outcome.durable) {return reply.written, .Ok}
 if reply.outcome.category == .Unknown || reply.outcome.category == .Partial ||
    reply.outcome.category == .Pending || reply.outcome.durable {return 0, .Lost}
 if !dispatch.active(dispatch.live_ctx) {return 0, .Stopped}
 return 0, .Failed
}
