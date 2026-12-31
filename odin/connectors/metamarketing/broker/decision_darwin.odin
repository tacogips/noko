package metamarketing_broker

import "core:crypto/ed25519"
import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:time"
import store "../../intentstore"
import effects "../../soceffects"
import spec "../spec"

@(private)
UIDs :: struct {owner, writer: u32}

@(private)
Decision_File :: struct {
    decision: effects.Decision,
    issued, expires: u64,
}

@(private)
Read_State :: enum {Invalid, Missing, Valid}

@(private)
PIN_DOMAIN :: "noko.meta.adjudicator.v1"
@(private)
DECISION_DOMAIN :: "noko.meta.decision.v1"
@(private)
AUDIT_LIMIT :: 1024 * 1024

@(private)
digest_text :: proc(digest: effects.Digest, out: []u8) -> string {
    for byte, i in digest {
        digits := "0123456789abcdef"
        out[2*i], out[2*i+1] = digits[byte>>4], digits[byte&15]
    }
    return string(out[:64])
}

@(private)
parse_digest :: proc(text: string) -> (effects.Digest, bool) {
    digest: effects.Digest
    if len(text) != 64 {return {}, false}
    for byte, i in transmute([]u8)text {
        b := byte
        switch b {
        case '0'..='9': b -= '0'
        case 'a'..='f': b = b-'a'+10
        case: return {}, false
        }
        digest[i/2] |= b << uint(4*(1-i%2))
    }
    return digest, digest != {}
}

@(private)
digest_bytes :: proc(bytes: []u8) -> (digest: effects.Digest) {
    hash.hash(.SHA256, bytes, digest[:])
    return
}

@(private)
read_u64 :: proc(bytes: []u8) -> (u64, bool) {
    if len(bytes) != 8 {return 0, false}
    value: u64le
    copy((cast(^[8]u8)&value)[:], bytes)
    return u64(value), true
}

@(private)
field :: proc(rest: ^[]u8, size: int) -> ([]u8, bool) {
    if len(rest^) < 8 {return nil, false}
    count, _ := read_u64(rest^[:8])
    if count > u64(len(rest^)-8) || (size >= 0 && count != u64(size)) {return nil, false}
    end := 8+int(count)
    value := rest^[8:end]
    rest^ = rest^[end:]
    return value, true
}

@(private)
meta_attempt :: proc(a: effects.Attempt) -> bool {
    return a.family == .Meta_Marketing && a.operation == u16(spec.ID.Plan_Apply) && a.ordinal == 1
}

// The stable name, open descriptor, owner, metadata and size must describe
// the same private entry throughout the read. Missing is distinct from damage.
@(private)
read_custody :: proc(dir: posix.FD, leaf: cstring, out: []u8, sync := false) -> (int, Read_State) {
    if !store.private_directory(dir) {return 0, .Invalid}
    fd := posix.openat(dir, leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
    if fd < 0 {return 0, .Missing if posix.errno() == .ENOENT else .Invalid}
    before, after, named: posix.stat_t
    n := 0
    ok := store.private_input_stat(fd, &before) && before.st_size > 0 && i64(before.st_size) <= i64(len(out))
    if ok {
        n = int(before.st_size)
        ok = store.read_open(fd, out[:n]) && (!sync || store.sync_payload(fd)) &&
             store.private_input_stat(fd, &after) &&
             posix.fstatat(dir, leaf, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
             same_file(before, after) && same_file(after, named)
    }
    closed := posix.close(fd) == .OK
    if !ok || !closed || (sync && posix.fsync(dir) != .OK) {return 0, .Invalid}
    return n, .Valid
}

@(private)
same_inode :: proc(a, b: posix.stat_t) -> bool {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_uid == b.st_uid && a.st_mode == b.st_mode
}

@(private)
same_file :: proc(a, b: posix.stat_t) -> bool {
    return same_inode(a, b) && a.st_size == b.st_size && a.st_nlink == b.st_nlink &&
           a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private)
open_child :: proc(dir: posix.FD, leaf: cstring) -> (posix.FD, Read_State) {
    fd := posix.openat(dir, leaf, {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
    if fd < 0 {return -1, .Missing if posix.errno() == .ENOENT else .Invalid}
    if child_current(dir, leaf, fd) {return fd, .Valid}
    posix.close(fd)
    return -1, .Invalid
}

@(private)
child_current :: proc(dir: posix.FD, leaf: cstring, fd: posix.FD) -> bool {
    opened, named: posix.stat_t
    return store.private_directory(dir) && store.private_directory(fd) &&
           posix.fstat(fd, &opened) == .OK &&
           posix.fstatat(dir, leaf, &named, {.SYMLINK_NOFOLLOW}) == .OK && same_inode(opened, named)
}

@(private)
load_pin :: proc(dir: posix.FD, uids: UIDs, key: ^ed25519.Public_Key) -> (result: effects.Digest, ok: bool) {
    if uids.owner != u32(posix.geteuid()) || uids.owner == uids.writer {return {}, false}
    bytes: [256]u8
    count, state := read_custody(dir, "adjudicator.v1", bytes[:])
    if state != .Valid {return {}, false}
    rest := bytes[:count]
    domain := field(&rest, len(PIN_DOMAIN)) or_return
    owner := read_u64(field(&rest, 8) or_return) or_return
    writer := read_u64(field(&rest, 8) or_return) or_return
    op := field(&rest, len("plan.apply")) or_return
    public := field(&rest, 32) or_return
    if len(rest) != 0 || string(domain) != PIN_DOMAIN || string(op) != "plan.apply" ||
       owner != u64(uids.owner) || writer != u64(uids.writer) ||
       !ed25519.public_key_set_bytes(key, public) {return {}, false}
    return digest_bytes(bytes[:count]), true
}

@(private)
decision_current :: proc(record: Decision_File, now: i64) -> bool {
    return now > 0 && record.issued > 0 && record.issued <= u64(now) &&
           u64(now) < record.expires && record.expires-record.issued <= 300
}

@(private)
validate_decision :: proc(dir: posix.FD, uids: UIDs, data: []u8, now: i64,
                          deadline: time.Tick, a: mem.Allocator) -> (result: Decision_File, ok: bool) {
    if len(data) <= 64 || len(data) > MAX_FRAME || time.tick_diff(time.tick_now(), deadline) <= 0 {return {}, false}
    tuple := data[:len(data)-64]
    rest := tuple
    domain := field(&rest, len(DECISION_DOMAIN)) or_return
    pin := field(&rest, 32) or_return
    encoded := field(&rest, effects.ATTEMPT_BYTES) or_return
    status := field(&rest, -1) or_return
    audit := field(&rest, 32) or_return
    issued := read_u64(field(&rest, 8) or_return) or_return
    expires := read_u64(field(&rest, 8) or_return) or_return
    if len(rest) != 0 || string(domain) != DECISION_DOMAIN {return {}, false}
    record := Decision_File{issued = issued, expires = expires}
    switch string(status) {
    case "effect": record.decision.status = .Effect
    case "noEffect": record.decision.status = .No_Effect
    case: return {}, false
    }
    attempt := effects.attempt_decode(encoded) or_return
    if !meta_attempt(attempt) || !decision_current(record, now) {return {}, false}
    record.decision.attempt = effects.attempt_digest(attempt)
    copy(record.decision.audit[:], audit)
    record.decision.evidence = effects.decision_evidence(record.decision.attempt, record.decision.status, record.decision.audit)
    key: ed25519.Public_Key
    binding := load_pin(dir, uids, &key) or_return
    if record.decision.evidence == {} || string(pin) != string(binding[:]) || !ed25519.verify(&key, tuple, data[len(tuple):]) {
        return {}, false
    }
    bytes, err := make([]u8, AUDIT_LIMIT, a)
    if err != nil {return {}, false}
    defer delete(bytes, a)
    audits, state := open_child(dir, "audits")
    if state != .Valid {return {}, false}
    name: [65]u8
    digest_text(record.decision.audit, name[:])
    n, audit_state := read_custody(audits, cstring(&name[0]), bytes[:])
    matched := audit_state == .Valid && digest_bytes(bytes[:n]) == record.decision.audit &&
               child_current(dir, "audits", audits)
    closed := posix.close(audits) == .OK
    if !matched || !closed || time.tick_diff(time.tick_now(), deadline) <= 0 {return {}, false}
    again := load_pin(dir, uids, &key) or_return
    return record, again == binding
}

@(private)
decision_dirs :: proc(dir: posix.FD) -> (posix.FD, posix.FD, bool) {
    decisions, state := open_child(dir, "decisions")
    if state != .Valid {return -1, -1, false}
    conflicts, other := open_child(dir, "conflicts")
    if other == .Valid {return decisions, conflicts, true}
    posix.close(decisions)
    return -1, -1, false
}

@(private)
close_decision_dirs :: proc(decisions, conflicts: posix.FD) -> bool {
    closed := posix.close(decisions) == .OK
    return (posix.close(conflicts) == .OK) && closed
}

@(private)
no_conflict :: proc(dir: posix.FD, leaf: cstring) -> bool {
    info: posix.stat_t
    return posix.fstatat(dir, leaf, &info, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

@(private)
lookup_locked :: proc(dir: posix.FD, uids: UIDs, digest: effects.Digest, now: i64,
                      deadline: time.Tick, a: mem.Allocator, wall_clock := false) -> effects.Decision {
    absent := effects.Decision{status = .Unavailable, attempt = digest}
    key: ed25519.Public_Key
    binding, pinned := load_pin(dir, uids, &key)
    if !pinned {return absent}
    decisions, conflicts, opened := decision_dirs(dir)
    if !opened {return absent}
    name: [65]u8
    digest_text(digest, name[:])
    leaf := cstring(&name[0])
    candidate := absent
    if no_conflict(conflicts, leaf) {
        bytes: [MAX_FRAME]u8
        n, state := read_custody(decisions, leaf, bytes[:], true)
        if state == .Missing {
            candidate.status = .Pending
        } else if state == .Valid {
            record, valid := validate_decision(dir, uids, bytes[:n], now, deadline, a)
            if valid && record.decision.attempt == digest &&
               (!wall_clock || decision_current(record, time.time_to_unix(time.now()))) {
                candidate = record.decision
            }
        }
    }
    latest, stable := load_pin(dir, uids, &key)
    current := stable && latest == binding && no_conflict(conflicts, leaf) &&
               child_current(dir, "decisions", decisions) && child_current(dir, "conflicts", conflicts)
    return candidate if close_decision_dirs(decisions, conflicts) && current &&
                        time.tick_diff(time.tick_now(), deadline) > 0 else absent
}

// Validate and publish a borrowed decision packet under the owner's head lock.
install_decision :: proc(config: Config, data: []u8) -> bool {
    owner := u32(posix.geteuid())
    if config.socket != "" || config.writer_uid == owner || len(data) <= 64 || len(data) > MAX_FRAME {return false}
    dir := open_dir(config.state_dir, owner, 0o40700)
    if dir < 0 {return false}
    ok := install_open(dir, {owner, config.writer_uid}, data, time.time_to_unix(time.now()),
                       time.tick_add(time.tick_now(), 5*time.Second), config.state_dir, context.allocator)
    return (posix.close(dir) == .OK) && ok
}

@(private)
state_current :: proc(dir: posix.FD, path: string, owner: u32) -> bool {
    if path == "" {return store.private_directory(dir)}
    current := open_dir(path, owner, 0o40700)
    if current < 0 {return false}
    a, b: posix.stat_t
    same := posix.fstat(dir, &a) == .OK && posix.fstat(current, &b) == .OK && same_inode(a, b)
    return (posix.close(current) == .OK) && same
}

@(private)
install_open :: proc(dir: posix.FD, uids: UIDs, data: []u8, now: i64, deadline: time.Tick,
                     path: string, a: mem.Allocator) -> bool {
    if len(data) <= 64 || len(data) > MAX_FRAME || uids.owner != u32(posix.geteuid()) ||
       uids.owner == uids.writer {return false}
    lock := store.lock_private(dir, ".head.lock")
    if lock < 0 {return false}
    record, verified := validate_decision(dir, uids, data, now, deadline, a)
    ok := verified && install_locked(dir, uids.owner, record, data, now, deadline, path)
    return (posix.close(lock) == .OK) && ok
}

@(private)
install_locked :: proc(dir: posix.FD, owner: u32, record: Decision_File, data: []u8,
                       now: i64, deadline: time.Tick, path: string) -> bool {
    decisions, conflicts, opened := decision_dirs(dir)
    if !opened {return false}
    name: [65]u8
    digest := record.decision.attempt
    digest_text(digest, name[:])
    leaf := cstring(&name[0])
    ok := false
    if no_conflict(conflicts, leaf) && state_current(dir, path, owner) &&
       child_current(dir, "decisions", decisions) && child_current(dir, "conflicts", conflicts) &&
       time.tick_diff(time.tick_now(), deadline) > 0 &&
       decision_current(record, time.time_to_unix(time.now()) if path != "" else now) {
        old: [MAX_FRAME]u8
        n, state := read_custody(decisions, leaf, old[:], true)
        switch state {
        case .Missing:
            ok = store.create_once(decisions, leaf, data) == .Durable
        case .Valid:
            if string(data) == string(old[:n]) {
                ok = true
            } else {
                // Only the independently validated candidate can quarantine.
                // A malformed marker also blocks lookup after a crash.
                store.create_once(conflicts, leaf, digest[:])
            }
        case .Invalid:
            // Never replace a damaged or partially installed decision.
        }
    }
    stable := child_current(dir, "decisions", decisions) && child_current(dir, "conflicts", conflicts) &&
              state_current(dir, path, owner)
    return close_decision_dirs(decisions, conflicts) && stable && ok
}

@(private)
decision_request :: proc(root: effects.JSON_Node) -> (effects.Digest, bool) {
    node, found := effects.json_member(root, "claimDigest")
    if len(root.keys) != 3 || !found || node.kind != .String {return {}, false}
    return parse_digest(node.text)
}

@(private)
respond_decision :: proc(dir: posix.FD, uids: UIDs, digest: effects.Digest, out: []u8,
                         deadline: time.Tick, a: mem.Allocator) -> (int, bool) {
    decision := lookup_locked(dir, uids, digest, time.time_to_unix(time.now()), deadline, a, true)
    status, evidence, audit := "unavailable", "null", "null"
    e, u: [66]u8
    #partial switch decision.status {
    case .Pending: status = "pending"
    case .Effect, .No_Effect:
        status = "effect" if decision.status == .Effect else "noEffect"
        e[0], e[65], u[0], u[65] = '"', '"', '"', '"'
        digest_text(decision.evidence, e[1:65])
        digest_text(decision.audit, u[1:65])
        evidence, audit = string(e[:]), string(u[:])
    }
    buffer: [320]u8
    echo: [64]u8
    reply := fmt.bprintf(buffer[:],
        `{{"ok":true,"status":"%s","attemptDigest":"%s","evidenceDigest":%s,"auditDigest":%s}}`,
        status, digest_text(digest, echo[:]), evidence, audit)
    if len(out) < len(reply) {return 0, false}
    return copy(out, reply), true
}

// Authenticates the peer through the pinned client and checks the exact echo
// and evidence commitment before returning a final decision to shared effects.
lookup_decision :: proc(client: Client, attempt: effects.Attempt) -> effects.Decision {
    if !meta_attempt(attempt) {return {}}
    digest := effects.attempt_digest(attempt)
    if digest == {} {return {}}
    wire: [160]u8
    text: [64]u8
    request := fmt.bprintf(wire[:], `{{"schema":1,"operation":"lookupDecision","claimDigest":"%s"}}`, digest_text(digest, text[:]))
    bytes: [MAX_FRAME]u8
    n, ok := wire_exchange(client, request, bytes[:], true)
    if !ok || n <= 0 || n > len(bytes) {return {}}
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    root, valid := effects.decode_json(string(bytes[:n]), effects.json_bounds(MAX_FRAME), mem.dynamic_arena_allocator(&arena))
    if valid != .Valid || root.kind != .Object || len(root.keys) != 5 {return {}}
    accepted, accepted_ok := effects.json_member(root, "ok")
    status, status_ok := effects.json_member(root, "status")
    echo, echo_ok := effects.json_member(root, "attemptDigest")
    evidence, evidence_ok := effects.json_member(root, "evidenceDigest")
    audit, audit_ok := effects.json_member(root, "auditDigest")
    if !accepted_ok || accepted.kind != .Bool || !accepted.flag || !status_ok || status.kind != .String ||
       !echo_ok || echo.kind != .String || echo.text != string(text[:]) || !evidence_ok || !audit_ok {return {}}
    result := effects.Decision{attempt = digest}
    switch status.text {
    case "pending", "unavailable":
        if evidence.kind != .Null || audit.kind != .Null {return {}}
        result.status = .Pending if status.text == "pending" else .Unavailable
    case "effect", "noEffect":
        if evidence.kind != .String || audit.kind != .String {return {}}
        result.status = .Effect if status.text == "effect" else .No_Effect
        var_ok: bool
        result.audit, var_ok = parse_digest(audit.text)
        if !var_ok {return {}}
        result.evidence, var_ok = parse_digest(evidence.text)
        if !var_ok || result.evidence != effects.decision_evidence(digest, result.status, result.audit) {return {}}
    case: return {}
    }
    return result
}
