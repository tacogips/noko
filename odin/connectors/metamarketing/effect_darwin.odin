package metamarketing

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import store "../intentstore"
import effects "../soceffects"
import transport "../transport"
import secret "../secret"
import spec "spec"

Confirmation :: struct {id, path, account, status: string}

Effect_Input :: struct {
    path, version, body, account, correlation: string,
    file: effects.File_Ref,
    confirmation: Confirmation,
    method: effects.Method,
}

Effect :: struct {
    input: Effect_Input,
    wire: effects.Wire,
    phase: [1]effects.Phase,
    files: [1]effects.File_Ref,
    pinned: [1]^effects.Checked_File,
    plan: effects.Plan,
}

// File plans must be decoded from a host-pinned snapshot before calling this
// projection. All borrowed fields remain valid through execute or preview.
project :: proc(id: spec.ID, operands: spec.Operands, decoded: Offline_Plan, now: i64,
                allocator: mem.Allocator) -> (Effect_Input, bool) {
    if spec.validate(id, operands) != .Valid {return {}, false}
    row := spec.get(id)
    result := Effect_Input{version = spec.DEFAULT_VERSION}
    switch value in operands {
    case spec.Write:
        result.method = .POST
        result.account = value.target_account
        result.body = value.body
        #partial switch row.shape {
        case .Create:
            path, err := strings.concatenate({result.account, "/", row.edge}, allocator)
            if err != nil {return {}, false}
            result.path = path
        case .Post:
            result.path, result.version = value.path, value.api_version
        case .Plan_File:
            if !apply_offline(decoded, result.account, now, allocator) {return {}, false}
            result.path, result.version, result.body = decoded.operation, value.api_version, decoded.payload
        case: return {}, false
        }
        if !paused(result.body, allocator) {return {}, false}
        _, _, child := strings.partition(result.path, "/")
        if spec.numeric(child) {result.correlation = child}
        result.confirmation = {path = result.path, account = result.account, status = "PAUSED"}
    case spec.Delete:
        result.method = .DELETE
        if row.shape == .Object {
            result.path, result.correlation = value.id, value.id
            result.confirmation.id = value.id
        } else {
            result.path, result.version = value.path, value.api_version
            result.confirmation.path = value.path
        }
    case spec.Read, spec.Offline: return {}, false
    }
    return result, result.method == .POST || result.method == .DELETE
}

// The caller keeps the Effect at a stable address through the shared call.
prepare :: proc(effect: ^Effect, input: Effect_Input, access: effects.Access,
                preview: Digest, previous: effects.Intent_ID, credential: secret.Secret,
                pinned: ^effects.Checked_File, allocator: mem.Allocator) -> bool {
    if effect == nil || access.family != .Meta_Marketing {return false}
    row := spec.get(spec.ID(access.operation))
    if (row.effect != .Submit || input.method != .POST) &&
       (row.effect != .Delete || input.method != .DELETE) {return false}
    if !spec.api_version(input.version) {return false}
    if input.method == .POST {
        if !spec.write_path(input.path, input.account) || !paused(input.body, allocator) ||
           input.confirmation != (Confirmation{path = input.path, account = input.account, status = "PAUSED"}) {
            return false
        }
    } else if !spec.graph_path(input.path) || input.body != "" {return false}
    target, err := strings.concatenate({"/", input.version, "/", input.path}, allocator)
    if err != nil {return false}
    limits := transport.default_limits()
    limits.body = spec.MAX_PAGE_BYTES
    wire := effects.Wire{method = input.method, authority = spec.HOST, target = target,
                         correlation = input.correlation, limits = limits, transient_attempts = 1}
    wire.credential = effects.Credential{spec.HOST, "Authorization", "Bearer ", credential}
    if input.method == .POST {
        wire.body = transmute([]u8)input.body
        wire.headers = CONTENT_TYPE[:]
    }
    digest, valid := effects.wire_digest(&wire)
    if !valid {return false}
    effect^ = {input = input, wire = wire}
    effect.phase[0] = {.Exact, false, digest, sha("noko.meta.graph.reply.v1")}
    resource := seal("noko.meta.resource.v1", input.path)
    action := seal("noko.meta.action.v1", "pause" if input.method == .POST else "delete", input.path)
    effect.plan = {
        access = access, resource = resource, action = action, preview = preview, previous = previous,
        operands = seal("noko.meta.operands.v1", input.path, input.version, input.body, input.account,
                        input.confirmation.id, input.confirmation.path, input.confirmation.account, input.confirmation.status),
        phases = effect.phase[:], user = effect, materialize = materialize, match = match_reply,
    }
    if input.file.path != "" {
        effect.files[0] = input.file
        effect.plan.files = effect.files[:]
        if pinned != nil {
            effect.pinned[0] = pinned
            effect.plan.pinned = effect.pinned[:]
        }
    }
    return true
}

@(private)
CONTENT_TYPE := [1]effects.Field{{"Content-Type", "application/json"}}

@(private)
materialize :: proc(user: rawptr, ordinal: u32, recipe: effects.Phase, _: ^effects.Outcome,
                    _a: mem.Allocator) -> (effects.Wire, bool) {
    effect := (^Effect)(user)
    credential, present := effect.wire.credential.?
    if ordinal != 1 || recipe != effect.phase[0] || !present || credential.value == nil {return {}, false}
    return effect.wire, true
}

@(private)
match_reply :: proc(user: rawptr, ordinal: u32, recipe: effects.Phase, wire: ^effects.Wire,
                    response: ^effects.Response, a: mem.Allocator) -> effects.Receipt {
    effect := (^Effect)(user)
    if ordinal != 1 || recipe != effect.phase[0] || wire.target != effect.wire.target ||
       response.status < 200 || response.status > 299 {return {}}
    root, valid := effects.decode_json(string(response.body), effects.json_bounds(spec.MAX_PAGE_BYTES), a)
    if valid != .Valid || root.kind != .Object {return {}}
    if _, rejected := effects.json_member(root, "error"); rejected {return {}}
    correlation := wire.correlation
    if wire.method == .DELETE {
        success, found := effects.json_member(root, "success")
        if !found || success.kind != .Bool || !success.flag {return {}}
    } else {
        identity, found := effects.json_member(root, "id")
        if !found || identity.kind != .String || !spec.numeric(identity.text) ||
           (correlation != "" && identity.text != correlation) {return {}}
        correlation = identity.text
    }
    return {category = .Complete, correlation = correlation, evidence = sha(string(response.body))}
}

// Issue and remember only the two time coordinates required by the shared
// API. Its authenticated preview independently validates every coordinate.
issue :: proc(ctx: ^effects.Context, effect: ^Effect) -> (effects.Approval, effects.Category) {
    if ctx == nil || effect == nil {return {}, .Invalid}
    approval, category := effects.issue(ctx, &effect.plan)
    if category != .Complete {return {}, category}
    leaf := approval_leaf(approval.id)
    times := [2]i64le{i64le(approval.issued), i64le(approval.expires)}
    if store.create_once(ctx.dir, cstring(&leaf[0]),
                         (cast([^]u8)&times)[:size_of(times)]) != .Durable {return {}, .Unsent}
    return approval, .Complete
}

@(private)
approval_leaf :: proc(intent: effects.Intent_ID) -> (leaf: [44]u8) {
    intent := intent
    copy(leaf[:], "meta-clock-")
    hex(intent[:], leaf[11:43])
    return leaf
}

approval_from :: proc(dir: posix.FD, id, confirmation: string) -> (effects.Approval, bool) {
    approval: effects.Approval
    if !unhex(id, approval.id[:]) || !unhex(confirmation, approval.confirm[:]) ||
       approval.id == {} || approval.confirm == {} {return {}, false}
    leaf := approval_leaf(approval.id)
    times: [2]i64le
    if !store.read(dir, cstring(&leaf[0]), (cast([^]u8)&times)[:size_of(times)]) {return {}, false}
    approval.issued, approval.expires = i64(times[0]), i64(times[1])
    return approval, approval.issued > 0 && approval.issued <= max(i64)-effects.APPROVAL_SECONDS &&
                     approval.expires == approval.issued+effects.APPROVAL_SECONDS
}

publish_offline :: proc(ctx: ^effects.Context, access: effects.Access, parent: posix.FD,
                        input: spec.Offline, now: i64, a: mem.Allocator) -> effects.Category {
    if ctx == nil || access.family != .Meta_Marketing ||
       spec.validate(spec.ID(access.operation), input) != .Valid {return .Denied}
    data, valid := encode_offline(input, now, a)
    if !valid {return .Invalid}
    defer delete(data, a)
    dir, leaf := parent, input.destination
    last := strings.last_index_byte(input.destination, '/')
    if last >= 0 {
        dir = open_relative(parent, input.destination[:last])
        if dir < 0 {return .Denied}
        leaf = input.destination[last+1:]
    }
    gate := Publish_Call{outer = ctx, leaf = leaf, path = input.destination}
    local := ctx^
    local.user, local.live, local.authorize = &gate, publish_live, publish_authorize
    category := effects.publish_selected(&local, access, dir, leaf, data, spec.MAX_PLAN_BYTES)
    if dir != parent && posix.close(dir) != .OK {return .Unknown}
    return category
}

render_preview :: proc(out: []u8, effect: ^Effect, approval: effects.Approval) -> (int, bool) {
    if effect == nil {return 0, false}
    buffer: [4096]u8
    digest := sha(effect.input.body)
    digest_text, file_text: [64]u8
    file := &effect.input.file
    file_digest := hex(file.digest[:], file_text[:]) if file.path != "" else ""
    text := fmt.bprintf(buffer[:],
        `{{"target":"%s","account":"%s","status":"%s","phase":"%s","payloadSha256":"%s","fileSha256":"%s","fileBytes":%d,"liability":0}}`+"\n",
        effect.input.path, effect.input.account, effect.input.confirmation.status,
        "delete" if effect.input.method == .DELETE else "postPaused",
        hex(digest[:], digest_text[:]), file_digest, file.length)
    n, ok := effects.render_approval(buffer[len(text):], approval)
    if !ok || len(text)+n > len(out) {return 0, false}
    return copy(out, buffer[:len(text)+n]), true
}

@(private)
Publish_Call :: struct {outer: ^effects.Context, leaf, path: string}

@(private)
publish_live :: proc(user: rawptr) -> bool {
    p := (^Publish_Call)(user)
    return p.outer.live != nil && p.outer.live(p.outer.user)
}

@(private)
publish_authorize :: proc(user: rawptr, request: effects.Authorization) -> bool {
    p := (^Publish_Call)(user)
    if request.file_path != p.leaf || p.outer.authorize == nil {return false}
    forwarded := request
    forwarded.file_path = p.path
    return p.outer.authorize(p.outer.user, forwarded)
}
