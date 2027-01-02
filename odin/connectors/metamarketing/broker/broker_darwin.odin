package metamarketing_broker

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import store "../../intentstore"
import effects "../../soceffects"

MAX_FRAME :: 8192

// A configured client pins its independent owner. The fixture exchange, if
// supplied, is an explicit host callback and never comes from argv or env.
Client :: struct {
    socket: string,
    uid: u32,
    user: rawptr,
    fixture: proc(rawptr, string, []u8) -> (int, bool),
}

Head :: struct {
    bytes: [72]u8,
    length: u8,
}

Config :: struct {
    state_dir, socket: string,
    writer_uid: u32,
    user: rawptr,
    active: proc(rawptr) -> bool,
}

@(private)
Address :: struct {length, family: u8, path: [104]u8}

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
    @(private, link_name = "getpeereid")
    peer_ids :: proc(fd: i32, uid, gid: ^u32) -> i32 ---
}

peer_allowed :: proc(local, expected, actual: u32) -> bool {
    return local != expected && expected == actual
}

@(private)
peer :: proc(fd: posix.FD, expected: u32) -> bool {
    uid, gid: u32
    return peer_ids(i32(fd), &uid, &gid) == 0 &&
           peer_allowed(u32(posix.geteuid()), expected, uid)
}

@(private)
address :: proc(path: string) -> (Address, bool) {
    if len(path) < 2 || len(path) >= len(Address{}.path) || path[0] != '/' ||
       strings.index_byte(path, 0) >= 0 {return {}, false}
    result := Address{length = u8(size_of(Address)), family = 1}
    copy(result.path[:], path)
    return result, true
}

@(private)
socket_new :: proc() -> posix.FD {
    fd := posix.socket(.UNIX, .STREAM, posix.Protocol(0))
    if fd < 0 {return -1}
    if posix.fcntl(fd, .SETFD, i32(1)) >= 0 {return fd}
    posix.close(fd)
    return -1
}

@(private)
ready :: proc(fd: posix.FD, events: posix.Poll_Event, deadline: time.Tick) -> bool {
    for {
        left := time.tick_diff(time.tick_now(), deadline)
        if left <= 0 {return false}
        io := posix.pollfd{fd = fd, events = events}
        count := posix.poll(&io, 1, i32(max(1, left/time.Millisecond)))
        if count < 0 && posix.errno() == .EINTR {continue}
        return count == 1 && (io.revents & events) != {}
    }
}

@(private)
transfer :: proc(fd: posix.FD, bytes: []u8, send: bool, deadline: time.Tick) -> bool {
    offset := 0
    for offset < len(bytes) {
        if !ready(fd, {.OUT} if send else {.IN}, deadline) {return false}
        rest := bytes[offset:]
        n: int
        if send {
            n = posix.send(fd, raw_data(rest), uint(len(rest)), {.NOSIGNAL})
        } else {
            n = posix.recv(fd, raw_data(rest), uint(len(rest)), {})
        }
        if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
        if n <= 0 || n > len(rest) {return false}
        offset += n
    }
    return true
}

@(private)
frame_read :: proc(fd: posix.FD, bytes: []u8, deadline: time.Tick) -> (int, bool) {
    word: [4]u8
    if !transfer(fd, word[:], false, deadline) {return 0, false}
    length := u32(word[0])<<24 | u32(word[1])<<16 | u32(word[2])<<8 | u32(word[3])
    if length == 0 || length > MAX_FRAME || length > u32(len(bytes)) {return 0, false}
    return int(length), transfer(fd, bytes[:int(length)], false, deadline)
}

@(private)
frame_write :: proc(fd: posix.FD, text: string, deadline: time.Tick) -> bool {
    if len(text) < 1 || len(text) > MAX_FRAME {return false}
    size := u32(len(text))
    word := [4]u8{u8(size>>24), u8(size>>16), u8(size>>8), u8(size)}
    return transfer(fd, word[:], true, deadline) && transfer(fd, transmute([]u8)text, true, deadline)
}

@(private)
frame_eof :: proc(fd: posix.FD, deadline: time.Tick) -> bool {
    for {
        if time.tick_diff(time.tick_now(), deadline) <= 0 {return false}
        byte: u8
        n := posix.recv(fd, &byte, 1, {})
        if n >= 0 {return n == 0}
        if posix.errno() == .EINTR {continue}
        if posix.errno() != .EAGAIN || !ready(fd, {.IN, .HUP}, deadline) {return false}
    }
}

@(private)
wire_exchange :: proc(client: Client, request: string, reply: []u8, single := false) -> (int, bool) {
    if client.fixture != nil {return client.fixture(client.user, request, reply)}
    addr, valid := address(client.socket)
    if !valid || client.uid == u32(posix.geteuid()) {return 0, false}
    slash := strings.last_index_byte(client.socket, '/')
    if slash <= 0 || slash == len(client.socket)-1 {return 0, false}
    parent := open_dir(client.socket[:slash], client.uid, 0o40750)
    if parent < 0 {return 0, false}
    leaf: [104]u8
    copy(leaf[:], client.socket[slash+1:])
    socket_stat: posix.stat_t
    if !private_socket(parent, cstring(&leaf[0]), client.uid, &socket_stat) {
        posix.close(parent)
        return 0, false
    }
    fd := socket_new()
    if fd < 0 {posix.close(parent); return 0, false}
    deadline := time.tick_add(time.tick_now(), 5*time.Second)
    flags := posix.fcntl(fd, .GETFL)
    connected := false
    if flags >= 0 && posix.fcntl(fd, .SETFL, flags|4) >= 0 {
        connected = posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK
        if !connected && posix.errno() == .EINPROGRESS && ready(fd, {.OUT}, deadline) {
            failure: i32
            len_failure := posix.socklen_t(size_of(failure))
            connected = posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &failure, &len_failure) == .OK && failure == 0
        }
    }
    n, ok := 0, false
    after: posix.stat_t
    if connected && peer(fd, client.uid) && private_socket(parent, cstring(&leaf[0]), client.uid, &after) &&
       after.st_dev == socket_stat.st_dev && after.st_ino == socket_stat.st_ino &&
       frame_write(fd, request, deadline) && (!single || posix.shutdown(fd, .WR) == .OK) {
        n, ok = frame_read(fd, reply, deadline)
        ok = ok && (!single || frame_eof(fd, deadline)) &&
             private_socket(parent, cstring(&leaf[0]), client.uid, &after) && same_inode(socket_stat, after)
    }
    closed := posix.close(fd) == .OK
    parent_closed := posix.close(parent) == .OK
    return n, ok && closed && parent_closed
}

@(private)
private_socket :: proc(parent: posix.FD, name: cstring, uid: u32, out: ^posix.stat_t) -> bool {
    return posix.fstatat(parent, name, out, {.SYMLINK_NOFOLLOW}) == .OK &&
           u32(out.st_uid) == uid && u32(transmute(posix._mode_t)out.st_mode) == 0o140660
}

head :: proc(text: string) -> (Head, bool) {
    result: Head
    if text == "" {return result, true}
    value := text
    if strings.has_prefix(value, "pending:") {value = value[8:]}
    if len(value) != 64 {return {}, false}
    for c in transmute([]u8)value {
        if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return {}, false}
    }
    result.length = u8(copy(result.bytes[:], text))
    return result, true
}

@(private)
encode_optional :: proc(value: ^Head, out: []u8) -> string {
    if value.length == 0 {return "null"}
    return fmt.bprintf(out, "\"%s\"", string(value.bytes[:value.length]))
}

@(private)
request :: proc(client: Client, text: string) -> (Head, bool, bool) {
    bytes: [MAX_FRAME]u8
    n, ok := wire_exchange(client, text, bytes[:])
    if !ok || n <= 0 || n > len(bytes) {return {}, false, false}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    root, valid := effects.decode_json(string(bytes[:n]), effects.json_bounds(MAX_FRAME), mem.dynamic_arena_allocator(&arena))
    if valid != .Valid || root.kind != .Object || len(root.keys) != 2 {return {}, false, false}
    accepted, accepted_ok := effects.json_member(root, "ok")
    node, node_ok := effects.json_member(root, "head")
    if !accepted_ok || accepted.kind != .Bool || !node_ok || (node.kind != .Null && node.kind != .String) {
        return {}, false, false
    }
    observed, shape_ok := head(node.text)
    return observed, accepted.flag, shape_ok && (node.kind == .Null || observed.length != 0)
}

read_head :: proc(client: Client) -> (Head, bool) {
    value, accepted, valid := request(client, `{"operation":"readHead","schema":1}`)
    return value, accepted && valid
}

cas :: proc(client: Client, expected, next: Head) -> bool {
    expected, next := expected, next
    if expected.length > len(expected.bytes) || next.length == 0 || next.length > len(next.bytes) {return false}
    old, old_ok := head(string(expected.bytes[:expected.length]))
    new, new_ok := head(string(next.bytes[:next.length]))
    if !old_ok || !new_ok || old != expected || new != next {return false}
    quoted: [80]u8
    buffer: [256]u8
    text := fmt.bprintf(buffer[:],
        `{{"operation":"compareAndSetHead","schema":1,"expected":%s,"next":"%s"}}`,
        encode_optional(&old, quoted[:]), string(new.bytes[:new.length]))
    observed, accepted, valid := request(client, text)
    return valid && accepted && observed == new
}

// Internal journal writes use an exclusive synced staging file and anchored
// rename. The caller holds the private directory lock.
replace :: proc(dir: posix.FD, leaf: cstring, bytes: []u8) -> bool {
    nonce: [16]u8
    crypto.rand_bytes(nonce[:])
    temp: [38]u8
    copy(temp[:], ".tmp-")
    digits := "0123456789abcdef"
    for byte, i in nonce {
        temp[5+2*i], temp[6+2*i] = digits[byte>>4], digits[byte&15]
    }
    name := cstring(&temp[0])
    if store.create_once(dir, name, bytes) != .Durable {return false}
    if posix.renameat(dir, name, dir, leaf) != .OK {
        posix.unlinkat(dir, name, {})
        return false
    }
    return posix.fsync(dir) == .OK
}

// Head storage is fixed-width. A corrupt or unreadable record is never
// interpreted as an absent head.
load :: proc(dir: posix.FD, leaf: cstring) -> (Head, bool) {
    fd := posix.openat(dir, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
    if fd < 0 {return {}, posix.errno() == .ENOENT}
    data: [73]u8
    read := store.read_open(fd, data[:]) && store.sync_payload(fd)
    closed := posix.close(fd) == .OK
    if !read || !closed || data[0] == 0 || data[0] > 72 {return {}, false}
    value, valid := head(string(data[1:1+int(data[0])]))
    return value, valid && posix.fsync(dir) == .OK
}

save :: proc(dir: posix.FD, leaf: cstring, value: Head) -> bool {
    value := value
    data: [73]u8
    data[0] = value.length
    copy(data[1:], value.bytes[:])
    return replace(dir, leaf, data[:])
}

// Handles the same versioned exchange used by the Unix listener. The listener
// checks the kernel peer before calling this function. A fixture can call it
// over its own already authorized endpoint to exercise persistent state.
handle :: proc(dir: posix.FD, request: string, out: []u8) -> (int, bool) {
    return handle_peer(dir, request, out, {}, "", -1, time.tick_add(time.tick_now(), 5*time.Second))
}

@(private)
handle_peer :: proc(dir: posix.FD, request: string, out: []u8, uids: UIDs, state_path: string,
                    client: posix.FD, deadline: time.Tick) -> (int, bool) {
    if len(request) == 0 || len(request) > MAX_FRAME || !store.private_directory(dir) {return 0, false}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    root, valid := effects.decode_json(request, effects.json_bounds(MAX_FRAME), mem.dynamic_arena_allocator(&arena))
    if valid != .Valid || root.kind != .Object {return 0, false}
    version, has_version := effects.json_member(root, "schema")
    op, has_op := effects.json_member(root, "operation")
    if !has_version || version.kind != .Number || version.text != "1" ||
       !has_op || op.kind != .String {return 0, false}
    digest: effects.Digest
    if op.text == "lookupDecision" {
        matched: bool
        digest, matched = decision_request(root)
        if !matched || state_path == "" || !frame_eof(client, deadline) ||
           !state_current(dir, state_path, uids.owner) {return 0, false}
    }
    lock := store.lock_private(dir, ".head.lock")
    if lock < 0 {return 0, false}
    n, ok := handle_locked(dir, root, op.text, out, uids, digest, deadline, mem.dynamic_arena_allocator(&arena))
    stable := op.text != "lookupDecision" || state_current(dir, state_path, uids.owner)
    closed := posix.close(lock) == .OK
    return n, ok && stable && closed
}

@(private)
handle_locked :: proc(dir: posix.FD, root: effects.JSON_Node, op: string, out: []u8, uids: UIDs,
                      digest: effects.Digest, deadline: time.Tick, a: mem.Allocator) -> (int, bool) {
    if op == "lookupDecision" {return respond_decision(dir, uids, digest, out, deadline, a)}
    current, good := load(dir, ".head")
    if !good {return 0, false}
    accepted := true
    switch op {
    case "readHead":
        if len(root.keys) != 2 {return 0, false}
    case "compareAndSetHead":
        old_node, old_found := effects.json_member(root, "expected")
        new_node, new_found := effects.json_member(root, "next")
        if len(root.keys) != 4 || !old_found || (old_node.kind != .Null && old_node.kind != .String) ||
           !new_found || new_node.kind != .String {return 0, false}
        old, old_ok := head(old_node.text)
        next, next_ok := head(new_node.text)
        if !old_ok || !next_ok || (old_node.kind == .String && old.length == 0) || next.length == 0 {
            return 0, false
        }
        accepted = current == old
        if accepted {
            if !save(dir, ".head", next) {return 0, false}
            current = next
        }
    case: return 0, false
    }
    quoted: [80]u8
    response: [128]u8
    rendered := fmt.bprintf(response[:], `{{"ok":%t,"head":%s}}`, accepted, encode_optional(&current, quoted[:]))
    if len(out) < len(rendered) {return 0, false}
    return copy(out, rendered), true
}

@(private)
open_dir :: proc(path: string, expected: u32, mode: u32) -> posix.FD {
    if len(path) < 2 || len(path) >= 4096 || path[0] != '/' {return -1}
    fd := posix.open("/", {.DIRECTORY, .CLOEXEC})
    if fd < 0 {return -1}
    rest := path[1:]
    for {
        part, mark, tail := strings.partition(rest, "/")
        if part == "" || part == "." || part == ".." || len(part) > 255 ||
           strings.index_byte(part, 0) >= 0 {posix.close(fd); return -1}
        leaf: [256]u8
        copy(leaf[:], part)
        child := posix.openat(fd, cstring(&leaf[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
        if posix.close(fd) != .OK || child < 0 {
            if child >= 0 {posix.close(child)}
            return -1
        }
        fd = child
        if mark == "" {break}
        rest = tail
    }
    info: posix.stat_t
    if posix.fstat(fd, &info) == .OK && u32(info.st_uid) == expected &&
       u32(transmute(posix._mode_t)info.st_mode) == mode {return fd}
    posix.close(fd)
    return -1
}

@(private)
set_nonblock :: proc(fd: posix.FD) -> bool {
    flags := posix.fcntl(fd, .GETFL)
    return flags >= 0 && posix.fcntl(fd, .SETFL, flags|4) >= 0
}

// Runs in the foreground. The owner supplies its stop callback; each client
// has one bounded exchange and every accepted descriptor is closed.
serve :: proc(config: Config) -> bool {
    uid := u32(posix.geteuid())
    addr, address_ok := address(config.socket)
    if config.writer_uid == uid || !address_ok || config.active == nil ||
       config.state_dir == "" || (strings.has_prefix(config.socket, config.state_dir) && len(config.socket) > len(config.state_dir) && config.socket[len(config.state_dir)] == '/') {return false}
    slash := strings.last_index_byte(config.socket, '/')
    if slash <= 0 || slash == len(config.socket)-1 {return false}
    state := open_dir(config.state_dir, uid, 0o40700)
    if state < 0 {return false}
    parent := open_dir(config.socket[:slash], uid, 0o40750)
    if parent < 0 {posix.close(state); return false}
    ok := serve_open(config, &addr, state, parent, config.socket[slash+1:])
    parent_closed := posix.close(parent) == .OK
    state_closed := posix.close(state) == .OK
    return ok && parent_closed && state_closed
}

@(private)
serve_open :: proc(config: Config, addr: ^Address, state, parent: posix.FD, leaf_name: string) -> bool {
    lock := store.lock_private(state, ".listener.lock")
    if lock < 0 {return false}
    listener := socket_new()
    ok := false
    if listener >= 0 {
        ok = serve_listener(config, addr, state, parent, listener, leaf_name)
        ok = (posix.close(listener) == .OK) && ok
    }
    return (posix.close(lock) == .OK) && ok
}

@(private)
serve_listener :: proc(config: Config, addr: ^Address, state, parent, listener: posix.FD,
                        leaf_name: string) -> bool {
    leaf_storage: [104]u8
    copy(leaf_storage[:], leaf_name)
    leaf := cstring(&leaf_storage[0])
    before: posix.stat_t
    parent_info: posix.stat_t
    if posix.fstat(parent, &parent_info) != .OK ||
       posix.fstatat(parent, leaf, &before, {.SYMLINK_NOFOLLOW}) == .OK ||
       posix.errno() != .ENOENT || !set_nonblock(listener) {return false}
    // An absolute, validated path is used for bind and the resulting inode is
    // checked through the pinned broker-owned parent before accepting clients.
    if posix.bind(listener, (^posix.sockaddr)(addr), posix.socklen_t(size_of(Address))) != .OK {return false}
    entry: posix.stat_t
    if posix.fstatat(parent, leaf, &entry, {.SYMLINK_NOFOLLOW}) != .OK ||
       (u32(transmute(posix._mode_t)entry.st_mode)&0o170000) != 0o140000 ||
       entry.st_uid != parent_info.st_uid || entry.st_gid != parent_info.st_gid {return false}
    ok := posix.fchmodat(parent, leaf, transmute(posix.mode_t)u16(0o660), {.SYMLINK_NOFOLLOW}) == .OK &&
          posix.listen(listener, 8) == .OK
    if ok {ok = accept_foreground(config, listener, state)}
    current: posix.stat_t
    if posix.fstatat(parent, leaf, &current, {.SYMLINK_NOFOLLOW}) != .OK ||
       entry.st_ino != current.st_ino || entry.st_dev != current.st_dev {return false}
    removed := posix.unlinkat(parent, leaf, {}) == .OK
    return ok && removed && posix.fsync(parent) == .OK
}

@(private)
accept_foreground :: proc(config: Config, listener, state: posix.FD) -> bool {
    for config.active(config.user) {
        if !ready(listener, {.IN}, time.tick_add(time.tick_now(), 250*time.Millisecond)) {continue}
        client := posix.accept(listener, nil, nil)
        if client < 0 {
            if posix.errno() == .EINTR || posix.errno() == .EAGAIN {continue}
            return false
        }
        if posix.fcntl(client, .SETFD, i32(1)) >= 0 && set_nonblock(client) && peer(client, config.writer_uid) {
            input, output: [MAX_FRAME]u8
            deadline := time.tick_add(time.tick_now(), 5*time.Second)
            n, read := frame_read(client, input[:], deadline)
            if read {
                count, written := handle_peer(state, string(input[:n]), output[:],
                    {u32(posix.geteuid()), config.writer_uid}, config.state_dir, client, deadline)
                if written {frame_write(client, string(output[:count]), deadline)}
            }
        }
        if posix.close(client) != .OK {return false}
    }
    return true
}
