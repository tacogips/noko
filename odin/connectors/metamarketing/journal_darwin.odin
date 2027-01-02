package metamarketing

import "core:sys/posix"
import store "../intentstore"
import effects "../soceffects"
import broker "broker"

// The directory descriptor and independent broker client are borrowed. Fault
// is a synchronous fixture hook. Returning false stops at a durable cut.
Journal :: struct {
    dir: posix.FD,
    client: broker.Client,
    user: rawptr,
    fault: proc(rawptr, Journal_Cut) -> bool,
}
Journal_Cut :: enum u8 {Pending_Synced, Pending_Claimed, Record_Installed, Head_Installed, Head_Committed}

@(private)
Event :: struct {
    previous: [64]u8,
    point: u8,
    intent: effects.Intent_ID,
    phase: [4]u8,
    plan, evidence: Digest,
}

@(private)
event_bytes :: proc(e: ^Event) -> []u8 {
    return (cast([^]u8)e)[:size_of(Event)]
}

@(private)
event_head :: proc(event: ^Event) -> broker.Head {
    bytes := event_bytes(event)
    digest := sha(string(bytes))
    text: [64]u8
    head, _ := broker.head(hex(digest[:], text[:]))
    return head
}

@(private)
genesis :: proc() -> broker.Head {
    digest := sha("noko.meta.marketing.journal.v1")
    field: [64]u8
    head, _ := broker.head(hex(digest[:], field[:]))
    return head
}

@(private)
Pending :: struct {
    old, proposed, name: [64]u8,
    record: Event,
}

@(private)
pending_bytes :: proc(p: ^Pending) -> []u8 {
    return (cast([^]u8)p)[:size_of(Pending)]
}

@(private)
pending_head :: proc(p: ^Pending) -> broker.Head {
    digest := sha(string(pending_bytes(p)))
    field: [72]u8
    copy(field[:8], "pending:")
    hex(digest[:], field[8:])
    head, _ := broker.head(string(field[:]))
    return head
}

@(private)
cut_journal :: proc(j: ^Journal, at: Journal_Cut) -> bool {
    return j.fault == nil || j.fault(j.user, at)
}

@(private)
previous_head :: proc(event: ^Event) -> (broker.Head, bool) {
    return broker.head(string(event.previous[:]))
}

@(private)
same_record :: proc(dir: posix.FD, expected: ^Event, h: broker.Head) -> bool {
    leaf: [65]u8
    h := h
    if h.length != 64 {return false}
    copy(leaf[:64], h.bytes[:64])
    stored: Event
    return store.read(dir, cstring(&leaf[0]), event_bytes(&stored)) && stored == expected^
}

@(private)
valid_tip :: proc(dir: posix.FD, head: broker.Head) -> bool {
    if head == genesis() {return true}
    head := head
    if head.length != 64 {return false}
    leaf: [65]u8
    copy(leaf[:64], head.bytes[:64])
    event: Event
    if !store.read(dir, cstring(&leaf[0]), event_bytes(&event)) ||
       !event_valid(&event) || event_head(&event) != head {return false}
    parent, valid := previous_head(&event)
    return valid && parent.length == 64 && parent != head
}

@(private)
event_valid :: proc(e: ^Event) -> bool {
    return e.point <= u8(effects.Anchor_Point.Reconcile) && e.point != u8(effects.Anchor_Point.Recover) &&
           e.intent != {} && e.phase != {} && e.plan != {} && e.evidence != {}
}

@(private)
install :: proc(j: ^Journal, event: ^Event, new: broker.Head) -> bool {
    leaf: [65]u8
    new := new
    if new.length != 64 {return false}
    copy(leaf[:64], new.bytes[:64])
    switch store.create_once(j.dir, cstring(&leaf[0]), event_bytes(event)) {
    case .Durable: return true
    case .Exists: return same_record(j.dir, event, new)
    case .Uncertain: return false
    }
    return false
}

// Finish exactly the event identified by the broker before returning a head.
@(private)
recover_locked :: proc(j: ^Journal) -> (broker.Head, bool) {
    local, local_ok := broker.load(j.dir, ".local")
    remote, remote_ok := broker.read_head(j.client)
    if !local_ok || !remote_ok {return {}, false}
    if remote.length == 0 {
        if local.length != 0 || !empty_journal(j.dir) {return {}, false}
        initial := genesis()
        if !broker.cas(j.client, {}, initial) {return {}, false}
        local, remote = {}, initial
    }
    if remote.length == 64 {
        if remote == genesis() && local.length == 0 {return remote, true}
        return remote, local == remote && valid_tip(j.dir, remote)
    }

    pending: Pending
    if remote.length != 72 || !store.read(j.dir, ".pending", pending_bytes(&pending)) ||
       !event_valid(&pending.record) || pending_head(&pending) != remote {return {}, false}
    old, old_ok := previous_head(&pending.record)
    new := event_head(&pending.record)
    if pending.old != pending.record.previous || pending.name != pending.proposed ||
       !old_ok || old.length != 64 || new == old || string(pending.proposed[:]) != string(new.bytes[:64]) ||
       !valid_tip(j.dir, old) ||
       (local != old && local != new && !(local.length == 0 && old == genesis())) {return {}, false}
    seen, seen_ok := broker.read_head(j.client)
    if !seen_ok || seen != remote {return {}, false}
    if local != new {
        if !install(j, &pending.record, new) || !cut_journal(j, .Record_Installed) ||
           !broker.save(j.dir, ".local", new) || !cut_journal(j, .Head_Installed) {return {}, false}
    }
    actual, actual_ok := broker.load(j.dir, ".local")
    if !actual_ok || actual != new || !same_record(j.dir, &pending.record, actual) ||
       !broker.cas(j.client, remote, actual) || !cut_journal(j, .Head_Committed) {return {}, false}
    return actual, true
}

@(private)
empty_journal :: proc(dir: posix.FD) -> bool {
    scan_fd := posix.openat(dir, ".", {.DIRECTORY, .CLOEXEC})
    if scan_fd < 0 {return false}
    stream := posix.fdopendir(scan_fd)
    if stream == nil {posix.close(scan_fd); return false}
    empty := true
    for {
        posix.set_errno(posix.Errno(0))
        item := posix.readdir(stream)
        if item == nil {
            empty = posix.errno() == posix.Errno(0)
            break
        }
        name := string(cstring(&item.d_name[0]))
        if name != "." && name != ".." && name != ".anchor.lock" {empty = false; break}
    }
    return posix.closedir(stream) == .OK && empty
}

journal_ready :: proc(j: ^Journal) -> bool {
    if j == nil {return false}
    lock := store.lock_private(j.dir, ".anchor.lock")
    if lock < 0 {return false}
    _, ok := recover_locked(j)
    return (posix.close(lock) == .OK) && ok
}

// Binds each transition to the exact shared record authenticator. The shared
// recovery callback currently supplies the consumed record, so a recovery
// check authenticates the ledger head while the shared journal checks links.
journal_anchor :: proc(j: ^Journal, point: effects.Anchor_Point, intent: effects.Intent_ID,
                       ordinal: u32, plan, evidence: Digest) -> bool {
    if j == nil || intent == {} || plan == {} || evidence == {} {return false}
    lock := store.lock_private(j.dir, ".anchor.lock")
    if lock < 0 {return false}
    current, good := recover_locked(j)
    if good && point != .Recover {
        event := Event{point = u8(point), intent = intent, phase = {u8(ordinal), u8(ordinal>>8), u8(ordinal>>16), u8(ordinal>>24)},
                       plan = plan, evidence = evidence}
        copy(event.previous[:], current.bytes[:64])
        proposed := event_head(&event)
        pending := Pending{old = event.previous, record = event}
        copy(pending.proposed[:], proposed.bytes[:64])
        pending.name = pending.proposed
        nominated := pending_head(&pending)
        good = event_valid(&event) && broker.replace(j.dir, ".pending", pending_bytes(&pending)) &&
            cut_journal(j, .Pending_Synced) && broker.cas(j.client, current, nominated) &&
            cut_journal(j, .Pending_Claimed)
        if good {
            installed, recovered := recover_locked(j)
            good = recovered && installed == event_head(&event)
        }
    }
    return (posix.close(lock) == .OK) && good
}

// Called with the submission lock held. No effects record is read or
// published while this function owns the anchor lock.
@(private)
call_review_chain :: proc(user: rawptr, check: effects.Review_Chain) -> (Digest, bool) {
    c := (^Call)(user)
    j := c.host.journal
    if !call_live(c) || !pin_current(j, c.pin) || (c.review != nil && !c.review.associated) {return {}, false}
    lock := store.lock_private(j.dir, ".anchor.lock")
    if lock < 0 {return {}, false}
    head, ready := recover_locked(j)
    tag: Digest
    valid := false
    if ready {tag, valid = walk_review_chain(c, head, check)}
    closed := posix.close(lock) == .OK
    return tag, valid && closed && call_live(c) && pin_current(j, c.pin)
}

@(private)
walk_review_chain :: proc(c: ^Call, head: broker.Head, want: effects.Review_Chain) -> (Digest, bool) {
    tip := head
    head := head
    origin := genesis()
    // Brent's cycle check uses constant space and the live gate bounds the walk.
    checkpoint := head
    span, steps: u64 = 1, 0
    claim, receipt, resolution: Digest
    for head != origin {
        if head.length != 64 || !call_live(c) {return {}, false}
        leaf: [65]u8
        copy(leaf[:64], head.bytes[:64])
        event: Event
        if !store.read(c.pin.dir, cstring(&leaf[0]), event_bytes(&event)) ||
           !event_valid(&event) || event_head(&event) != head {return {}, false}
        if event.intent == want.intent {
            if event.plan != want.plan || event.phase != ([4]u8{1, 0, 0, 0}) {return {}, false}
            switch effects.Anchor_Point(event.point) {
            case .Claim:
                if claim != {} || event.evidence != want.claim {return {}, false}
                claim = event.evidence
            case .Receipt:
                if claim != {} || receipt != {} || event.evidence != want.receipt {return {}, false}
                receipt = event.evidence
            case .Reconcile:
                if claim != {} || receipt != {} || resolution != {} || want.claim == {} ||
                   (want.resolution != {} && event.evidence != want.resolution) {return {}, false}
                resolution = event.evidence
            case .Recover: return {}, false
            }
        }
        parent, valid := previous_head(&event)
        if !valid || parent == checkpoint {return {}, false}
        head = parent
        steps += 1
        if steps == span {
            if span > max(u64)/2 {return {}, false}
            checkpoint, span, steps = head, span*2, 0
        }
    }
    // A fresh trusted-head observation is required after the complete traversal.
    if claim != want.claim || receipt != want.receipt ||
       (want.resolution != {} && resolution != want.resolution) || !call_live(c) {return {}, false}
    remote, trusted := broker.read_head(pinned_client(c.pin))
    return resolution, trusted && remote == tip
}
