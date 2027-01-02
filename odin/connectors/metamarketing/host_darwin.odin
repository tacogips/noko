package metamarketing

import "core:crypto/hmac"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import auth "../auth"
import store "../intentstore"
import social "../socialauth"
import effects "../soceffects"
import transport "../transport"
import reader "reader"
import spec "spec"

// All handles are owned by the caller and borrowed through one synchronous
// invocation. The fixture transport and broker are explicitly scoped.
Host :: struct {
    auth_env: ^social.Env,
    journal: ^Journal,
    dir, files: posix.FD,
    file_root: string,
    key: ^Digest,
    cancel: ^transport.Cancel,
    test: ^transport.Test_Setup,
    effect_fault: proc(rawptr, effects.Fault, u32) -> bool,
    fault_user: rawptr,
}

@(private)
Call :: struct {
    host: ^Host,
    binding: ^social.Binding,
    access: effects.Access,
    method: effects.Method,
    wire_target, file: string,
    wire_digest: Digest,
    active_only: bool,
    pin: Broker_Pin,
    review: ^Plan_Review_Call,
    setup: ^Effect_Setup,
}

@(private)
call_context :: proc(c: ^Call) -> effects.Context {
    h := c.host
    return {
        user = c, dir = h.dir, key = h.key, cancel = h.cancel, deadline = h.auth_env.gate.deadline,
        live = call_live, authorize = call_authorize, anchor = call_anchor, wall_seconds = call_clock,
        test_transport = h.test, fault = call_fault, review_chain = call_review_chain, post_claim = call_post_claim,
    }
}

@(private)
call_live :: proc(user: rawptr) -> bool {
    c := (^Call)(user)
    if transport.cancelled(c.host.cancel) {return false}
    gate := c.host.auth_env.gate
    if c.active_only {return social.gate_active(gate)}
    return social.gate_live(gate)
}

@(private)
call_clock :: proc(user: rawptr) -> i64 {
    c := (^Call)(user)
    return c.host.auth_env.now(c.host.auth_env.clock_ctx)
}

@(private)
call_anchor :: proc(user: rawptr, point: effects.Anchor_Point, id: effects.Intent_ID, phase: u32,
                    plan, evidence: Digest) -> bool {
    c := (^Call)(user)
    return !c.active_only && call_live(user) &&
           (c.pin.inode == 0 || pin_current(c.host.journal, c.pin)) && journal_anchor(c.host.journal, point, id, phase, plan, evidence)
}

@(private)
call_fault :: proc(user: rawptr, at: effects.Fault, ordinal: u32) -> bool {
    c := (^Call)(user)
    h := c.host
    return h.effect_fault == nil || h.effect_fault(h.fault_user, at, ordinal)
}

@(private)
call_authorize :: proc(user: rawptr, request: effects.Authorization) -> bool {
    c := (^Call)(user)
    if request.access != c.access || request.point == .Invalid ||
       (request.file_path != "" && request.file_path != c.file) {return false}
    if c.review != nil {return plan_review_authorize(c, request)}
    if request.http_authority != "" {
        if c.active_only || request.http_authority != spec.HOST || request.method != c.method ||
           request.wire == {} ||
           (c.wire_digest != {} && request.wire != c.wire_digest) {return false}
        target, _, _ := strings.partition(request.http_target, "?")
        if target != c.wire_target || (request.method != .GET && target != request.http_target) {return false}
        if c.setup != nil && c.file != "" {
            identity, stable := effects.file_identity(c.host.files, c.file)
            if !stable || identity != c.setup.effect.input.file.identity || !pin_current(c.host.journal, c.pin) {
                return false
            }
        }
    }
    return binding_current(c.host, c.binding)
}

@(private)
binding_current :: proc(h: ^Host, binding: ^social.Binding, strict := false) -> bool {
    current, status := bind_account(h.auth_env, binding.need, context.allocator)
    defer social.binding_destroy(&current)
    now := h.auth_env.now(h.auth_env.clock_ctx)
    return status == .Ok && now > 0 &&
           (current.summary.expires_at == 0 || current.summary.expires_at > now) &&
           social.binding_snapshot(&current) == social.binding_snapshot(binding) &&
           (!strict || (social.binding_identity(&current) == social.binding_identity(binding) &&
                        current.summary.expires_at == binding.summary.expires_at))
}

@(private)
lease_from :: proc(h: ^Host, binding: ^social.Binding) -> (social.Lease, auth.Status) {
    scoped := h.auth_env^
    scoped.catalog, scoped.scopes_allow = catalog, scopes_allow
    return social.lease(&scoped, binding)
}

@(private)
read_operation :: proc(h: ^Host, command: Command, input: spec.Read, out: []u8,
                        a: mem.Allocator) -> (int, effects.Outcome) {
    path, path_ok := reader.path(command.id, input, a)
    target, target_ok := reader.target(command.id, input, a)
    if !path_ok || !target_ok {return 0, {category = .Invalid}}
    limits := social.Limits{requests = 3, seconds = 120, response_bytes = spec.MAX_PAGE_BYTES}
    if command.id == .Graph_Collect {
        limits.requests, limits.response_bytes = u32(input.bounds.pages)*3, input.bounds.bytes
    }
    request, allowed := need(command.id, command.account, spec.get(command.id).name, path, "", limits)
    if !allowed {return 0, {category = .Denied}}
    binding, bound := bind_account(h.auth_env, request, a)
    if bound != .Ok {return 0, {category = .Denied}}
    defer social.binding_destroy(&binding)
    lease, leased := lease_from(h, &binding)
    if leased != .Ok {return 0, {category = .Denied}}
    defer social.lease_destroy(&lease)
    access := access_of(&binding, path, "", "")
    c := Call{host = h, binding = &binding, access = access, method = .GET, wire_target = target}
    io := call_context(&c)
    credential := effects.Credential{spec.HOST, "Authorization", "Bearer ", social.lease_secret(&lease)}
    return reader.read(&io, access, command.id, input, credential, out, a)
}

@(private)
open_relative :: proc(root: posix.FD, path: string) -> posix.FD {
    if !spec.relative_path(path) || !store.private_directory(root) {return -1}
    rest, dir := path, root
    for {
        part, sep, tail := strings.partition(rest, "/")
        if len(part) > 255 {
            if dir != root {posix.close(dir)}
            return -1
        }
        leaf: [256]u8
        copy(leaf[:], part)
        flags: posix.O_Flags = {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
        if sep != "" {flags += {.DIRECTORY}}
        fd := posix.openat(dir, cstring(&leaf[0]), flags)
        closed := dir == root || posix.close(dir) == .OK
        if fd < 0 {return -1}
        if !closed || (sep != "" && !store.private_directory(fd)) {
            posix.close(fd)
            return -1
        }
        if sep == "" {return fd}
        dir, rest = fd, tail
    }
}

@(private)
checked_plan :: proc(h: ^Host, command: Command, input: spec.Write, pin: ^effects.Checked_File,
                    active_only: bool, a: mem.Allocator, retained: ^social.Binding = nil) -> (Offline_Plan, effects.File_Ref, Digest, bool) {
    request, allowed := need(command.id, command.account, spec.get(command.id).name,
        "", h.file_root, {file_bytes = spec.MAX_PLAN_BYTES, requests = 1, seconds = 120})
    if !allowed || h.file_root == "" || command.input_grant != input.input.path {return {}, {}, {}, false}
    binding, result := bind_account(h.auth_env, request, a)
    if result != .Ok {return {}, {}, {}, false}
    defer social.binding_destroy(&binding)
    access := access_of(&binding, "", input.input.path, "")
    c := Call{host = h, binding = &binding, access = access, file = input.input.path, active_only = active_only}
    ctx := call_context(&c)
    reference, checked := effects.file_preview(&ctx, access, h.files, input.input.path, spec.MAX_PLAN_BYTES, a)
    if checked != .Complete || (input.input.length != 0 && input.input.length != reference.length) ||
       (input.input.sha256 != {} && input.input.sha256 != reference.digest) {return {}, {}, {}, false}
    fd := open_relative(h.files, input.input.path)
    if fd < 0 {return {}, {}, {}, false}
    bytes, error := make([]u8, int(reference.length), a)
    before, after: posix.stat_t
    read := error == nil && store.private_input_stat(fd, &before) &&
            checked_file_identity(&before) == reference.identity && store.read_open(fd, bytes) &&
            store.private_input_stat(fd, &after) && checked_file_identity(&after) == reference.identity
    closed := posix.close(fd) == .OK
    if !read || !closed || sha(string(bytes)) != reference.digest {return {}, {}, {}, false}
    current, still := effects.file_identity(h.files, input.input.path)
    if !still || current != reference.identity {return {}, {}, {}, false}
    plan, valid := decode_offline(string(bytes), a)
    if !valid || !call_authorize(&c, {point = .Read, access = access, file_path = input.input.path}) {return {}, {}, {}, false}
    if pin != nil && effects.file_pin(&ctx, access, h.files, reference, spec.MAX_PLAN_BYTES, pin, a) != .Complete {
        return {}, {}, {}, false
    }
    if retained != nil {
        retained^ = binding
        binding = {}
    }
    return plan, reference, access.generation, true
}

@(private)
Status_Coordinate :: struct {
    operation: u16le,
    target: [1025]u8,
    file: [4097]u8,
    tag: Digest,
}

@(private)
status_leaf :: proc(id: effects.Intent_ID) -> (name: [45]u8) {
    id := id
    copy(name[:], "meta-status-")
    hex(id[:], name[12:44])
    return name
}

@(private)
status_bytes :: proc(s: ^Status_Coordinate) -> []u8 {
    return (cast([^]u8)s)[:size_of(Status_Coordinate)]
}

@(private)
status_tag :: proc(h: ^Host, id: effects.Intent_ID, s: ^Status_Coordinate) -> Digest {
    id := id
    mac: hmac.Context
    hmac.init(&mac, .SHA256, h.key[:])
    hmac.update(&mac, transmute([]u8)string("noko.meta.status.v1"))
    hmac.update(&mac, id[:])
    hmac.update(&mac, status_bytes(s)[:offset_of(Status_Coordinate, tag)])
    result: Digest
    hmac.final(&mac, result[:])
    return result
}

@(private)
save_status :: proc(h: ^Host, id: effects.Intent_ID, op: spec.ID, target, file: string) -> bool {
    coord: Status_Coordinate
    if target == "" || len(target) >= len(coord.target) || len(file) >= len(coord.file) {return false}
    coord.operation = u16le(op)
    copy(coord.target[:], target)
    copy(coord.file[:], file)
    coord.tag = status_tag(h, id, &coord)
    name := status_leaf(id)
    return store.create_once(h.dir, cstring(&name[0]), status_bytes(&coord)) == .Durable
}

@(private)
load_status_coordinate :: proc(h: ^Host, id: effects.Intent_ID, op: spec.ID, coord: ^Status_Coordinate) -> bool {
    name := status_leaf(id)
    return store.read(h.dir, cstring(&name[0]), status_bytes(coord)) &&
           spec.ID(coord.operation) == op && status_tag(h, id, coord) == coord.tag &&
           coord.target[len(coord.target)-1] == 0 && coord.file[len(coord.file)-1] == 0
}

@(private)
read_status :: proc(h: ^Host, command: Command, out: []u8, a: mem.Allocator) -> (int, effects.Outcome) {
    id: effects.Intent_ID
    if !unhex(command.status, id[:]) || id == {} {return 0, {category = .Invalid}}
    coord: Status_Coordinate
    if !load_status_coordinate(h, id, command.id, &coord) {return 0, {category = .Denied}}
    target, file := string(cstring(&coord.target[0])), string(cstring(&coord.file[0]))
    limits := social.Limits{response_bytes = spec.MAX_PAGE_BYTES, requests = 1, seconds = 120}
    if file != "" {limits.file_bytes = spec.MAX_PLAN_BYTES}
    request, allowed := need(command.id, command.account, spec.get(command.id).name, target,
                            h.file_root if file != "" else "", limits)
    if !allowed {return 0, {category = .Denied}}
    binding, bound := bind_account(h.auth_env, request, a)
    if bound != .Ok {return 0, {category = .Denied}}
    defer social.binding_destroy(&binding)
    access := access_of(&binding, target, file, "")
    c := Call{host = h, binding = &binding, access = access, file = file}
    ctx := call_context(&c)
    if !call_live(&c) || !journal_ready(h.journal) {return 0, {category = .Unknown, intent = id}}
    _, outcome := effects.status(&ctx, access, id, out, a)
    return outcome.written, outcome
}

// Handles one admitted command. In an independent fixture all authorities
// are scoped to Host. No fixture selector is accepted by parse.
run :: proc(h: ^Host, command: Command, preview, launch: Digest, out: []u8,
            allocator: mem.Allocator) -> (int, effects.Outcome) {
    if h == nil || h.auth_env == nil || h.auth_env.now == nil ||
       !social.gate_live(h.auth_env.gate) || len(out) == 0 {return 0, {category = .Denied}}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, allocator, allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    if command.mode == .Read {
        input, typed := command.operands.(spec.Read)
        if !typed {return 0, {category = .Invalid}}
        return read_operation(h, command, input, out, a)
    }
    if h.key == nil || h.key^ == {} || h.journal == nil || !store.private_directory(h.dir) {
        return 0, {category = .Denied}
    }
    if command.mode == .Status {return read_status(h, command, out, a)}
    return run_effect(h, command, preview, launch, out, a)
}

@(private)
run_effect :: proc(h: ^Host, command: Command, preview, launch: Digest, out: []u8,
                   a: mem.Allocator) -> (int, effects.Outcome) {
    if command.mode != .Preview && command.mode != .Apply {return 0, {category = .Invalid}}
    pinned: effects.Checked_File
    setup: Effect_Setup
    file_pin := &pinned if command.mode == .Apply else nil
    state := effect_setup(h, command, preview, false, false, &setup, file_pin, a)
    defer social.binding_destroy(&setup.binding)
    n := 0
    outcome := effects.Outcome{category = state}
    if state == .Complete {
        if command.mode == .Preview {
            approval, category := issue(&setup.ctx, &setup.effect)
            outcome = {category = category}
            if category == .Complete {
                linked := command.id != .Plan_Apply ||
                    save_plan_link(h, approval.id, &setup.effect, command.account, setup.decoded, setup.call.pin)
                if linked && save_status(h, approval.id, command.id, setup.effect.input.path, setup.call.file) {
                    n, _ = render_preview(out, &setup.effect, approval)
                } else {outcome.category = .Unsent}
                if n == 0 && outcome.category == .Complete {outcome.category = .Unsent}
            }
        } else {
            approval, ok := approval_from(h.dir, command.apply, command.confirm)
            if !ok || (command.id == .Plan_Apply &&
                !matches_plan_link(h, approval.id, &setup.effect, command.account, setup.decoded, setup.call.pin)) {
                outcome.category = .Denied
            } else if launch != {} && !remember_launch(h.dir, approval.id, launch) {
                outcome.category = .Denied
            } else {
                lease, leased := lease_from(h, &setup.binding)
                if leased == .Ok {
                    setup.effect.wire.credential = effects.Credential{spec.HOST, "Authorization", "Bearer ", social.lease_secret(&lease)}
                    _, outcome = effects.execute(&setup.ctx, &setup.effect.plan, approval, launch, out, a)
                    n = outcome.written
                    social.lease_destroy(&lease)
                } else {outcome.category = .Denied}
            }
        }
    }
    if !effects.file_close(&pinned) {return 0, {category = .Unknown, intent = outcome.intent}}
    return n, outcome
}

@(private)
Effect_Setup :: struct {
    binding: social.Binding,
    call: Call,
    ctx: effects.Context,
    effect: Effect,
    decoded: Offline_Plan,
}

@(private)
effect_setup :: proc(h: ^Host, command: Command, preview: Digest, binding_only, identity_only: bool,
                     s: ^Effect_Setup, pinned: ^effects.Checked_File, a: mem.Allocator) -> effects.Category {
    now := h.auth_env.now(h.auth_env.clock_ctx)
    decoded: Offline_Plan
    file: effects.File_Ref
    file_generation: Digest
    if value, write := command.operands.(spec.Write); write && command.id == .Plan_Apply {
        valid: bool
        decoded, file, file_generation, valid = checked_plan(h, command, value, pinned, binding_only, a)
        if !valid {return .Denied}
    }
    if identity_only && file.path != "" {
        if decoded.created_at > u64(max(i64)) {return .Denied}
        now = i64(decoded.created_at)
    }
    input, valid := project(command.id, command.operands, decoded, now, a)
    if !valid {return .Denied}
    if command.mode == .Apply && input.confirmation != command.confirmation {return .Denied}
    input.file = file
    if !binding_only && command.mode == .Apply && !journal_ready(h.journal) {return .Denied}
    limits := social.Limits{request_bytes = u64(len(input.body)), response_bytes = spec.MAX_PAGE_BYTES,
                            file_bytes = spec.MAX_PLAN_BYTES if file.path != "" else 0, requests = 1, seconds = 120}
    request, allowed := need(command.id, command.account, spec.get(command.id).name, input.path,
                            h.file_root if file.path != "" else "", limits)
    if !allowed {return .Denied}
    bound: auth.Status
    s.binding, bound = bind_account(h.auth_env, request, a)
    if bound != .Ok {return .Denied}
    access := access_of(&s.binding, input.path, file.path, input.confirmation.status)
    if file.path != "" && access.generation != file_generation {return .Denied}
    pin, pinned_broker := broker_pin(h.journal)
    if !pinned_broker {return .Denied}
    access.rights = broker_rights(access, pin)
    previous: effects.Intent_ID
    if command.previous != "" && (!unhex(command.previous, previous[:]) || previous == {}) {return .Invalid}
    if !prepare(&s.effect, input, access, preview, previous, nil, pinned, a) {return .Invalid}
    s.call = {host = h, binding = &s.binding, access = access, file = file.path,
              method = input.method, wire_target = s.effect.wire.target,
              wire_digest = s.effect.phase[0].wire, active_only = binding_only, pin = pin, setup = s}
    s.decoded = decoded
    s.ctx = call_context(&s.call)
    return .Complete
}

bind_approval :: proc(h: ^Host, command: Command, preview, launch: Digest, fresh: bool,
                      allocator: mem.Allocator) -> (Digest, bool) {
    if h == nil || h.auth_env == nil || h.auth_env.now == nil || !social.gate_active(h.auth_env.gate) ||
       h.key == nil || h.key^ == {} || preview == {} || command.mode != .Apply {return {}, false}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, allocator, allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    state: Effect_Setup
    status := effect_setup(h, command, preview, true, !fresh, &state, nil, a)
    defer social.binding_destroy(&state.binding)
    if status != .Complete {return {}, false}
    approval, ok := approval_from(h.dir, command.apply, command.confirm)
    if !ok || (fresh && command.id == .Plan_Apply &&
       !matches_plan_link(h, approval.id, &state.effect, command.account, state.decoded, state.call.pin)) {return {}, false}
    commitment, checked := effects.check_approval(&state.ctx, &state.effect.plan, approval, {}, true)
    if checked && command.id == .Plan_Apply && !fresh {
        // Live binding can precede consumption. It must still enforce the
        // historical file age for an unused approval.
        value, _ := command.operands.(spec.Write)
        decoded, _, _, loaded := checked_plan(h, command, value, nil, true, a)
        checked = loaded && apply_offline(decoded, value.target_account, h.auth_env.now(h.auth_env.clock_ctx), a)
    }
    if !checked && !fresh {
        pinned_launch, seen := read_launch(h.dir, approval.id)
        if !seen || (launch != {} && launch != pinned_launch) {return {}, false}
        commitment, checked = effects.check_approval(&state.ctx, &state.effect.plan, approval, pinned_launch, false)
    }
    if !checked {return {}, false}
    return seal("noko.meta.saved.approval.v1", string(commitment[:]), command.apply, command.confirm), true
}

@(private)
launch_leaf :: proc(id: effects.Intent_ID) -> (name: [45]u8) {
    id := id
    copy(name[:], "meta-launch-")
    hex(id[:], name[12:44])
    return name
}

@(private)
remember_launch :: proc(dir: posix.FD, id: effects.Intent_ID, launch: Digest) -> bool {
    launch := launch
    name := launch_leaf(id)
    result := store.create_once(dir, cstring(&name[0]), launch[:])
    if result == .Durable {return true}
    pinned, known := read_launch(dir, id)
    return result == .Exists && known && pinned == launch
}

@(private)
read_launch :: proc(dir: posix.FD, id: effects.Intent_ID) -> (Digest, bool) {
    name := launch_leaf(id)
    result: Digest
    if !store.read(dir, cstring(&name[0]), result[:]) || result == {} {return {}, false}
    return result, true
}

// Revalidates the exact current read policy without leasing or starting I/O.
bind_read :: proc(h: ^Host, command: Command, preview: Digest, allocator: mem.Allocator) -> (Digest, bool) {
    if h == nil || h.auth_env == nil || preview == {} || command.mode != .Read ||
       !social.gate_active(h.auth_env.gate) {return {}, false}
    input, typed := command.operands.(spec.Read)
    if !typed || spec.validate(command.id, input) != .Valid {return {}, false}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, allocator, allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    path, valid := reader.path(command.id, input, a)
    if !valid {return {}, false}
    limits := social.Limits{requests = 3, seconds = 120, response_bytes = spec.MAX_PAGE_BYTES}
    if command.id == .Graph_Collect {
        limits.requests, limits.response_bytes = u32(input.bounds.pages)*3, input.bounds.bytes
    }
    request, allowed := need(command.id, command.account, spec.get(command.id).name, path, "", limits)
    if !allowed {return {}, false}
    binding, status := bind_account(h.auth_env, request, a)
    if status != .Ok {return {}, false}
    defer social.binding_destroy(&binding)
    access := access_of(&binding, path, "", "")
    bounds := [3]u64le{u64le(input.bounds.pages), u64le(input.bounds.items), u64le(input.bounds.bytes)}
    preview := preview
    return seal("noko.meta.saved.read.v1", string(preview[:]), command.account,
                request.right.name, path, input.api_version, input.selection.query,
                string((cast([^]u8)&bounds)[:size_of(bounds)]),
                string(access.owner[:]), string(access.rights[:]), string(access.generation[:])), true
}
