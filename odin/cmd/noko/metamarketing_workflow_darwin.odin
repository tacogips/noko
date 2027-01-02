package main

import "core:mem"
import "core:time"
import meta "../../connectors/metamarketing"
import spec "../../connectors/metamarketing/spec"
import effects "../../connectors/soceffects"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
metamarketing_preview_seal :: proc(coord: rh.Native_Connector_Preview) -> (meta.Digest, bool) {
    if coord.snapshot.authority == {} || coord.snapshot.sequence <= 0 || coord.source == {} ||
       coord.instance == {} || !rh.catalog_id_valid(coord.snapshot.id) ||
       !rh.catalog_id_valid(coord.step) {return {}, false}
    coord := coord
    sequence := i64le(coord.snapshot.sequence)
    return meta.seal("noko.meta.saved.preview.v1", rh.NATIVE_CATALOG_OWNER, coord.snapshot.id, coord.step,
                     string(coord.snapshot.authority[:]), string(coord.source[:]), string(coord.instance[:]),
                     string((cast([^]u8)&sequence)[:8])), true
}

@(private)
metamarketing_saved_command :: proc(view: fp.Meta_Marketing_View, grant: ^rh.Meta_Marketing_Grant,
                                   preview: bool) -> (meta.Command, bool) {
    if !rh.metamarketing_workflow_rights(view, grant, preview) {return {}, false}
    command := meta.Command{id = view.operation, account = view.account, operands = view.operands}
    command.input_grant = grant.rights.read.paths[0]
    switch spec.get(view.operation).effect {
    case .Read:
        command.mode = .Read
    case .Submit, .Delete:
        if preview {
            command.mode = .Preview
        } else {
            command.mode = .Apply
            approval := grant.approval
            command.apply, command.confirm = approval.apply, approval.confirm
            assertions := approval.assertions
            command.confirmation = {assertions.id, assertions.path, assertions.account, assertions.status}
        }
    case .Invalid, .Local_Write, .Reconcile:
        return {}, false
    }
    return command, true
}

@(private)
metamarketing_snapshot :: proc(command: meta.Command) -> int {
    command := command
    return with_service_step(command.snapshot, command.step, &command, metamarketing_visit)
}

@(private)
metamarketing_visit :: proc(user: rawptr, preview: rh.Native_Connector_Preview,
                           op: fp.Native_Op, view: fp.Native_View) -> int {
    command := (^meta.Command)(user)
    selected, typed := view.(fp.Meta_Marketing_View)
    if op != .Meta_Marketing || !typed || selected.operation != command.id ||
       selected.account != command.account {return 3}
    grant := rh.Meta_Marketing_Grant{operation = command.id, account = command.account}
    if command.input_grant != "" {
        grant.rights.read.count = 1
        grant.rights.read.paths[0] = command.input_grant
    }
    return metamarketing_workflow_preview(selected, &grant, preview)
}

@(private)
metamarketing_workflow_preview :: proc(view: fp.Meta_Marketing_View, grant: ^rh.Meta_Marketing_Grant,
                                       preview: rh.Native_Connector_Preview) -> int {
    command, valid := metamarketing_saved_command(view, grant, true)
    seal, sealed := metamarketing_preview_seal(preview)
    if !valid || !sealed || command.mode != .Preview {return 3}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    local: Meta_Marketing_Local
    opened := metamarketing_local_open(&local, true, command.id == .Plan_Apply, true, a)
    out: [8192]u8
    n := 0
    result := effects.Outcome{category = .Denied}
    if opened {n, result = meta.run(&local.host, command, seal, {}, out[:], a)}
    if !metamarketing_close(&local) {return 1}
    if n > 0 && help_write(string(out[:n])) != 0 {return 1}
    return metamarketing_exit(result.category)
}

@(private)
metamarketing_workflow_bind :: proc(view: fp.Meta_Marketing_View, grant: ^rh.Meta_Marketing_Grant,
                                    preview: rh.Native_Connector_Preview, fresh: bool) -> (meta.Digest, bool) {
    command, valid := metamarketing_saved_command(view, grant, false)
    pinned, pin_ok := metamarketing_preview_seal(preview)
    if !valid || !pin_ok {return {}, false}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    local: Meta_Marketing_Local
    opened := metamarketing_local_open(&local, true, command.id == .Plan_Apply, command.mode == .Apply, a)
    digest: meta.Digest
    bound := false
    if opened {
        if command.mode == .Read {
            digest, bound = meta.bind_read(&local.host, command, pinned, a)
        } else {
            digest, bound = meta.bind_approval(&local.host, command, pinned, {}, fresh, a)
        }
    }
    closed := metamarketing_close(&local)
    return digest, bound && closed
}

@(private)
metamarketing_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8,
                                   allocator: mem.Allocator) -> (int, rh.Native_Result) {
    if !rh.native_service_dispatch_valid(dispatch) || dispatch.op != .Meta_Marketing || len(out) == 0 {
        return 0, .Refused
    }
    view, typed := dispatch.view.(fp.Meta_Marketing_View)
    grant, granted := dispatch.grant.service.(rh.Meta_Marketing_Grant)
    if !typed || !granted {return 0, .Refused}
    command, valid := metamarketing_saved_command(view, &grant, false)
    pinned, pin_ok := metamarketing_preview_seal(dispatch.connector.preview)
    if !valid || !pin_ok {return 0, .Refused}
    if !dispatch.active(dispatch.live_ctx) {return 0, .Stopped}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, allocator, allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    local: Meta_Marketing_Local
    opened := metamarketing_local_open(&local, true, command.id == .Plan_Apply, command.mode == .Apply, a)
    n := 0
    result := effects.Outcome{category = .Denied}
    if opened {
        gate := &local.account.gate
        gate.ctx, gate.live, gate.active = dispatch.live_ctx, dispatch.live, dispatch.active
        if time.tick_diff(dispatch.deadline, gate.deadline) > 0 {gate.deadline = dispatch.deadline}
        launch := metamarketing_launch_seal(dispatch.connector, pinned) if command.mode == .Apply else meta.Digest{}
        n, result = meta.run(&local.host, command, pinned, launch, out, a)
    }
    if !metamarketing_close(&local) {return 0, .Lost}
    switch result.category {
    case .Complete:
        if n > 0 && (result.durable || command.mode == .Read) {return n, .Ok}
        return 0, .Lost
    case .Invalid, .Denied: return 0, .Refused
    case .Unsent: return 0, .Stopped
    case .Rejected: return 0, .Failed
    case .Unknown, .Pending, .Partial: return 0, .Lost
    }
    return 0, .Lost
}

@(private)
metamarketing_launch_seal :: proc(dispatch: rh.Native_Connector_Dispatch, preview: meta.Digest) -> meta.Digest {
    dispatch, preview := dispatch, preview
    ticket := dispatch.ticket
    coords := [7]u64le{u64le(dispatch.device), u64le(dispatch.inode), u64le(ticket.run_id),
                        u64le(ticket.serial), u64le(ticket.step), u64le(ticket.wave), u64le(ticket.item)}
    return meta.seal("noko.meta.saved.launch.v1", string(preview[:]), string(dispatch.policy[:]),
                     string((cast([^]u8)&coords)[:size_of(coords)]))
}
