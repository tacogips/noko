#+test
package metamarketing_broker

import "core:crypto/ed25519"
import "core:crypto/hash"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import store "../../intentstore"
import effects "../../soceffects"

@(private = "file")
fixture_frames :: proc(out: []u8, fields: ..[]u8) -> int {
    at := 0
    for data in fields {
        size := u64(len(data))
        for i in 0..<8 {out[at+i] = u8(size >> uint(8*i))}
        at += 8
        at += copy(out[at:], data)
    }
    return at
}

@(private = "file")
fixture_number :: proc(n: u64) -> (out: [8]u8) {
    for &byte, i in out {byte = u8(n >> uint(8*i))}
    return
}

@(private = "file")
fixture_hash :: proc(data: []u8) -> (digest: effects.Digest) {
    hash.hash(.SHA256, data, digest[:])
    return
}

@(private = "file")
fixture_attempt :: proc(out: []u8, attempt: effects.Attempt) -> int {
    a := attempt
    family, op, phase := fixture_number(8), fixture_number(24), fixture_number(1)
    return fixture_frames(out, transmute([]u8)string("noko.social.attempt.v1"), family[:], op[:], a.owner[:],
                          a.generation[:], a.intent[:], phase[:], a.launch[:], a.plan[:], a.wire[:], a.tag[:])
}

@(private = "file")
fixture_packet :: proc(out: []u8, b, audit: effects.Digest, a: effects.Attempt, status: string,
                        start, end: u64, key: ^ed25519.Private_Key) -> int {
    b, audit := b, audit
    issued, expires := fixture_number(start), fixture_number(end)
    encoded: [512]u8
    n := fixture_attempt(encoded[:], a)
    at := fixture_frames(out, transmute([]u8)string("noko.meta.decision.v1"), b[:], encoded[:n],
                         transmute([]u8)status, audit[:], issued[:], expires[:])
    ed25519.sign(key, out[:at], out[at:at+64])
    return at+64
}

@(private = "file")
Custody_Fixture :: struct {
    dir: posix.FD,
    path: string,
    uids: UIDs,
}

@(private = "file")
custody_rpc :: proc(user: rawptr, request: string, out: []u8) -> (int, bool) {
    f := (^Custody_Fixture)(user)
    pair: [2]posix.FD
    if posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &pair) != .OK {return 0, false}
    n, ok := 0, false
    if posix.shutdown(pair[0], .WR) == .OK {
        n, ok = handle_peer(f.dir, request, out, f.uids, f.path, pair[1],
                            time.tick_add(time.tick_now(), 5*time.Second))
    }
    closed := posix.close(pair[0]) == .OK
    return n, (posix.close(pair[1]) == .OK) && closed && ok
}

@(test)
meta_broker_signed_custody_and_conflict :: proc(t: ^testing.T) {
    tmp, found := os.lookup_env_alloc("TMPDIR", context.allocator)
    defer delete(tmp)
    if !testing.expect(t, found && len(tmp) > 0 && tmp[0] == '/') {return}
    path, err := os.make_directory_temp(tmp, "meta-broker-*", context.allocator)
    if !testing.expect(t, err == nil) {return}
    defer delete(path)
    defer testing.expect(t, os.remove_all(path) == nil)
    cpath, alloc := strings.clone_to_cstring(path, context.allocator)
    if !testing.expect(t, alloc == nil) {return}
    defer delete(cpath)
    // The broker requires exact owner-only permissions on its state directory.
    fixture_dir := posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
    if !testing.expect(t, fixture_dir >= 0) {return}
    mode_result := posix.fchmod(fixture_dir, {.IRUSR, .IWUSR, .IXUSR})
    close_result := posix.close(fixture_dir)
    mode_ok := testing.expect_value(t, mode_result, posix.result.OK)
    close_ok := testing.expect_value(t, close_result, posix.result.OK)
    if !mode_ok || !close_ok {return}
    canonical: [4096]u8
    root := posix.realpath(cpath, raw_data(canonical[:]))
    if !testing.expect(t, root != nil) {return}
    uid := u32(posix.geteuid())
    config := Config{state_dir = string(root), writer_uid = uid ~ 1}
    dir := open_dir(config.state_dir, uid, 0o40700)
    if !testing.expect(t, dir >= 0) {return}
    defer testing.expect(t, posix.close(dir) == .OK)
    for name in ([?]cstring{"audits", "decisions", "conflicts"}) {
        if !testing.expect(t, posix.mkdirat(dir, name, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
    }
    fixture := Custody_Fixture{dir, config.state_dir, {uid, config.writer_uid}}
    peer := Client{user = &fixture, fixture = custody_rpc}
    before, valid := head("1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef")
    if !testing.expect(t, valid && cas(peer, {}, before)) {return}

    key, wrong_key: ed25519.Private_Key
    seed, wrong_seed: [32]u8 = {0 = 7}, {0 = 19}
    if !testing.expect(t, ed25519.private_key_set_bytes(&key, seed[:]) &&
                          ed25519.private_key_set_bytes(&wrong_key, wrong_seed[:])) {return}
    defer ed25519.private_key_clear(&key)
    defer ed25519.private_key_clear(&wrong_key)
    pub: [32]u8
    ed25519.private_key_public_bytes(&key, pub[:])
    pin: [256]u8
    owner, writer := fixture_number(u64(uid)), fixture_number(u64(config.writer_uid))
    size := fixture_frames(pin[:], transmute([]u8)string("noko.meta.adjudicator.v1"), owner[:], writer[:],
                           transmute([]u8)string("plan.apply"), pub[:])
    b := fixture_hash(pin[:size])
    a := effects.Attempt{.Meta_Marketing, 24, {0 = 1}, {0 = 2}, {0 = 3}, 1, {},
                         {0 = 4}, {0 = 5}, {0 = 6}}
    if !testing.expect_value(t, lookup_decision(peer, a).status, effects.Decision_Status.Unavailable) {return}
    if !testing.expect(t, store.create_once(dir, "adjudicator.v1", pin[:size]) == .Durable) {return}
    want_a: [512]u8
    encoded_size := fixture_attempt(want_a[:], a)
    got_a: [effects.ATTEMPT_BYTES]u8
    n_a, ok := effects.attempt_encode(got_a[:], a)
    if !testing.expect(t, ok && string(got_a[:n_a]) == string(want_a[:encoded_size])) {return}
    d := fixture_hash(want_a[:encoded_size])
    testing.expect_value(t, effects.attempt_digest(a), d)
    testing.expect_value(t, lookup_decision(peer, a), effects.Decision{status = .Pending, attempt = d})

    audit_bytes := transmute([]u8)string("synthetic independent audit")
    u := fixture_hash(audit_bytes)
    audit_name: [65]u8
    digest_text(u, audit_name[:])
    leaf := cstring(&audit_name[0])
    now := u64(time.time_to_unix(time.now()))
    packet: [MAX_FRAME]u8
    n := fixture_packet(packet[:], b, u, a, "effect", now, now+300, &key)
    testing.expect(t, !install_decision(config, packet[:n]))
    audits, state := open_child(dir, "audits")
    if !testing.expect(t, state == .Valid) {return}
    defer testing.expect(t, posix.close(audits) == .OK)
    if !testing.expect(t, store.create_once(audits, leaf, audit_bytes) == .Durable) {return}
    wrong_uid := config
    wrong_uid.writer_uid = uid
    testing.expect(t, !install_decision(wrong_uid, packet[:n]))
    wrong_uid.writer_uid = config.writer_uid ~ 2
    testing.expect(t, !install_decision(wrong_uid, packet[:n]))
    bad: [MAX_FRAME]u8
    bad_n := fixture_packet(bad[:], b, u, a, "effect", now, now+300, &wrong_key)
    testing.expect(t, !install_decision(config, bad[:bad_n]))
    bad_n = fixture_packet(bad[:], b, u, a, "effect", now, now+301, &key)
    testing.expect(t, !install_decision(config, bad[:bad_n]))
    bad_n = fixture_packet(bad[:], b, u, a, "effect", now-300, now, &key)
    testing.expect(t, !install_decision(config, bad[:bad_n]))
    testing.expect(t, !install_decision(config, packet[:n+1]))
    if !testing.expect(t, install_decision(config, packet[:n]) && install_decision(config, packet[:n])) {return}
    e: [256]u8
    m := fixture_frames(e[:], transmute([]u8)string("noko.meta.evidence.v1"), d[:],
                         transmute([]u8)string("effect"), u[:])
    testing.expect_value(t, lookup_decision(peer, a), effects.Decision{.Effect, d, fixture_hash(e[:m]), u})

    // The consumed packet is kept intact when a second valid submission conflicts.
    bad_n = fixture_packet(bad[:], b, u, a, "noEffect", now, now+300, &key)
    testing.expect(t, !install_decision(config, bad[:bad_n]))
    testing.expect(t, !install_decision(config, packet[:n]))
    testing.expect_value(t, lookup_decision(peer, a).status, effects.Decision_Status.Unavailable)

    a.intent[0], a.launch[0] = 23, 42
    n = fixture_packet(packet[:], b, u, a, "noEffect", now, now+300, &key)
    if !testing.expect(t, install_decision(config, packet[:n])) {return}
    testing.expect_value(t, lookup_decision(peer, a).status, effects.Decision_Status.No_Effect)
    lock := store.lock_private(dir, ".head.lock")
    if !testing.expect(t, lock >= 0) {return}
    expired := lookup_locked(dir, fixture.uids, effects.attempt_digest(a), i64(now+300),
                             time.tick_add(time.tick_now(), 5*time.Second), context.allocator)
    testing.expect(t, posix.close(lock) == .OK)
    testing.expect_value(t, expired.status, effects.Decision_Status.Unavailable)
    if !testing.expect(t, posix.unlinkat(audits, leaf, {}) == .OK &&
                          store.create_once(audits, leaf, transmute([]u8)string("substituted audit")) == .Durable) {return}
    testing.expect_value(t, lookup_decision(peer, a).status, effects.Decision_Status.Unavailable)
    after, reopened := read_head(peer)
    testing.expect(t, reopened && before == after)
    output: [MAX_FRAME]u8
    _, duplicate := custody_rpc(&fixture,
        `{"schema":1,"operation":"lookupDecision","claimDigest":"00","claimDigest":"00"}`, output[:])
    testing.expect(t, !duplicate)
}

@(test)
meta_broker_rejects_frame_bounds_and_trailing_bytes :: proc(t: ^testing.T) {
    for size in ([?]u32{0, 1, 8193}) {
        pair: [2]posix.FD
        if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &pair) == .OK) {return}
        word := [4]u8{u8(size>>24), u8(size>>16), u8(size>>8), u8(size)}
        deadline := time.tick_add(time.tick_now(), 5*time.Second)
        writable := transfer(pair[0], word[:], true, deadline)
        if size == 1 {
            payload: [2]u8 = {'x', 'y'}
            writable = writable && transfer(pair[0], payload[:], true, deadline)
        }
        sent := posix.shutdown(pair[0], .WR) == .OK && writable
        if sent {
            out: [MAX_FRAME]u8
            n, read := frame_read(pair[1], out[:], deadline)
            if size == 1 {
                testing.expect(t, read && n == 1 && out[0] == 'x' && !frame_eof(pair[1], deadline))
            } else {
                testing.expect(t, !read && n == 0)
            }
        }
        testing.expect(t, sent)
        testing.expect(t, posix.close(pair[0]) == .OK)
        testing.expect(t, posix.close(pair[1]) == .OK)
    }
}
