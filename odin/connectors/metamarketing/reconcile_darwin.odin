package metamarketing

import "core:mem"
import "core:strings"
import auth "../auth"
import broker "broker"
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
    if request.operation == .Plan_Apply || (row.effect != .Submit && row.effect != .Delete) || row.name != request.grant {
        return 0, {category = .Denied}
    }
    coord: Status_Coordinate
    if !load_status_coordinate(h, request.intent, request.operation, &coord) {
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
    ctx.wall_seconds, ctx.review_chain, ctx.post_claim = nil, nil, nil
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

// The returned lookup borrows an open host for a single synchronous review.
// It can only issue the decision RPC through the host's pinned broker client.
broker_proof_source :: proc(h: ^Host) -> effects.Proof_Source {
    if h == nil {return {}}
    return {user = h, lookup = broker_plan_lookup}
}

@(private)
broker_plan_lookup :: proc(user: rawptr, attempt: effects.Attempt) -> effects.Decision {
    h := (^Host)(user)
    if h == nil || h.auth_env == nil || !social.gate_live(h.auth_env.gate) {return {}}
    pin, valid := broker_pin(h.journal)
    if !valid {return {}}
    result := broker.lookup_decision(pinned_client(pin), attempt)
    if !social.gate_live(h.auth_env.gate) || !pin_current(h.journal, pin) {return {}}
    return result
}

@(private)
Plan_Review_Call :: struct {
    call: Call,
    file_binding, apply_binding, review_binding, reader_binding: social.Binding,
    request: Plan_Review,
    coord: Status_Coordinate,
    ref: effects.File_Ref,
    pinned: effects.Checked_File,
    decoded: Offline_Plan,
    input: Effect_Input,
    a: mem.Allocator,
    source: effects.Proof_Source,
    associated: bool,
    commitment, wire, link_digest: Digest,
    original: effects.Access,
}

review_plan :: proc(h: ^Host, request: Plan_Review, source: effects.Proof_Source, out: []u8,
                    allocator: mem.Allocator) -> (int, effects.Review_Outcome) {
    if !valid_plan_review(request) {return 0, {out = {category = .Invalid}}}
    denied := effects.Review_Outcome{out = {category = .Denied}}
    if h == nil || h.auth_env == nil || h.auth_env.now == nil || h.key == nil || h.key^ == {} ||
       source.lookup == nil || !social.gate_live(h.auth_env.gate) ||
       !store.private_directory(h.dir) || !store.private_directory(h.files) {return 0, denied}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, allocator, allocator)
    defer mem.dynamic_arena_destroy(&arena)
    state := Plan_Review_Call{request = request, source = source, a = mem.dynamic_arena_allocator(&arena)}
    defer {
        social.binding_destroy(&state.file_binding)
        social.binding_destroy(&state.apply_binding)
        social.binding_destroy(&state.review_binding)
        social.binding_destroy(&state.reader_binding)
    }
    admitted := setup_plan_review(h, &state)
    if !admitted {
        if !effects.file_close(&state.pinned) {return 0, {out = {category = .Unsent}}}
        return 0, denied
    }
    ctx := call_context(&state.call)
    ctx.test_transport, ctx.post_claim, ctx.fault = nil, nil, nil
    scratch: [256]u8
    _, result := effects.review(&ctx, state.call.access, request.intent,
                                {user = &state, bind = bind_plan_review, lookup = lookup_plan_review}, scratch[:])
    if !effects.file_close(&state.pinned) {
        return 0, {out = {category = .Unknown, intent = request.intent, phase = result.out.phase}}
    }
    if result.out.written > len(out) ||
       (result.out.written == 0 && result.out.category != .Invalid && result.out.category != .Denied) {
        return 0, {out = {category = .Unsent}}
    }
    return copy(out, scratch[:result.out.written]), result
}

@(private)
setup_plan_review :: proc(h: ^Host, state: ^Plan_Review_Call) -> bool {
    request := state.request
    pin, pinned := broker_pin(h.journal)
    if !pinned {return false}
    input := spec.Write{target_account = request.target_account, api_version = request.api_version,
                        input = {path = request.input}}
    view := Command{id = .Plan_Apply, account = request.account, input_grant = request.read_grant,
                    operands = input}
    decoded, ref, _, checked := checked_plan(h, view, input, &state.pinned, false, state.a, &state.file_binding)
    now := h.auth_env.now(h.auth_env.clock_ctx)
    if !checked || now <= 0 || decoded.created_at > u64(now) {return false}
    projected, valid := project(.Plan_Apply, view.operands, decoded, i64(decoded.created_at), state.a)
    if !valid {return false}
    projected.file = ref
    limits := social.Limits{requests = 1, seconds = 120, response_bytes = spec.MAX_PAGE_BYTES}
    if !bind_review_need(h, .Graph_Get, request.reader_account, request.reader_grant, projected.path, "",
                         limits, &state.reader_binding, state.a) {return false}
    limits.file_bytes = spec.MAX_PLAN_BYTES
    if !bind_review_need(h, .Plan_Reconcile, request.account, request.grant, projected.path, h.file_root,
                         limits, &state.review_binding, state.a) {return false}
    limits.request_bytes = u64(len(projected.body))
    if !bind_review_need(h, .Plan_Apply, request.account, "plan.apply", projected.path, h.file_root,
                         limits, &state.apply_binding, state.a) {return false}
    writer, reader := social.binding_identity(&state.apply_binding), social.binding_identity(&state.reader_binding)
    if social.binding_snapshot(&state.file_binding) != social.binding_snapshot(&state.apply_binding) ||
       social.binding_snapshot(&state.review_binding) != social.binding_snapshot(&state.apply_binding) ||
       writer.issuer != reader.issuer || writer.subject != reader.subject || writer.client != reader.client ||
       !load_status_coordinate(h, request.intent, .Plan_Apply, &state.coord) ||
       string(cstring(&state.coord.target[0])) != projected.path ||
       string(cstring(&state.coord.file[0])) != request.input {return false}
    access := access_of(&state.apply_binding, projected.path, request.input, projected.confirmation.status)
    access.rights = broker_rights(access, pin)
    state.call = {host = h, access = access, file = request.input, pin = pin, review = state}
    state.input, state.decoded, state.ref = projected, decoded, ref
    return true
}

@(private)
bind_review_need :: proc(h: ^Host, op: spec.ID, alias, grant, target, root: string, limits: social.Limits,
                         out: ^social.Binding, a: mem.Allocator) -> bool {
    selected, valid := need(op, alias, grant, target, root, limits)
    if !valid {return false}
    status: auth.Status
    out^, status = bind_account(h.auth_env, selected, a)
    return status == .Ok
}

@(private)
plan_review_authorize :: proc(c: ^Call, request: effects.Authorization) -> bool {
    state := c.review
    if (request.point != .Reconcile && (request.point != .Publish || request.purpose != .Reconcile)) ||
       request.intent != state.request.intent || request.http_authority != "" || request.http_target != "" ||
       request.method != .GET || !call_live(c) || !pin_current(c.host.journal, c.pin) {return false}
    if !binding_current(c.host, &state.file_binding, true) ||
       !binding_current(c.host, &state.apply_binding, true) ||
       !binding_current(c.host, &state.review_binding, true) ||
       !binding_current(c.host, &state.reader_binding, true) {return false}
    current, stable := effects.file_identity(c.host.files, state.request.input)
    coord: Status_Coordinate
    if !stable || current != state.ref.identity ||
       !load_status_coordinate(c.host, request.intent, .Plan_Apply, &coord) || coord != state.coord {return false}
    // A disagreement with the authenticated claim wire is an integrity failure.
    // The chain callback will leave the attempt Unknown without lookup.
    if state.associated {
        if !plan_link_current(state) {return false}
        if request.phase == 1 && request.wire != state.wire {state.associated = false}
    }
    return call_live(c)
}

// The authenticated original access is supplied by shared effects while it
// owns the submission lock. The current access only authorizes inspection.
@(private)
bind_plan_review :: proc(user: rawptr, original: effects.Access, intent: effects.Intent_ID,
                         commitment: Digest, previous: effects.Intent_ID) -> bool {
    s := (^Plan_Review_Call)(user)
    if intent != s.request.intent || original.owner != s.call.access.owner ||
       original.rights != s.call.access.rights {return false}
    bytes: [PLAN_LINK_LIMIT]u8
    n, state := read_plan_link(s.call.host, intent, bytes[:])
    if state == .Invalid || (state == .Missing && !no_attempt_export(s.call.host.dir, intent)) {return true}
    preview: Digest
    if state == .Valid {copy(preview[:], bytes[LINK_PREVIEW_AT:LINK_PREVIEW_AT+len(preview)])}
    rebuilt: Effect
    if !prepare(&rebuilt, s.input, original, preview, previous, nil, nil, s.a) {return true}
    digest, valid := effects.plan_digest(&rebuilt.plan)
    if !valid || digest != commitment {return true}
    if state == .Valid {
        expected: [PLAN_LINK_LIMIT]u8
        m, encoded := plan_link_bytes(expected[:], s.call.host.key, intent, &rebuilt,
                                      s.request.account, s.decoded, s.call.pin)
        if !encoded || string(bytes[:n]) != string(expected[:m]) {return true}
        s.link_digest = sha(string(bytes[:n]))
    }
    s.associated, s.original, s.commitment, s.wire = true, original, commitment, rebuilt.phase[0].wire
    return true
}

@(private)
plan_link_current :: proc(s: ^Plan_Review_Call) -> bool {
    bytes: [PLAN_LINK_LIMIT]u8
    n, state := read_plan_link(s.call.host, s.request.intent, bytes[:])
    if s.link_digest == {} {return state == .Missing && no_attempt_export(s.call.host.dir, s.request.intent)}
    return state == .Valid && sha(string(bytes[:n])) == s.link_digest
}

@(private)
lookup_plan_review :: proc(user: rawptr, attempt: effects.Attempt) -> effects.Decision {
    s := (^Plan_Review_Call)(user)
    if !s.associated || attempt.family != s.original.family || attempt.operation != s.original.operation ||
       attempt.owner != s.original.owner || attempt.generation != s.original.generation ||
       attempt.intent != s.request.intent || attempt.ordinal != 1 ||
       attempt.plan != s.commitment || attempt.wire != s.wire {return {}}
    return s.source.lookup(s.source.user, attempt)
}
