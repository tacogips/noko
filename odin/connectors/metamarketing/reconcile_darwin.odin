package metamarketing

import "core:mem"
import "core:strings"
import store "../intentstore"
import social "../socialauth"
import effects "../soceffects"
import transport "../transport"
import spec "spec"

// A proof adapter is trusted host code. Its implementation must establish
// the claimed attempt's outcome, not just the resource's current state.
// The user-facing command never receives a Verdict argument.
Verifier :: struct {
    user: rawptr,
    match: proc(rawptr, ^effects.Outcome, ^effects.Response, mem.Allocator) ->
        (effects.Verified_Verdict, effects.Receipt),
}

Reconcile_Request :: struct {
    operation: spec.ID,
    account, grant: string,
    intent: effects.Intent_ID,
    reader_account, reader_grant, version, object: string,
}

@(private)
Reconcile_Call :: struct {
    primary: Call,
    reader: ^social.Binding,
    verifier: Verifier,
}

reconcile :: proc(h: ^Host, request: Reconcile_Request, verifier: Verifier, out: []u8,
                  allocator: mem.Allocator) -> (int, effects.Outcome) {
    if h == nil || h.auth_env == nil || h.key == nil || h.key^ == {} || h.journal == nil ||
       !social.gate_live(h.auth_env.gate) || verifier.match == nil || request.intent == {} ||
       !spec.numeric(request.object) || !spec.api_version(request.version) {return 0, {category = .Denied}}
    row := spec.get(request.operation)
    if row.effect != .Submit && row.effect != .Delete || row.name != request.grant {
        return 0, {category = .Denied}
    }
    name := status_leaf(request.intent)
    coord: Status_Coordinate
    if !store.read(h.dir, cstring(&name[0]), status_bytes(&coord)) ||
       spec.ID(coord.operation) != request.operation || status_tag(h, request.intent, &coord) != coord.tag ||
       coord.target[len(coord.target)-1] != 0 || coord.file[len(coord.file)-1] != 0 {
        return 0, {category = .Denied}
    }
    target, file := string(cstring(&coord.target[0])), string(cstring(&coord.file[0]))
    limits := social.Limits{response_bytes = spec.MAX_PAGE_BYTES, requests = 1, seconds = 120}
    if file != "" {limits.file_bytes = spec.MAX_PLAN_BYTES}
    primary_request, primary_ok := need(request.operation, request.account, request.grant, target,
                                      h.file_root if file != "" else "", limits)
    read_request, read_ok := need(.Graph_Get, request.reader_account, request.reader_grant, request.object, "",
                                 limits)
    if !primary_ok || !read_ok || request.account == request.reader_account {return 0, {category = .Denied}}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, allocator, allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    primary, bound := bind_account(h.auth_env, primary_request, a)
    if bound != .Ok {return 0, {category = .Denied}}
    defer social.binding_destroy(&primary)
    reader, reader_bound := bind_account(h.auth_env, read_request, a)
    if reader_bound != .Ok {return 0, {category = .Denied}}
    defer social.binding_destroy(&reader)
    left, right := social.binding_identity(&primary), social.binding_identity(&reader)
    if left.issuer != right.issuer || left.subject != right.subject || left.client != right.client ||
       !journal_ready(h.journal) {return 0, {category = .Denied}}
    lease, leased := lease_from(h, &reader)
    if leased != .Ok {return 0, {category = .Denied}}
    defer social.lease_destroy(&lease)
    url, err := strings.concatenate({"/", request.version, "/", request.object, "?fields=id,status"}, a)
    if err != nil {return 0, {category = .Unsent}}
    base, _, _ := strings.partition(url, "?")
    access := access_of(&primary, target, file, "")
    state := Reconcile_Call{primary = {host = h, binding = &primary, access = access, file = file,
                                      method = .GET, wire_target = base},
                            reader = &reader, verifier = verifier}
    ctx := call_context(&state.primary)
    ctx.user, ctx.authorize, ctx.live, ctx.anchor, ctx.fault =
        &state, reconcile_authorize, reconcile_live, reconcile_anchor, nil
    ctx.wall_seconds = nil
    wire := effects.Wire{method = .GET, authority = spec.HOST, target = url, correlation = request.object,
                         limits = transport.default_limits(),
                         credential = effects.Credential{spec.HOST, "Authorization", "Bearer ", social.lease_secret(&lease)}}
    wire.limits.body = spec.MAX_PAGE_BYTES
    _, outcome := effects.reconcile(&ctx, access, request.intent, &wire, reconcile_match, out, a)
    return outcome.written, outcome
}

@(private)
reconcile_live :: proc(user: rawptr) -> bool {
    return call_live(&(^Reconcile_Call)(user).primary)
}

@(private)
reconcile_authorize :: proc(user: rawptr, request: effects.Authorization) -> bool {
    c := (^Reconcile_Call)(user)
    if !call_authorize(&c.primary, request) {return false}
    current, st := bind_account(c.primary.host.auth_env, c.reader.need, context.allocator)
    defer social.binding_destroy(&current)
    now := c.primary.host.auth_env.now(c.primary.host.auth_env.clock_ctx)
    return st == .Ok && (current.summary.expires_at == 0 || current.summary.expires_at > now) &&
           social.binding_snapshot(&current) == social.binding_snapshot(c.reader)
}

@(private)
reconcile_anchor :: proc(user: rawptr, at: effects.Anchor_Point, id: effects.Intent_ID,
                         phase: u32, plan, evidence: Digest) -> bool {
    return call_anchor(&(^Reconcile_Call)(user).primary, at, id, phase, plan, evidence)
}

@(private)
reconcile_match :: proc(user: rawptr, original: ^effects.Outcome, response: ^effects.Response,
                        allocator: mem.Allocator) -> (effects.Verified_Verdict, effects.Receipt) {
    c := (^Reconcile_Call)(user)
    if original.intent == {} || original.phase != 1 || original.correlation_len == 0 {
        return .Invalid, {}
    }
    return c.verifier.match(c.verifier.user, original, response, allocator)
}
