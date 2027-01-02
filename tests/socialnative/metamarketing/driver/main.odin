// External consumer. The resolver and broker peer are explicit fixture
// capabilities. Every operation uses the production parser and family host.
package main

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../../../odin/connectors/auth"
import meta "../../../../odin/connectors/metamarketing"
import broker "../../../../odin/connectors/metamarketing/broker"
import spec "../../../../odin/connectors/metamarketing/spec"
import store "../../../../odin/connectors/intentstore"
import registry "../../../../odin/connectors/registry"
import secret "../../../../odin/connectors/secret"
import social "../../../../odin/connectors/socialauth"
import effects "../../../../odin/connectors/soceffects"
import transport "../../../../odin/connectors/transport"

Fixture :: struct {
    broker_dir: posix.FD,
    fault: string,
    now: i64,
}

fail :: proc(message: string) -> ! {
    fmt.eprintln(message)
    os.exit(1)
}

fixture_live :: proc(_: rawptr) -> bool {return true}
fixture_now :: proc(user: rawptr) -> i64 {return (^Fixture)(user).now}

fixture_peer :: proc(user: rawptr, request: string, out: []u8) -> (int, bool) {
    f := (^Fixture)(user)
    if f.fault == "no-broker" {return 0, false}
    return broker.handle(f.broker_dir, request, out)
}

journal_cut :: proc(user: rawptr, cut: meta.Journal_Cut) -> bool {
    fault := (^Fixture)(user).fault
    return !(fault == "pending-synced" && cut == .Pending_Synced ||
             fault == "pending-claimed" && cut == .Pending_Claimed ||
             fault == "record-installed" && cut == .Record_Installed ||
             fault == "head-installed" && cut == .Head_Installed ||
             fault == "head-committed" && cut == .Head_Committed)
}

effect_cut :: proc(user: rawptr, cut: effects.Fault, _: u32) -> bool {
    fault := (^Fixture)(user).fault
    return !(fault == "claimed" && cut == .After_Phase_Claim ||
             fault == "accepted" && cut == .After_Wire ||
             fault == "receipt" && cut == .After_Receipt)
}

open_dir :: proc(root: posix.FD, name: cstring) -> posix.FD {
    fd := posix.openat(root, name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
    if fd < 0 {fail("fixture directory")}
    return fd
}

seed :: proc(env: ^social.Env, file_root: string) {
    token, copied := secret.make_secret("synthetic-token")
    if !copied {fail("fixture credential")}
    defer secret.destroy(&token)
    env.provider.verify = proc(_: rawptr, wanted: social.Identity, kind: social.Credential_Kind,
                               received: secret.Secret, expiry: i64) -> bool {
        return wanted.issuer == spec.ORIGIN && wanted.subject == "123" && wanted.client == "456" &&
               kind == .Bearer && secret.expose(received) == "synthetic-token" && expiry == 0
    }
    // The policy encoder requires bytewise lexical order.
    targets := []string{"", "123", "act_123/456", "act_123/campaigns", "me/adaccounts"}
    roots := []string{"", file_root}
    for role in ([?]spec.Role{.Reader, .Writer, .Deleter}) {
        alias := "fr" if role == .Reader else "fw" if role == .Writer else "fd"
        scopes := "ads_read" if role == .Reader else "ads_management"
        rights: [16]social.Right
        n := 0
        for id in ([?]spec.ID{.Campaigns_List, .Campaign_Delete, .Campaign_Create,
                              .Accounts_List, .Graph_Collect, .Graph_Get, .Plan_Apply,
                              .Ad_Set_Delete, .Ad_Delete, .Creative_Delete, .Generic_Delete,
                              spec.resolve("plan.reconcile")}) {
            row := spec.get(id)
            if row.role != role {continue}
            // Keep the insertion order lexical for the canonical policy.
            j := n
            for j > 0 && rights[j-1].name > row.name {
                rights[j] = rights[j-1]
                j -= 1
            }
            rights[j] = {social.Operation(id), row.name}
            n += 1
        }
        p := social.Policy{version = 1, profile = meta.profile(role), origin = .Facebook, credential = .Bearer,
            account = alias, owner = env.owner, issuer = spec.ORIGIN, subject = "123", client = "456",
            scopes = scopes, rights = rights[:n], targets = targets, roots = roots,
            limits = {request_bytes = spec.MAX_PLAN_BYTES, response_bytes = spec.MAX_COLLECT_BYTES,
                      file_bytes = spec.MAX_PLAN_BYTES, requests = 3000, seconds = 120}}
        _, status := social.login(env, p, {subject = "123", scopes = scopes, client_id = "456", access = token}, {})
        if status != .Ok {fail(fmt.tprintf("fixture login for %s: %v", alias, status))}
    }
}

// The cross-UID probe gives this seeder only the synthetic app directory.
// Its owner string matches the production CLI's pinned app identity.
seed_shipping :: proc(argv: []string) {
    if len(argv) != 2 || !strings.has_suffix(argv[1], "/.noko/nokoapp") {
        fail("expected private fixture app directory")
    }
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    path, path_error := strings.clone_to_cstring(argv[1], a)
    if path_error != nil {fail("fixture app path")}
    fd := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
    if fd < 0 {fail("open fixture app")}
    defer if posix.close(fd) != .OK {fail("close fixture app")}
    owner_buffer: [100]u8
    owner := shipping_owner(fd, owner_buffer[:])
    credential_root, credential_err := strings.concatenate({argv[1], "/credentials"}, a)
    files, file_err := strings.concatenate({argv[1], "/metamarketing/files"}, a)
    if credential_err != nil || file_err != nil {fail("fixture app children")}
    database, opened := auth.open(credential_root, true)
    if opened != .Ok {fail("fixture shipping store")}
    defer auth.close(&database)
    clock := Fixture{now = time.time_to_unix(time.now())}
    env := social.Env{store = &database, owner = owner, catalog = meta.catalog, scopes_allow = meta.scopes_allow,
        now = fixture_now, clock_ctx = &clock,
        gate = {live = fixture_live, active = fixture_live, deadline = time.tick_add(time.tick_now(), 10*time.Second)}}
    seed(&env, files)
}

shipping_owner :: proc(fd: posix.FD, buffer: []u8) -> string {
    info: posix.stat_t
    if posix.fstat(fd, &info) != .OK || info.st_uid != posix.geteuid() ||
       u32(transmute(posix._mode_t)info.st_mode) != 0o40700 {
        fail("fixture app custody")
    }
    return fmt.bprintf(buffer, "%d:%d:%d", u32(info.st_uid), u64(info.st_dev), u64(info.st_ino))
}

main :: proc() {
    if len(os.args) < 2 {fail("fixture arguments")}
    if os.args[1] == "seed-shipping" {seed_shipping(os.args[1:]); return}
    if os.args[1] == "discover" {
        family, known := registry.find(spec.FAMILY)
        if !known || family.social == nil || len(family.operations) != len(family.social.operations) {fail("registration")}
        for op, i in family.operations {
            row := family.social.operations[i]
            if row.name != op.id || row.id != fmt.tprintf("noko.connector.meta-marketing.%s", op.id) {
                fail("discovery identity")
            }
            fmt.println(op.id)
        }
        return
    }
    if len(os.args) < 6 {fail("fixture arguments")}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    root_name, name_ok := strings.clone_to_cstring(os.args[1], a)
    if name_ok != nil {fail("fixture root")}
    root := posix.open(root_name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
    if root < 0 {fail("fixture root")}
    defer if posix.close(root) != .OK {fail("close fixture")}
    effects_dir := open_dir(root, "effects")
    defer if posix.close(effects_dir) != .OK {fail("close effects")}
    anchor := open_dir(root, "anchor")
    defer if posix.close(anchor) != .OK {fail("close anchor")}
    shipping := os.args[5] == "dispatch-shipping"
    broker_dir := posix.FD(-1) if shipping else open_dir(root, "broker")
    defer if broker_dir >= 0 && posix.close(broker_dir) != .OK {fail("close broker")}
    files := open_dir(root, "files")
    defer if posix.close(files) != .OK {fail("close files")}
    owner_buffer: [100]u8
    owner := "fixture-owner"
    credentials_parent := os.args[1]
    app_dir := posix.FD(-1)
    defer if app_dir >= 0 && posix.close(app_dir) != .OK {fail("close fixture app")}
    if shipping {
        suffix :: "/metamarketing"
        if !strings.has_suffix(os.args[1], "/.noko/nokoapp"+suffix) || len(os.args) < 9 {
            fail("shipping fixture coordinates")
        }
        credentials_parent = os.args[1][:len(os.args[1])-len(suffix)]
        app_dir = open_dir(root, "..")
        owner = shipping_owner(app_dir, owner_buffer[:])
    }
    credential_root, c_error := strings.concatenate({credentials_parent, "/credentials"}, a)
    file_root, f_error := strings.concatenate({os.args[1], "/files"}, a)
    if c_error != nil || f_error != nil {fail("fixture paths")}
    fixture := Fixture{broker_dir = broker_dir, fault = os.args[4], now = 1000}
    if shipping {fixture.now = time.time_to_unix(time.now())}
    if fixture.fault == "expired" {fixture.now += 300}
    if fixture.fault == "rollback" {fixture.now -= 1}
    if fixture.fault == "plan-age-900" {fixture.now += 900}
    if fixture.fault == "plan-age-901" {fixture.now += 901}
    account_store, opened := auth.open(credential_root, os.args[5] == "seed")
    if opened != .Ok {fail("fixture store")}
    defer auth.close(&account_store)
    env := social.Env{store = &account_store, owner = owner,
                      catalog = meta.catalog, scopes_allow = meta.scopes_allow,
                      now = fixture_now, clock_ctx = &fixture,
                      gate = {live = fixture_live, active = fixture_live,
                              deadline = time.tick_add(time.tick_now(), 10*time.Second)}}
    if os.args[5] == "seed" {seed(&env, file_root); return}
    if os.args[5] == "broker-check" {
        missing, read := broker.read_head({user = &fixture, fixture = fixture_peer})
        if !read || missing != {} {fail("initial broker head")}
        peer := broker.Client{user = &fixture, fixture = fixture_peer}
        first, first_ok := broker.head("1111111111111111111111111111111111111111111111111111111111111111")
        next, next_ok := broker.head("2222222222222222222222222222222222222222222222222222222222222222")
        if !first_ok || !next_ok || !broker.cas(peer, {}, first) || broker.cas(peer, {}, next) ||
           !broker.cas(peer, first, next) {fail("broker CAS")}
        found, reopened := broker.read_head(peer)
        if !reopened || found != next ||
           broker.peer_allowed(10, 11, 12) || broker.peer_allowed(10, 10, 10) ||
           !broker.peer_allowed(10, 11, 11) {fail("broker persistence or peer")}
        fmt.println("broker verified")
        return
    }

    proof := os.args[5] == "proof"
    media := os.args[5] == "media-preview"
    argv := os.args[8:] if shipping else os.args[5:]
    command, parsed := meta.parse(argv)
    if !proof && !media && !parsed {fmt.println("Invalid"); return}
    if shipping && command.id != .Plan_Apply {fail("shipping fixture only dispatches plan.apply")}
    port, valid := strconv.parse_uint(os.args[3], 10)
    if !valid || port == 0 || port > uint(max(u16)) {fail("fixture port")}
    ca, err := os.read_entire_file(os.args[2], a)
    if err != nil {fail("fixture CA")}
    roots: cert_store.Store
    cert_store.init(&roots)
    defer cert_store.destroy(&roots)
    if cert_store.append_pem(&roots, ca) != nil {fail("fixture trust")}
    grants := [1]transport.Test_Grant{{host = "graph.facebook.com", address = {127, 0, 0, 1}, port = u16(port)}}
    // The test transport rejects an invalid endpoint before opening a client.
    // This makes an authenticated Unsent receipt without a network attempt.
    if shipping && fixture.fault == "exchange-refused" {grants[0].port = 0}
    setup := transport.Test_Setup{grants = grants[:], roots = &roots,
        resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
    journal := meta.Journal{dir = anchor, client = {user = &fixture, fixture = fixture_peer},
                           user = &fixture, fault = journal_cut}
    digest := meta.sha("meta-fixture-key")
    defer mem.zero_explicit(&digest, size_of(digest))
    if shipping {
        uid, valid_uid := strconv.parse_u64(os.args[7], 10)
        if !valid_uid || uid == 0 || uid > u64(max(u32)) || u32(uid) == u32(posix.geteuid()) ||
           !store.read(root, "effect-key", digest[:]) || digest == {} {
            fail("shipping fixture broker custody")
        }
        journal.client = {socket = os.args[6], uid = u32(uid)}
    }
    host := meta.Host{auth_env = &env, journal = &journal, dir = effects_dir, files = files,
                      file_root = file_root, key = &digest, test = &setup,
                      effect_fault = effect_cut, fault_user = &fixture}
    out: [64*1024]u8
    if media {
        ctx := effects.Context{dir = effects_dir, deadline = env.gate.deadline, live = fixture_live,
            authorize = proc(_: rawptr, request: effects.Authorization) -> bool {
                return request.point == .Read && request.file_path == "media" &&
                       request.access.operation == u16(spec.ID.Campaign_Create)
            }}
        access := effects.Access{.Meta_Marketing, u16(spec.ID.Campaign_Create),
                                 meta.sha("owner"), meta.sha("right"), meta.sha("generation")}
        preview, ready := meta.preview_upload(&ctx, access, files, .Campaign_Create,
            {target_account = "act_123", body = `{"status":"PAUSED"}`}, "media", 100_000, a)
        if ready != .Complete || preview.operands == {} {fail("media preview")}
        reader: meta.Checked_Upload
        if meta.open_upload(&ctx, access, files, preview.file, &reader, a) != .Complete {
            fail("open checked media")
        }
        defer if !meta.upload_close(&reader) {fail("close checked media")}
        n, ok := meta.upload_read(&ctx, access, &reader, out[:])
        if n != len(out) || !ok {fail("media first chunk")}
        if fixture.fault == "grow" {
            fd := posix.openat(files, "media", {.APPEND, .WRONLY, .NOFOLLOW})
            if fd < 0 {fail("open replaced media")}
            byte: u8 = 'x'
            sent := posix.write(fd, &byte, 1)
            closed := posix.close(fd) == .OK
            if sent != 1 || !closed {fail("change media")}
        }
        n, ok = meta.upload_read(&ctx, access, &reader, out[:])
        if fixture.fault == "grow" {
            if n != 0 || ok {fail("media change accepted")}
        } else if n != 1 || !ok {fail("media final chunk")}
        fmt.println("media preview verified")
        return
    }
    if proof {
        intent: effects.Intent_ID
        if len(os.args) != 7 || !meta.unhex(os.args[6], intent[:]) {fail("fixture proof intent")}
        request := meta.Reconcile_Request{operation = .Campaign_Delete, account = "fd",
            grant = "ads.campaign.delete", intent = intent, reader_account = "fr",
            reader_grant = "graph.get", version = "v25.0", object = "123"}
        count, outcome := meta.reconcile(&host, request, {match = fixture_proof}, out[:], a)
        fmt.println(outcome.category)
        if count != 0 {fmt.print(string(out[:count]))}
        return
    }
    if command.mode == .Offline {
        v, typed := command.operands.(spec.Offline)
        if !typed {fail("fixture offline plan")}
        ctx := effects.Context{user = &command, dir = files, deadline = env.gate.deadline, live = fixture_live}
        ctx.authorize = proc(user: rawptr, request: effects.Authorization) -> bool {
            c := (^meta.Command)(user)
            return request.point == .Publish && request.access.operation == u16(c.id) &&
                   request.file_path == c.output_grant
        }
        access := effects.Access{.Meta_Marketing, u16(command.id), meta.sha("fixture-owner"),
                                 meta.sha("fixture-file-grant"), meta.sha("fixture-offline")}
        fmt.println(meta.publish_offline(&ctx, access, files, v, fixture.now, a))
        return
    }
    n, result := meta.run(&host, command, {}, {}, out[:], a)
    fmt.println(result.category)
    if n != 0 {fmt.print(string(out[:n]))}
}

fixture_proof :: proc(_: rawptr, original: ^effects.Outcome, response: ^effects.Response, a: mem.Allocator) ->
                      (effects.Verified_Verdict, effects.Receipt) {
    result, valid := effects.decode_json(string(response.body), effects.json_bounds(4096), a)
    if valid != .Valid || result.kind != .Object || len(result.keys) != 4 {return .Pending, {}}
    intent, has_intent := effects.json_member(result, "intent")
    object, has_object := effects.json_member(result, "id")
    phase, has_phase := effects.json_member(result, "phase")
    proof, has_proof := effects.json_member(result, "verified")
    encoded: [32]u8
    if !has_intent || intent.kind != .String || intent.text != meta.hex(original.intent[:], encoded[:]) ||
       !has_object || object.kind != .String || object.text != "123" ||
       !has_phase || phase.kind != .Number || phase.text != "1" || original.phase != 1 ||
       !has_proof || proof.kind != .String {return .Pending, {}}
    receipt := effects.Receipt{correlation = object.text, evidence = meta.sha(string(response.body))}
    switch proof.text {
    case "effect": return .Effect, receipt
    case "no-effect": return .No_Effect, receipt
    }
    return .Pending, {}
}
