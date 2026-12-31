package metamarketing_reader

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import secret "../../secret"
import effects "../../soceffects"
import transport "../../transport"
import spec "../spec"

@(private)
State :: struct {
    upstream: ^effects.Context,
    initial, base, query: string,
    credential: effects.Credential,
    collect: bool,
    bytes, items: u64,
    selected: [dynamic]u8,
}

// All inputs are borrowed for this call. The outer context pins exact rights
// and generation. Output changes only after complete bounded collection.
read :: proc(ctx: ^effects.Context, access: effects.Access, id: spec.ID, input: spec.Read,
             credential: effects.Credential, out: []u8, allocator: mem.Allocator) -> (int, effects.Outcome) {
    if ctx == nil || credential.host != spec.HOST || credential.header != "Authorization" ||
       credential.prefix != "Bearer " || credential.value == nil || access.family != .Meta_Marketing ||
       access.operation != u16(id) || spec.validate(id, input) != .Valid {
        return 0, {category = .Invalid}
    }
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, allocator, allocator)
    defer mem.dynamic_arena_destroy(&arena)
    scratch := mem.dynamic_arena_allocator(&arena)
    base, ok := target(id, input, scratch)
    if !ok {return 0, {category = .Invalid}}
    query, query_ok := canonical_query(input.selection.query, scratch)
    if !query_ok {return 0, {category = .Invalid}}
    initial, err := strings.concatenate({base, "?" if query != "" else "", query}, scratch)
    if err != nil {return 0, {category = .Unsent}}
    state := State{upstream = ctx, initial = initial, base = base, query = input.selection.query,
                   credential = credential, collect = id == .Graph_Collect}
    staged, stage_error := make([dynamic]u8, 0, min(len(out), 65536), allocator)
    if stage_error != nil {return 0, {category = .Unsent}}
    state.selected = staged
    defer delete(state.selected)
    local := ctx^
    local.user = &state
    local.live = forward_live
    local.authorize = forward_auth
    local.wall_seconds = nil
    local.anchor = nil
    local.fault = nil
    bounds := effects.Read_Bounds{pages = 1, bytes = spec.MAX_PAGE_BYTES, cursor_bytes = effects.MAX_CONTINUATION}
    if state.collect {
        bounds.pages, bounds.bytes, bounds.items = int(input.bounds.pages), input.bounds.bytes, input.bounds.items
    }
    result, count := effects.read_pages(&local, access, initial, bounds, build, decode, allocator)
    result.continuation, result.continuation_len = {}, 0
    if result.category != .Complete {return 0, result}
    if !forward_live(&state) || !forward_auth(&state, {point = .Publish, purpose = .Read, access = access}) {
        return 0, {category = .Denied}
    }
    prefix: [256]u8
    head, tail := "", "\n"
    if state.collect {
        head = fmt.bprintf(prefix[:], "{{\"pages\":%d,\"bytes\":%d,\"itemCount\":%d,\"items\":[",
                           result.confirmed, state.bytes, count)
        tail = "]}\n"
    }
    if len(head)+len(tail) > len(out) || len(state.selected) > len(out)-len(head)-len(tail) {
        return 0, {category = .Partial}
    }
    used := copy(out, head)
    used += copy(out[used:], state.selected[:])
    used += copy(out[used:], tail)
    result.written = used
    return used, result
}

path :: proc(id: spec.ID, input: spec.Read, allocator: mem.Allocator) -> (string, bool) {
    row := spec.get(id)
    if spec.validate(id, input) != .Valid {return "", false}
    #partial switch row.shape {
    case .Account_List: return "me/adaccounts", true
    case .Account:
        value, err := strings.concatenate({"act_", input.id}, allocator)
        return value, err == nil
    case .Edge:
        prefix := "act_"
        if id == .Insights {prefix = ""}
        value, err := strings.concatenate({prefix, input.id, "/", row.edge}, allocator)
        return value, err == nil
    case .Object: return input.id, true
    case .Graph, .Collect: return input.path, true
    case: return "", false
    }
}

target :: proc(id: spec.ID, input: spec.Read, allocator: mem.Allocator) -> (string, bool) {
    relative, valid := path(id, input, allocator)
    if !valid {return "", false}
    version := spec.DEFAULT_VERSION if input.api_version == "" else input.api_version
    value, err := strings.concatenate({"/", version, "/", relative}, allocator)
    return value, err == nil
}

@(private)
forward_live :: proc(user: rawptr) -> bool {
    p := (^State)(user)
    return p.upstream.live != nil && p.upstream.live(p.upstream.user)
}

@(private)
forward_auth :: proc(user: rawptr, request: effects.Authorization) -> bool {
    p := (^State)(user)
    return p.upstream.authorize != nil && p.upstream.authorize(p.upstream.user, request)
}

@(private)
build :: proc(user: rawptr, cursor: string, _: mem.Allocator) -> (effects.Wire, bool) {
    p := (^State)(user)
    if cursor == "" {return {}, false}
    limits := transport.default_limits()
    limits.body = spec.MAX_PAGE_BYTES
    return {method = .GET, authority = spec.HOST, target = cursor,
            limits = limits, credential = p.credential, transient_attempts = 3}, true
}

@(private)
canonical_query :: proc(query: string, a: mem.Allocator) -> (string, bool) {
    storage: [spec.MAX_QUERY_BYTES]u8
    fields: [spec.MAX_QUERY_BYTES/2+1]spec.Query_Field
    count, ok := spec.query_fields(query, storage[:], fields[:])
    if !ok || count == 0 {return "", ok}
    slice.sort_by(fields[:count], proc(l, r: spec.Query_Field) -> bool {return l.name < r.name})
    encoded, err := make([]u8, len(query)*3+count, a)
    if err != nil {return "", false}
    used := 0
    alphabet := "0123456789ABCDEF"
    for field, i in fields[:count] {
        if i != 0 {
            encoded[used] = '&'
            used += 1
        }
        used += copy(encoded[used:], field.name)
        encoded[used] = '='
        used += 1
        for c in transmute([]u8)field.value {
            if c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' ||
               c == '-' || c == '_' || c == '.' || c == '*' {
                encoded[used] = c
                used += 1
            } else if c == ' ' {
                encoded[used] = '+'
                used += 1
            } else {
                encoded[used], encoded[used+1], encoded[used+2] = '%', alphabet[c>>4], alphabet[c&15]
                used += 3
            }
        }
    }
    return string(encoded[:used]), true
}

@(private)
continuation :: proc(p: ^State, root: effects.JSON_Node, a: mem.Allocator) -> (string, bool) {
    paging, present := effects.json_member(root, "paging")
    if !present || paging.kind == .Null {return "", true}
    if paging.kind != .Object {return "", false}
    next, present_next := effects.json_member(paging, "next")
    if !present_next || next.kind == .Null {return "", true}
    if next.kind != .String || !strings.has_prefix(next.text, spec.ORIGIN) {return "", false}
    base, mark, query := strings.partition(next.text[len(spec.ORIGIN):], "?")
    if base != p.base || mark == "" || strings.contains(query, "#") {return "", false}
    old_storage, next_storage: [spec.MAX_QUERY_BYTES]u8
    old_fields, next_fields: [spec.MAX_QUERY_BYTES/2+1]spec.Query_Field
    old_count, old_ok := spec.query_fields(p.query, old_storage[:], old_fields[:])
    next_count, next_ok := spec.query_fields(query, next_storage[:], next_fields[:])
    if !old_ok || !next_ok {return "", false}
    after := false
    for field in next_fields[:next_count] {
        if field.name == "after" {
            after = field.value != ""
            continue
        }
        if !slice.contains(old_fields[:old_count], field) {return "", false}
    }
    for field in old_fields[:old_count] {
        if field.name != "after" && !slice.contains(next_fields[:next_count], field) {return "", false}
    }
    if !after {return "", false}
    encoded, ok := canonical_query(query, a)
    if !ok {return "", false}
    value, err := strings.concatenate({base, "?", encoded}, a)
    return value, err == nil
}

@(private)
decode :: proc(user: rawptr, response: ^effects.Response, a: mem.Allocator) -> (effects.Page, bool) {
    state := (^State)(user)
    root, valid := effects.decode_json(string(response.body), effects.json_bounds(spec.MAX_PAGE_BYTES), a)
    if valid != .Valid || root.kind != .Object {return {}, false}
    if _, provider_error := effects.json_member(root, "error"); provider_error {return {}, false}
    token := secret.expose(state.credential.value)
    if !state.collect {
        return {}, render(&state.selected, root, token, a)
    }
    data, present := effects.json_member(root, "data")
    if !present || data.kind != .Array {return {}, false}
    next, next_ok := continuation(state, root, a)
    if !next_ok {return {}, false}
    for item in data.items {
        if state.items != 0 && !stage(&state.selected, ",") {return {}, false}
        if !render(&state.selected, item, token, a) {return {}, false}
        state.items += 1
    }
    state.bytes += u64(len(response.body))
    return {next = next, items = u64(len(data.items))}, true
}

@(private)
stage :: proc(out: ^[dynamic]u8, text: string) -> bool {
    if len(text) > spec.MAX_COLLECT_BYTES-len(out^) {return false}
    _, err := append(out, ..transmute([]u8)text)
    return err == nil
}

@(private)
render :: proc(out: ^[dynamic]u8, node: effects.JSON_Node, token: string, a: mem.Allocator) -> bool {
    switch node.kind {
    case .Null: return !strings.contains("null", token) && stage(out, "null")
    case .Bool:
        text := "true" if node.flag else "false"
        return !strings.contains(text, token) && stage(out, text)
    case .Number: return !strings.contains(node.text, token) && stage(out, node.text)
    case .String: return render_text(out, node.text, token, a)
    case .Array, .Object:
        object := node.kind == .Object
        if !stage(out, "{" if object else "[") {return false}
        used := false
        for item, i in node.items {
            key := ""
            if object {
                key = node.keys[i]
                if key == "paging" {continue}
            }
            if used && !stage(out, ",") {return false}
            if object {
                if strings.contains(key, token) || !render_text(out, key, token, a) || !stage(out, ":") {return false}
            }
            if object && sensitive(key) {
                if !render_text(out, "[REDACTED]", token, a) {return false}
            } else if !render(out, item, token, a) {return false}
            used = true
        }
        return stage(out, "}" if object else "]")
    }
    return false
}

@(private)
sensitive :: proc(key: string) -> bool {
    normal: [32]u8
    n := 0
    for c in transmute([]u8)key {
        if c == '_' || c == '-' {continue}
        if n == len(normal) {return false}
        normal[n] = c+('a'-'A') if c >= 'A' && c <= 'Z' else c
        n += 1
    }
    switch string(normal[:n]) {
    case "accesstoken", "clientsecret", "appsecretproof", "apikey", "code", "signedrequest", "inputtoken":
        return true
    }
    return false
}

@(private)
render_text :: proc(out: ^[dynamic]u8, text, token: string, a: mem.Allocator) -> bool {
    value := text
    if strings.contains(value, token) {
        value = "[REDACTED]"
    } else if strings.contains(value, "%") || strings.contains(value, "+") {
        scratch, error := make([]u8, len(value), a)
        if error != nil {return false}
        decoded, valid := spec.decode_query_part(value, scratch)
        if valid && strings.contains(decoded, token) {value = "[REDACTED]"}
    }
    encoded, err := json.marshal(value, allocator = a)
    return err == nil && !strings.contains(string(encoded), token) && stage(out, string(encoded))
}
