package metamarketing

import "core:crypto"
import "core:crypto/hmac"
import "core:sys/posix"
import broker "broker"
import store "../intentstore"
import effects "../soceffects"
import spec "spec"

@(private)
Broker_Pin :: struct {
    dir: posix.FD,
    socket: string,
    uid: u32,
    device, inode: u64,
    user: rawptr,
    fixture: proc(rawptr, string, []u8) -> (int, bool),
}

@(private)
broker_pin :: proc(j: ^Journal) -> (Broker_Pin, bool) {
    info: posix.stat_t
    if j == nil || !store.private_directory(j.dir) || posix.fstat(j.dir, &info) != .OK {return {}, false}
    client := j.client
    return {j.dir, client.socket, client.uid, u64(info.st_dev), u64(info.st_ino), client.user, client.fixture}, true
}

@(private)
pin_current :: proc(j: ^Journal, pin: Broker_Pin) -> bool {
    now, valid := broker_pin(j)
    return valid && now == pin
}

@(private)
pinned_client :: proc(pin: Broker_Pin) -> broker.Client {
    return {pin.socket, pin.uid, pin.user, pin.fixture}
}

@(private)
broker_rights :: proc(access: effects.Access, pin: Broker_Pin) -> Digest {
    access := access
    dev, inode, uid := u64le(pin.device), u64le(pin.inode), u32le(pin.uid)
    return seal("noko.meta.broker-rights.v1", string(access.rights[:]), pin.socket,
                string((cast(^[4]u8)&uid)[:]), string((cast(^[8]u8)&dev)[:]),
                string((cast(^[8]u8)&inode)[:]))
}

@(private)
PLAN_LINK_LIMIT :: 16 * 1024
@(private)
PLAN_LINK_DOMAIN :: "noko.meta.plan-link.v1"
@(private)
LINK_PREVIEW_AT :: 8+len(PLAN_LINK_DOMAIN)+(8+16)+3*(8+32)+8

@(private)
Plan_Link_State :: enum {Invalid, Missing, Valid}

@(private)
sidecar_leaf :: proc(prefix: string, id: effects.Intent_ID) -> (leaf: [64]u8) {
    id := id
    at := copy(leaf[:], prefix)
    hex(id[:], leaf[at:at+32])
    return leaf
}

@(private)
plan_link_bytes :: proc(out: []u8, key: ^Digest, id: effects.Intent_ID, effect: ^Effect,
                        alias: string, decoded: Offline_Plan, pin: Broker_Pin) -> (int, bool) {
    plan, valid := effects.plan_digest(&effect.plan)
    schema: Digest
    if key == nil || id == {} || !valid || !unhex(decoded.digest, schema[:]) {return 0, false}
    id := id
    input := &effect.input
    length, uid, dev, inode := u64le(input.file.length), u64le(pin.uid), u64le(pin.device), u64le(pin.inode)
    fields := [?][]u8{
        transmute([]u8)string(PLAN_LINK_DOMAIN), id[:], effect.plan.access.owner[:],
        effect.plan.access.generation[:], plan[:], effect.plan.preview[:], effect.plan.previous[:],
        transmute([]u8)alias, transmute([]u8)input.account, transmute([]u8)input.version,
        transmute([]u8)input.path, schema[:], transmute([]u8)input.file.path,
        (cast(^[8]u8)&length)[:], input.file.digest[:], input.file.identity[:],
        transmute([]u8)pin.socket, (cast(^[8]u8)&uid)[:], (cast(^[8]u8)&dev)[:], (cast(^[8]u8)&inode)[:],
    }
    at := 0
    for field in fields {
        if len(out)-at < 8 || len(field) > len(out)-at-8 {return 0, false}
        len_le := u64le(len(field))
        at += copy(out[at:], (cast(^[8]u8)&len_le)[:])
        at += copy(out[at:], field)
    }
    if len(out)-at < len(Digest{}) {return 0, false}
    mac := plan_link_mac(key, out[:at])
    return at+copy(out[at:], mac[:]), true
}

@(private)
plan_link_mac :: proc(key: ^Digest, bytes: []u8) -> (tag: Digest) {
    mac: hmac.Context
    hmac.init(&mac, .SHA256, key[:])
    hmac.update(&mac, bytes)
    hmac.final(&mac, tag[:])
    return
}

@(private)
save_plan_link :: proc(h: ^Host, id: effects.Intent_ID, effect: ^Effect, alias: string,
                       decoded: Offline_Plan, pin: Broker_Pin) -> bool {
    bytes: [PLAN_LINK_LIMIT]u8
    n, valid := plan_link_bytes(bytes[:], h.key, id, effect, alias, decoded, pin)
    if !valid || !pin_current(h.journal, pin) {return false}
    name := sidecar_leaf("meta-plan-v1-", id)
    return store.create_once(h.dir, cstring(&name[0]), bytes[:n]) == .Durable
}

@(private)
read_plan_link :: proc(h: ^Host, id: effects.Intent_ID, bytes: []u8) -> (int, Plan_Link_State) {
    name := sidecar_leaf("meta-plan-v1-", id)
    leaf := cstring(&name[0])
    fd := posix.openat(h.dir, leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
    if fd < 0 {return 0, .Missing if posix.errno() == .ENOENT else .Invalid}
    before, after, named: posix.stat_t
    n := 0
    ok := store.private_input_stat(fd, &before) &&
          i64(before.st_size) >= LINK_PREVIEW_AT+2*len(Digest{}) && i64(before.st_size) <= i64(len(bytes))
    if ok {
        n = int(before.st_size)
        ok = store.read_open(fd, bytes[:n]) && store.sync_payload(fd) &&
             store.private_input_stat(fd, &after) && checked_file_identity(&before) == checked_file_identity(&after) &&
             posix.fstatat(h.dir, leaf, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
             checked_file_identity(&after) == checked_file_identity(&named)
    }
    closed := posix.close(fd) == .OK
    if !ok || !closed || posix.fsync(h.dir) != .OK {return 0, .Invalid}
    at := n-len(Digest{})
    tag := plan_link_mac(h.key, bytes[:at])
    if crypto.compare_constant_time(bytes[at:n], tag[:]) != 1 {return 0, .Invalid}
    return n, .Valid
}

@(private)
matches_plan_link :: proc(h: ^Host, id: effects.Intent_ID, effect: ^Effect, alias: string,
                          decoded: Offline_Plan, pin: Broker_Pin) -> bool {
    bytes, expected: [PLAN_LINK_LIMIT]u8
    n, state := read_plan_link(h, id, bytes[:])
    m, valid := plan_link_bytes(expected[:], h.key, id, effect, alias, decoded, pin)
    return state == .Valid && valid && string(bytes[:n]) == string(expected[:m])
}

@(private)
no_attempt_export :: proc(dir: posix.FD, intent: effects.Intent_ID) -> bool {
    name := sidecar_leaf("meta-attempt-v1-", intent)
    info: posix.stat_t
    return posix.fstatat(dir, cstring(&name[0]), &info, {.SYMLINK_NOFOLLOW}) != .OK &&
           posix.errno() == .ENOENT
}

@(private)
call_post_claim :: proc(user: rawptr, attempt: effects.Attempt) -> bool {
    c := (^Call)(user)
    if !call_live(c) || !pin_current(c.host.journal, c.pin) || attempt.family != .Meta_Marketing ||
       attempt.operation != u16(spec.ID.Plan_Apply) || attempt.ordinal != 1 ||
       attempt.owner != c.access.owner || attempt.generation != c.access.generation ||
       attempt.wire != c.wire_digest || c.setup == nil {return false}
    if !matches_plan_link(c.host, attempt.intent, &c.setup.effect, c.binding.need.account,
                          c.setup.decoded, c.pin) {return false}
    identity, stable := effects.file_identity(c.host.files, c.file)
    if !stable || identity != c.setup.effect.input.file.identity {return false}
    _, anchored := call_review_chain(c, {intent = attempt.intent, plan = attempt.plan, claim = attempt.tag})
    if !anchored {return false}
    bytes: [effects.ATTEMPT_BYTES]u8
    n, valid := effects.attempt_encode(bytes[:], attempt)
    if !valid || !call_live(c) {return false}
    name := sidecar_leaf("meta-attempt-v1-", attempt.intent)
    return store.create_once(c.host.dir, cstring(&name[0]), bytes[:n]) == .Durable &&
           call_live(c) && pin_current(c.host.journal, c.pin)
}
