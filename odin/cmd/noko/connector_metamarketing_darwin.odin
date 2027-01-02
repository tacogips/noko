package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import store "../../connectors/intentstore"
import meta "../../connectors/metamarketing"
import broker "../../connectors/metamarketing/broker"
import spec "../../connectors/metamarketing/spec"
import social "../../connectors/socialauth"
import secret "../../connectors/secret"
import effects "../../connectors/soceffects"
import transport "../../connectors/transport"

@(init, private = "file")
register_metamarketing_cli :: proc "contextless" () {
    connector_cli_add({spec.FAMILY, metamarketing_help, metamarketing_run})
}

@(private)
metamarketing_help :: proc(args: []string) -> (int, bool) {
    if len(args) < 3 || args[0] != spec.FAMILY {return 0, false}
    text: string
    switch args[1] {
    case "auth": text = social.Auth_Help
    case "broker": text = "broker --state-dir DIR --socket PATH --writer-uid UID\n"
    case "broker-install-decision":
        text = "broker-install-decision --state-dir DIR --writer-uid UID\n" +
               "Install a signed decision from private stdin as the broker owner.\n"
    case "catalog": text = "catalog list\n"
    case "health": text = "health\nReports local adapter availability.\n"
    case "version": text = "version\nReports the Meta Marketing schema version.\n"
    case: return 0, false
    }
    return help_write(text), true
}

@(private)
metamarketing_alias_help :: proc(tail: []string) -> (int, bool) {
    // Exact alias selectors render the canonical operation block.
    if len(tail) < 2 {return 0, false}
    end := len(tail)-1
    if len(tail) >= 3 && tail[end-1] == "--help" && tail[end] == "--operation" {end -= 1}
    if tail[end] != "--help" && tail[end] != "-h" {return 0, false}
    id, used := meta.select(tail[:end])
    if id == .Invalid || used != end || spec.resolve(tail[0]) != .Invalid {return 0, false}
    name := spec.get(id).name
    family, _, found := connector_social_route(spec.FAMILY)
    if !found {return connector_social_unavailable(), true}
    for row, i in family.social.operations {
        if row.name == name {
            return connector_social_blocks(family.social.operations[i:i+1]), true
        }
    }
    return connector_social_unavailable(), true
}

@(private)
metamarketing_run :: proc(args: []string) -> (int, bool) {
    if len(args) < 2 || args[0] != spec.FAMILY {return 0, false}
    argv := args[1:]
    switch argv[0] {
    case "auth": return metamarketing_auth(argv[1:]), true
    case "broker": return metamarketing_broker(argv[1:]), true
    case "broker-install-decision": return metamarketing_install_decision(argv[1:]), true
    case "catalog":
        if len(argv) != 2 || argv[1] != "list" {return 2, true}
        return metamarketing_catalog(), true
    case "health":
        if len(argv) != 1 {return 2, true}
        return help_write("{\"adapter\":\"ready\",\"remote\":\"unchecked\"}\n"), true
    case "version":
        if len(argv) != 1 {return 2, true}
        return help_write("{\"operationSchema\":1,\"offlinePlanSchema\":5,\"brokerSchema\":1}\n"), true
    }
    if meta.direct_apply(argv) {return metamarketing_exit(.Denied), true}
    command, parsed := meta.parse(argv)
    if !parsed {return service_error("noko: invalid Meta Marketing arguments\n", 2), true}
    if command.mode == .Saved_Preview {
        return metamarketing_snapshot(command), true
    }
    if command.mode == .Offline {return metamarketing_offline(command), true}
    if command.mode == .Reconcile {return metamarketing_review(command.review), true}
    return metamarketing_invoke(command), true
}

@(private = "file")
metamarketing_catalog :: proc() -> int {
    rows := spec.ROWS
    data, err := json.marshal(rows[:])
    if err != nil {return 1}
    defer delete(data)
    if code := help_write(string(data)); code != 0 {return code}
    return help_write("\n")
}

@(private)
Meta_Marketing_Local :: struct {
    app, base, effects_dir, anchor_dir, files_dir: posix.FD,
    device, inode: u64,
    home: string,
    store: auth.Store,
    store_open: bool,
    open_exit: int,
    account: social.Env,
    journal: meta.Journal,
    key: meta.Digest,
    host: meta.Host,
}

@(private)
metamarketing_local_open :: proc(local: ^Meta_Marketing_Local, accounts, file_access, mutation: bool,
                                 a: mem.Allocator) -> bool {
    local^ = {app = -1, base = -1, effects_dir = -1, anchor_dir = -1, files_dir = -1, open_exit = 1}
    home := os.get_env("HOME", a)
    opened, status := approot.open(home, .App, false)
    if status != .Ready {
        if status != .IO {local.open_exit = 3}
        return false
    }
    local.app, local.home = posix.FD(opened), home
    info: posix.stat_t
    if !store.private_directory(local.app) || posix.fstat(local.app, &info) != .OK {return false}
    local.device, local.inode = u64(info.st_dev), u64(info.st_ino)
    root_storage: [approot.MAX_PATH]u8
    root, located := approot.locate(home, .App, root_storage[:])
    if !located {return false}
    local.account = {
        owner = fmt.aprintf("%d:%d:%d", u32(info.st_uid), local.device, local.inode, allocator = a),
        catalog = meta.catalog, scopes_allow = meta.scopes_allow, now = metamarketing_now,
        gate = {ctx = local, live = metamarketing_live, active = metamarketing_active,
                deadline = time.tick_add(time.tick_now(), 120*time.Second)},
    }
    if local.account.owner == "" {return false}
    local.host = {auth_env = &local.account, dir = -1, files = -1, cancel = &metamarketing_cancel}
    if accounts {
        path, err := strings.concatenate({root, "/credentials"}, a)
        if err != nil {return false}
        loaded, ready := auth.open(path, false)
        if ready != .Ok {
            if ready != .IO && ready != .Memory {local.open_exit = 3}
            return false
        }
        local.store, local.store_open = loaded, true
        local.account.store = &local.store
    }
    if !file_access && !mutation {return true}
    local.base = metamarketing_directory(local.app, "metamarketing")
    if local.base < 0 {return false}
    if file_access {
        local.files_dir = metamarketing_directory(local.base, "files")
        if local.files_dir < 0 {return false}
        file_root, allocated := strings.concatenate({root, "/metamarketing/files"}, a)
        if allocated != nil {return false}
        local.host.files, local.host.file_root = local.files_dir, file_root
    }
    if !mutation {return true}
    local.effects_dir = metamarketing_directory(local.base, "effects")
    local.anchor_dir = metamarketing_directory(local.base, "anchor")
    if local.effects_dir < 0 || local.anchor_dir < 0 ||
       !store.read(local.base, "effect-key", local.key[:]) || local.key == {} {return false}
    config, ok := metamarketing_private(local.base, "broker.json", 4096, a)
    if !ok {return false}
    root_node, valid := effects.decode_json(string(config), effects.json_bounds(4096), a)
    if valid != .Valid || root_node.kind != .Object || len(root_node.keys) != 2 {return false}
    socket, socket_ok := effects.json_member(root_node, "socket")
    uid, uid_ok := effects.json_member(root_node, "uid")
    if !socket_ok || socket.kind != .String || !uid_ok || uid.kind != .Number {return false}
    parsed_uid, parsed := strconv.parse_u64(uid.text, 10)
    if !parsed || parsed_uid > u64(max(u32)) || parsed_uid == u64(posix.geteuid()) {return false}
    local.journal = {dir = local.anchor_dir, client = {socket = socket.text, uid = u32(parsed_uid)}}
    local.host.dir, local.host.key, local.host.journal = local.effects_dir, &local.key, &local.journal
    return true
}

@(private = "file")
metamarketing_directory :: proc(parent: posix.FD, name: cstring) -> posix.FD {
    dir := posix.openat(parent, name, {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
    if dir >= 0 && !store.private_directory(dir) {posix.close(dir); return -1}
    return dir
}

@(private = "file")
metamarketing_private :: proc(parent: posix.FD, name: cstring, limit: int, a: mem.Allocator) -> ([]u8, bool) {
    fd := posix.openat(parent, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
    if fd < 0 {return nil, false}
    info: posix.stat_t
    ready := store.private_input_stat(fd, &info) && info.st_size > 0 && i64(info.st_size) <= i64(limit)
    bytes: []u8
    if ready {
        err: mem.Allocator_Error
        bytes, err = make([]u8, int(info.st_size), a)
        ready = err == nil && store.read_open(fd, bytes)
    }
    closed := posix.close(fd) == .OK
    if !ready || !closed {
        if bytes != nil {mem.zero_explicit(raw_data(bytes), len(bytes))}
        return nil, false
    }
    return bytes, true
}

@(private)
metamarketing_close :: proc(local: ^Meta_Marketing_Local) -> bool {
    if local.store_open {auth.close(&local.store)}
    ok := true
    for dir in ([?]posix.FD{local.files_dir, local.effects_dir, local.anchor_dir, local.base, local.app}) {
        if dir >= 0 && posix.close(dir) != .OK {ok = false}
    }
    mem.zero_explicit(raw_data(local.key[:]), len(local.key))
    local^ = {app = -1, base = -1, effects_dir = -1, anchor_dir = -1, files_dir = -1}
    return ok
}

@(private)
metamarketing_cancel: transport.Cancel

@(private)
metamarketing_signal :: proc "c" (_: posix.Signal) {transport.cancel(&metamarketing_cancel)}

@(private = "file")
metamarketing_active :: proc(_: rawptr) -> bool {return !transport.cancelled(&metamarketing_cancel)}

@(private = "file")
metamarketing_live :: proc(user: rawptr) -> bool {
    h := (^Meta_Marketing_Local)(user)
    if !metamarketing_active(user) {return false}
    fd, status := approot.open(h.home, .App, false)
    if status != .Ready {return false}
    info: posix.stat_t
    same := posix.fstat(posix.FD(fd), &info) == .OK &&
            u64(info.st_dev) == h.device && u64(info.st_ino) == h.inode
    return (posix.close(posix.FD(fd)) == .OK) && same
}

@(private = "file")
metamarketing_now :: proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())}

@(private = "file")
metamarketing_broker_config :: proc(args: []string, install: bool) -> (broker.Config, bool) {
    if len(args) != (4 if install else 6) {return {}, false}
    config: broker.Config
    uid_given := false
    for i := 0; i < len(args); i += 2 {
        value := args[i+1]
        if value == "" || strings.has_prefix(value, "--") {return {}, false}
        switch args[i] {
        case "--state-dir":
            if config.state_dir != "" {return {}, false}
            config.state_dir = value
        case "--socket":
            if install || config.socket != "" {return {}, false}
            config.socket = value
        case "--writer-uid":
            uid, ok := strconv.parse_u64(value, 10)
            if uid_given || !ok || uid > u64(max(u32)) || (install && !spec.numeric(value)) {return {}, false}
            config.writer_uid, uid_given = u32(uid), true
        case: return {}, false
        }
    }
    config.active = metamarketing_active
    return config, config.state_dir != "" && uid_given && (install || config.socket != "")
}

@(private = "file")
metamarketing_install_decision :: proc(args: []string) -> int {
    config, valid := metamarketing_broker_config(args, true)
    if !valid {return 2}
    // The extra byte distinguishes an exact 8192-byte packet at EOF
    // from a truncated prefix of an oversized packet.
    packet: [8193]u8
    used := 0
    for used < len(packet) {
        n := posix.read(0, raw_data(packet[used:]), uint(len(packet)-used))
        if n < 0 && posix.errno() == .EINTR {continue}
        if n < 0 {return 1}
        if n == 0 {break}
        used += int(n)
    }
    if used == 0 || used == len(packet) {return 1}
    if broker.install_decision(config, packet[:used]) {return 0}
    return service_error("noko: Meta Marketing broker decision refused\n", 1)
}

@(private = "file")
metamarketing_broker :: proc(args: []string) -> int {
    config, valid := metamarketing_broker_config(args, false)
    if !valid {return 2}
    old_int := posix.signal(.SIGINT, metamarketing_signal)
    old_term := posix.signal(.SIGTERM, metamarketing_signal)
    defer posix.signal(.SIGINT, old_int)
    defer posix.signal(.SIGTERM, old_term)
    if broker.serve(config) {return 0}
    return service_error("noko: Meta Marketing broker unavailable\n", 1)
}

@(private = "file")
metamarketing_local_publish :: proc(user: rawptr, request: effects.Authorization) -> bool {
    command := (^meta.Command)(user)
    return request.point == .Publish && request.access.family == .Meta_Marketing &&
           request.access.operation == u16(command.id) && request.file_path == command.output_grant &&
           command.output_grant != ""
}

@(private = "file")
metamarketing_offline :: proc(command: meta.Command) -> int {
    input, typed := command.operands.(spec.Offline)
    if !typed {return 2}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    local: Meta_Marketing_Local
    opened := metamarketing_local_open(&local, false, true, false, a)
    category: effects.Category = .Denied
    if opened {
        command := command
        ctx := effects.Context{user = &command, live = metamarketing_active, authorize = metamarketing_local_publish,
                               deadline = local.account.gate.deadline, dir = local.files_dir, cancel = &metamarketing_cancel}
        access := effects.Access{family = .Meta_Marketing, operation = u16(command.id),
                                 owner = meta.sha(local.account.owner), rights = meta.sha(command.output_grant),
                                 generation = meta.sha("noko.meta.offline.v1")}
        category = meta.publish_offline(&ctx, access, local.files_dir, input, metamarketing_now(nil), a)
    }
    if !metamarketing_close(&local) {return 1}
    if category == .Complete {return help_write("{\"ok\":true}\n")}
    return metamarketing_exit(category)
}

@(private = "file")
metamarketing_auth :: proc(args: []string) -> int {
    command, valid := social.parse_auth(.Meta_Marketing, args)
    if !valid {return 2}
    if command.verb == .Help {return help_write(social.Auth_Help)}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    local: Meta_Marketing_Local
    opened := metamarketing_local_open(&local, true, false, false, a)
    result, n := 3, 0
    buffer: [4096]u8
    if opened {
        verifier := meta.Provider{gate = &local.account.gate, cancel = &metamarketing_cancel}
        local.account.provider = meta.provider(&verifier)
        login := Meta_Marketing_Import{local = &local, allocator = a}
        result, n = social.run_auth(&local.account, .Meta_Marketing, args, buffer[:],
                                    metamarketing_private_login, &login)
    }
    if !metamarketing_close(&local) {return 1}
    if n > 0 && help_write(string(buffer[:n])) != 0 {return 1}
    return result
}

@(private)
metamarketing_exit :: proc(category: effects.Category) -> int {
    switch category {
    case .Complete: return 0
    case .Invalid: return 2
    case .Denied: return service_error("noko: Meta Marketing policy refused the operation\n", 3)
    case .Unknown: return service_error("noko: Meta Marketing delivery outcome unknown\n", 4)
    case .Pending, .Partial: return service_error("noko: Meta Marketing operation incomplete\n", 4)
    case .Rejected, .Unsent: return service_error("noko: Meta Marketing operation failed\n", 1)
    }
    return 1
}

@(private)
metamarketing_review_exit :: proc(result: effects.Review_Outcome) -> int {
    switch result.resolution {
    case .Verified_Effect:
        if result.out.durable && result.out.category == .Complete &&
           result.out.phase == 1 && result.out.confirmed == 1 {return 0}
    case .Verified_No_Effect:
        if result.out.durable && result.out.category == .Unsent &&
           result.out.phase == 1 && result.out.confirmed == 0 {return 0}
    case .None:
        if result.out.category != .Complete ||
           (result.out.durable && result.out.phase == 1 && result.out.confirmed == 1) {
            return metamarketing_exit(result.out.category)
        }
    }
    return metamarketing_exit(.Unknown)
}

@(private = "file")
metamarketing_review :: proc(review: meta.Plan_Review) -> int {
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    local: Meta_Marketing_Local
    opened := metamarketing_local_open(&local, true, true, true, a)
    if !opened {
        code := local.open_exit
        if !metamarketing_close(&local) {return 1}
        if code == 3 {return metamarketing_exit(.Denied)}
        return 1
    }
    buffer: [256]u8
    source := meta.broker_proof_source(&local.host)
    count, result := meta.review_plan(&local.host, review, source, buffer[:], a)
    if !metamarketing_close(&local) {return 1}
    if result.out.category == .Invalid || result.out.category == .Denied {
        return metamarketing_exit(result.out.category)
    }
    if count < 0 || count > len(buffer) {return 1}
    if count == 0 && (result.resolution != .None || result.out.category == .Complete) {return 1}
    if count > 0 && help_write(string(buffer[:count])) != 0 {return 1}
    return metamarketing_review_exit(result)
}

@(private = "file")
metamarketing_invoke :: proc(command: meta.Command) -> int {
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    max_output := spec.MAX_PAGE_BYTES+4096
    if input, read := command.operands.(spec.Read); read && command.id == .Graph_Collect {
        max_output = int(input.bounds.bytes)+4096
    }
    buffer, err := make([]u8, max_output, a)
    if err != nil {return 1}
    local: Meta_Marketing_Local
    opened := metamarketing_local_open(&local, true, command.id == .Plan_Apply, command.mode != .Read, a)
    result: effects.Outcome = {category = .Denied}
    count := 0
    if opened {count, result = meta.run(&local.host, command, {}, {}, buffer, a)}
    if !metamarketing_close(&local) {return 1}
    if count > 0 && help_write(string(buffer[:count])) != 0 {return 1}
    return metamarketing_exit(result.category)
}

@(private = "file")
Meta_Marketing_Import :: struct {
    local: ^Meta_Marketing_Local,
    allocator: mem.Allocator,
}

@(private = "file")
metamarketing_private_login :: proc(user: rawptr, profile: social.Profile, account: string) -> auth.Status {
    login := (^Meta_Marketing_Import)(user)
    if !auth.valid_name(account) || !social.gate_live(login.local.account.gate) {return .Invalid}
    base := metamarketing_directory(login.local.app, "metamarketing")
    if base < 0 {return .Unsafe}
    imports := metamarketing_directory(base, "imports")
    base_closed := posix.close(base) == .OK
    if imports < 0 || !base_closed {
        if imports >= 0 {posix.close(imports)}
        return .Unsafe
    }
    leaf: [256]u8
    copy(leaf[:], account)
    folder := metamarketing_directory(imports, cstring(&leaf[0]))
    imports_closed := posix.close(imports) == .OK
    if folder < 0 || !imports_closed {
        if folder >= 0 {posix.close(folder)}
        return .Unsafe
    }
    policy, policy_ok := metamarketing_private(folder, "policy", social.POLICY_BYTES, login.allocator)
    expiry, expiry_ok := metamarketing_private(folder, "expires-at", 32, login.allocator)
    credential, credential_ok := metamarketing_private(folder, "access", secret.MAX_BYTES, login.allocator)
    closed := posix.close(folder) == .OK
    defer if credential != nil {mem.zero_explicit(raw_data(credential), len(credential))}
    if !policy_ok || !expiry_ok || !credential_ok || !closed {return .Unsafe}
    expires, integer := strconv.parse_i64(strings.trim_space(string(expiry)), 10)
    if !integer || expires < 0 || !secret.visible(string(credential)) {return .Invalid}
    token, copied := secret.make_secret(string(credential))
    if !copied {return .Memory}
    defer secret.destroy(&token)
    return meta.import_account(&login.local.account, profile, account, string(policy), token, expires, login.allocator)
}
