#+test
package runstore

import "core:sys/posix"
import "core:testing"
import rs "../runstate"
import fc "../flowcore"

@(test)
inspect_checks_identity_checkpoint_and_reservation :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','i','n','s','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 root := posix.open(cstring(&path[0]), {.DIRECTORY})
 if root < 0 {testing.expect(t, false); return}
 defer posix.close(root)
 defer posix.unlinkat(root, "owner.lock", {})
 meta, ok := fd_metadata(i32(root))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, status := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 defer close(&owner, token)
 dir, reserved := reserve_directory(&owner, token, 7)
 if !testing.expect(t, reserved.reason == .None) {return}
 defer posix.close(posix.FD(dir))
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 _, status = inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, status.reason == .Incomplete)
 file := posix.openat(posix.FD(dir), "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 defer posix.unlinkat(posix.FD(dir), "journal", {})
 bytes, valid := encode_header(h)
 if !testing.expect(t, valid) {return}
 digest: Digest
 copy(digest[:], bytes[112:])
 seal, _ := encode_seal(1, digest)
 _, ok = transfer_all(i32(file), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, ok) {return}
 _, ok = transfer_all(i32(file), seal[:], HEADER_BYTES, true, native_transfer)
 if !testing.expect(t, ok) {return}
 summary, result := inspect(&owner, token, h.identity, 1, digest)
 testing.expect(t, result.reason == .None && summary.identity == h.identity && summary.revision == 1 && summary.digest == digest)
 // Without a live cursor the live inspection is the ordinary one.
 live, live_status := inspect_live(&owner, token, h.identity, Stamp{generation = token, cursor = 1, identity = h.identity, revision = 1, digest = digest}, nil)
 testing.expect(t, live_status.reason == .None && live == summary)
 _, live_status = inspect_live(&owner, token, h.identity, Stamp{identity = h.identity, revision = 1, digest = {0 = 9}}, nil)
 _, result = inspect(&owner, token, h.identity, 1, Digest{0 = 9})
 testing.expect(t, live_status.reason != .None && live_status.reason == result.reason)
 probe := Cancel_Fixture{stop_at = 100}
 _, result = inspect(&owner, token, h.identity, 1, digest, cancel_fixture, &probe)
 if !testing.expect(t, result.reason == .None && probe.calls > 0) {return}
 for stop in 1..=probe.calls {
  cancellation := Cancel_Fixture{stop_at = stop}
  summary, result = inspect(&owner, token, h.identity, 1, digest, cancel_fixture, &cancellation)
  testing.expect(t, result.reason == .Cancelled && summary == (Summary{}) && cancellation.calls == stop)
  testing.expect(t, !owner.poisoned)
 }
 testing.expect(t, owner.workspace == nil && owner.active_stamp == (Stamp{}))
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 head, stamp, rebuilt := rebuild(&owner, token, h, {plan = plan, identity = h.identity}, 1, digest, nil, nil, a, b)
 testing.expect(t, rebuilt.reason == .None && head == a && stamp.revision == 1 && owner.workspace == head)
 // Cancellation of read-only inspection must not revoke a live cursor.
 live_probe := Cancel_Fixture{stop_at = 100}
 _, result = inspect(&owner, token, h.identity, 1, digest, cancel_fixture, &live_probe)
 if !testing.expect(t, result.reason == .None && live_probe.calls > 0) {return}
 for stop in 1..=live_probe.calls {
  cancellation := Cancel_Fixture{stop_at = stop}
  summary, result = inspect(&owner, token, h.identity, 1, digest, cancel_fixture, &cancellation)
  testing.expect(t, result.reason == .Cancelled && summary == (Summary{}))
  testing.expect(t, !owner.poisoned && owner.workspace == head && owner.active_stamp == stamp)
  testing.expect(t, head.revision == 1 && cursor_valid(&owner, token, i32(posix.getpid()), stamp, head))
 }
 _, _, rebuilt = rebuild(&owner, token, h, {plan = plan, identity = h.identity}, 1, {}, nil, nil, a, b)
 testing.expect(t, rebuilt.reason == .Corrupt && owner.workspace == nil && owner.active_stamp == (Stamp{}))
 testing.expect(t, a.revision == 0 && b.revision == 0)
 testing.expect(t, !cursor_valid(&owner, token, i32(posix.getpid()), stamp, head))
 head2, stamp2, rebuilt2 := rebuild(&owner, token, h, {plan = plan, identity = h.identity}, 1, digest, nil, nil, a, b)
 testing.expect(t, rebuilt2.reason == .None && head2 == a && stamp2.cursor > stamp.cursor)
 testing.expect(t, !cursor_valid(&owner, token, i32(posix.getpid()), stamp, head2))
 testing.expect(t, cursor_valid(&owner, token, i32(posix.getpid()), stamp2, head2))
 wrong_header := h
 wrong_header.limit += 1
 failed_head, failed_stamp, failed := rebuild(&owner, token, wrong_header, {plan = plan, identity = h.identity}, 1, digest, nil, nil, a, b)
 testing.expect(t, failed.reason == .Identity_Mismatch && failed_head == nil && failed_stamp == (Stamp{}))
 testing.expect(t, owner.workspace == nil && !cursor_valid(&owner, token, i32(posix.getpid()), stamp2, head2))
 testing.expect(t, a.revision == 0 && b.revision == 0)
 summary, result = inspect(&owner, 0, h.identity, 0, {})
 testing.expect(t, result.reason == .Ownership_Lost && summary == (Summary{}))
 // Corruption must not leak a partially decoded summary or grant a cursor.
 damaged := seal
 damaged[0] ~= 1
 _, ok = transfer_all(i32(file), damaged[:], HEADER_BYTES, true, native_transfer)
 if !testing.expect(t, ok) {return}
 summary, result = inspect(&owner, token, h.identity, 0, {})
 testing.expect(t, result.reason == .Corrupt && summary == (Summary{}))
 testing.expect(t, owner.workspace == nil && owner.active_stamp == (Stamp{}))
 _, ok = transfer_all(i32(file), seal[:], HEADER_BYTES, true, native_transfer)
 if !testing.expect(t, ok) {return}
 summary, result = inspect(&owner, token, h.identity, 1, digest)
 testing.expect(t, result.reason == .None && summary.revision == 1 && summary.digest == digest)
 // A symlink at the public journal name must never be followed, even when
 // it points to the valid selected image. Restoring the name permits inspection.
 if !testing.expect(t, posix.renameat(posix.FD(dir), "journal", posix.FD(dir), "held") == .OK) {return}
 defer posix.unlinkat(posix.FD(dir), "held", {})
 if !testing.expect(t, posix.symlinkat("held", posix.FD(dir), "journal") == .OK) {return}
 summary, result = inspect(&owner, token, h.identity, 1, digest)
 testing.expect(t, result.reason == .Policy && summary == (Summary{}))
 if !testing.expect(t, posix.unlinkat(posix.FD(dir), "journal", {}) == .OK) {return}
 if !testing.expect(t, posix.renameat(posix.FD(dir), "held", posix.FD(dir), "journal") == .OK) {return}
 summary, result = inspect(&owner, token, h.identity, 1, digest)
 testing.expect(t, result.reason == .None && summary.revision == 1 && summary.digest == digest)
 wrong := h.identity
 wrong.policy[0] ~= 1
 summary, result = inspect(&owner, token, wrong, 0, {})
 testing.expect(t, result.reason == .Identity_Mismatch && summary == (Summary{}))
 digest[0] ~= 1
 summary, result = inspect(&owner, token, h.identity, 1, digest)
 testing.expect(t, result.reason == .Corrupt && summary == (Summary{}))
}

// Replacing the lock name revokes an installed cursor despite the old open fd.
@(test)
inspect_revokes_cursor_after_lock_name_replacement :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','i','l','k','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 root := posix.open(cstring(&path[0]), {.DIRECTORY})
 if root < 0 {testing.expect(t, false); return}
 defer posix.close(root)
 defer posix.unlinkat(root, "owner.lock", {})
 meta, ok := fd_metadata(i32(root))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, status := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 defer close(&owner, token)
 head := new(rs.Workspace)
 defer free(head)
 head.header.identity.run_id = 7
 head.revision = 1
 stamp, reason := install_cursor(&owner, token, i32(posix.getpid()), head, {identity = head.header.identity, revision = 1})
 if !testing.expect(t, reason == .None) {return}
 if !testing.expect(t, posix.unlinkat(root, "owner.lock", {}) == .OK) {return}
 replacement := posix.openat(root, "owner.lock", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, replacement >= 0) {return}
 defer posix.close(replacement)
 summary, result := inspect(&owner, token, head.header.identity, 0, {})
 testing.expect(t, result.reason == .Ownership_Lost && summary == (Summary{}))
 testing.expect(t, owner.poisoned && owner.workspace == nil && owner.active_stamp == (Stamp{}))
 testing.expect(t, !cursor_valid(&owner, token, i32(posix.getpid()), stamp, head))
 // A stale caller cannot append after the inspection revoked ownership.
 // Preserve the former live workspace while clearing unpublished scratch.
 scratch := new(rs.Workspace)
 defer free(scratch)
 scratch.revision = 99
 scratch.text[0] = 0x61
 committed, successor := append(&owner, token, stamp, head, {}, {}, {}, {}, nil, nil, scratch)
 testing.expect(t, committed.status.reason == .Ownership_Lost && successor == (Stamp{}))
 testing.expect(t, head.revision == 1 && head.header.identity.run_id == 7)
 testing.expect(t, scratch.revision == 0 && scratch.text[0] == 0)
 _, again := inspect(&owner, token, head.header.identity, 0, {})
 testing.expect(t, again.reason == .Ownership_Lost)
}

// A valid checksum must not make malformed terminal metadata observable.
@(test)
inspect_rejects_rehashed_terminal_metadata :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','i','t','m','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 root := posix.open(cstring(&path[0]), {.DIRECTORY})
 if root < 0 {testing.expect(t, false); return}
 defer posix.close(root)
 defer posix.unlinkat(root, "owner.lock", {})
 meta, ok := fd_metadata(i32(root))
 if !testing.expect(t, ok) {return}
 owner: Owner
 token, status := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 defer close(&owner, token)
 dir, reserved := reserve_directory(&owner, token, 9)
 if !testing.expect(t, reserved.reason == .None) {return}
 defer posix.close(posix.FD(dir))
 defer posix.unlinkat(root, "0000000000000009", {.REMOVEDIR})
 file := posix.openat(posix.FD(dir), "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 defer posix.unlinkat(posix.FD(dir), "journal", {})
 h := rs.Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 first := rs.Record{identity = h.identity, expected = 1, revision = 2}
 body_a := write_record_body(first)
 frame_a, digest_a, _ := encode_frame_envelope(body_a[:], prior)
 _, ok = transfer_all(i32(file), header[:], 0, true, native_transfer)
 if !testing.expect(t, ok) {return}
 _, ok = transfer_all(i32(file), frame_a[:], HEADER_BYTES, true, native_transfer)
 if !testing.expect(t, ok) {return}
 for variant in 0..<16 {
  last := rs.Record{identity = h.identity, expected = 2, revision = 3, terminal = {identity = h.identity, revision = 3, cause = .Failed}}
  if variant >= 9 {
   key := rs.Key{identity = h.identity, ticket = {run_id = 9, serial = 1}, attempt = 1}
   last.terminal = {identity = h.identity, revision = 3, cause = .Succeeded,
                    used = 1, highest_attempt = 1, decisive = key, sink = {size = 1}}
   last.terminal.sink.hash[0] = 1
  }
  switch variant {
  case 1: last.terminal.used = 2
  case 2: last.terminal.highest_attempt = 5
  case 3: last.terminal.sink.size = 196634
  case 4: last.terminal.sink.hash[0] = 1
  case 5: last.terminal.sink.size = 1
  case 6: last.terminal.cause = .Succeeded
  case 7: last.terminal.decisive.attempt = 1
  case 8: last.terminal.uncertain_count = 1
  case 10: last.terminal.decisive = {}
  case 11: last.terminal.highest_attempt = 0
  case 12: last.terminal.used = 0
  case 13: last.terminal.uncertain_count = 1; last.terminal.uncertain[0] = last.terminal.decisive
  case 14:
   last.terminal.cause = .Ambiguous; last.terminal.sink = {}
   last.terminal.uncertain_count = 1; last.terminal.uncertain[0] = last.terminal.decisive
   last.terminal.decisive = {}; last.terminal.highest_attempt = 0
  case 15:
   last.terminal.cause = .Ambiguous; last.terminal.sink = {}
   last.terminal.uncertain_count = 1; last.terminal.uncertain[0] = last.terminal.decisive
   last.terminal.decisive = {}; last.terminal.used = 0
  }
  body := write_record_body(last)
  frame, digest, _ := encode_frame_envelope(body[:], digest_a)
  seal, _ := encode_seal(3, digest)
  _, ok = transfer_all(i32(file), frame[:], HEADER_BYTES+FRAME_BYTES, true, native_transfer)
  if !testing.expect(t, ok) {return}
  _, ok = transfer_all(i32(file), seal[:], HEADER_BYTES+2*FRAME_BYTES, true, native_transfer)
  if !testing.expect(t, ok) {return}
  summary, result := inspect(&owner, token, h.identity, 3, digest)
  if variant == 0 || variant == 9 {
   testing.expect(t, result.reason == .None && summary.terminal == last.terminal && summary.digest == digest)
  } else {
   testing.expect(t, result.reason == .Corrupt && summary == (Summary{}))
  }
  testing.expect(t, !owner.poisoned && owner.workspace == nil && owner.active_stamp == (Stamp{}))
 }
}

// Rehashed non-terminal fields remain untrusted at the public inspection boundary.
@(test)
inspect_rejects_rehashed_active_fields :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','i','a','m','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 root := posix.open(cstring(&path[0]), {.DIRECTORY})
 if root < 0 {testing.expect(t, false); return}
 defer posix.close(root)
 defer posix.unlinkat(root, "owner.lock", {})
 meta, ok := fd_metadata(i32(root))
 if !testing.expect(t, ok) {return}
 owner: Owner
 token, status := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 defer close(&owner, token)
 dir, reserved := reserve_directory(&owner, token, 9)
 if !testing.expect(t, reserved.reason == .None) {return}
 defer posix.close(posix.FD(dir))
 defer posix.unlinkat(root, "0000000000000009", {.REMOVEDIR})
 file := posix.openat(posix.FD(dir), "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 defer posix.unlinkat(posix.FD(dir), "journal", {})
 h := rs.Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 first := rs.Record{identity = h.identity, expected = 1, revision = 2}
 body_a := write_record_body(first)
 frame_a, digest_a, _ := encode_frame_envelope(body_a[:], prior)
 _, ok = transfer_all(i32(file), header[:], 0, true, native_transfer)
 if !testing.expect(t, ok) {return}
 _, ok = transfer_all(i32(file), frame_a[:], HEADER_BYTES, true, native_transfer)
 if !testing.expect(t, ok) {return}
 for variant in 0..<13 {
  key := rs.Key{identity = h.identity, ticket = {run_id = 9, serial = 1}, attempt = 1}
  last := rs.Record{identity = h.identity, expected = 2, revision = 3}
  switch variant {
  case 1: last.issued_count = 1; last.issued[0] = key; last.issued[0].ticket.run_id = 10
  case 2: last.issued_count = 1; last.issued[0] = key; last.issued[0].attempt = 0
  case 3: last.closed_count = 1; last.closed[0] = {ticket = key.ticket, attempt = 1, revision = 2, disposition = .Unlaunched}
  case 4: last.closed_count = 1; last.closed[0] = {ticket = key.ticket, attempt = 1, revision = 3, disposition = .Unlaunched}; last.closed[0].output.hash[0] = 1
  case 5: last.closed_count = 1; last.closed[0] = {ticket = key.ticket, attempt = 1, revision = 3, disposition = .Failure}
  case 6: last.event.key = key
  case 7: last.event = {op = .Complete, key = key}
  case 8: last.event = {op = .Stop, reason = .Exhausted}
  case 9: last.has_route = true
  case 10: last.event = {op = .Complete, key = key, outcome = .Success}; last.has_route = true; last.route = {kind = .Sink, next = 1}
  case 11: last.event = {op = .Complete, key = key, outcome = .Success}; last.has_route = true; last.route = {kind = .Fanout, n = 1, c = 2}
  case 12: last.event = {op = .Dispatch, key = key}; last.event.key.ticket.serial = 2
  }
  encoded := write_record_body(last)
  frame, digest, _ := encode_frame_envelope(encoded[:], digest_a)
  seal, _ := encode_seal(3, digest)
  _, ok = transfer_all(i32(file), frame[:], HEADER_BYTES+FRAME_BYTES, true, native_transfer)
  if !testing.expect(t, ok) {return}
  _, ok = transfer_all(i32(file), seal[:], HEADER_BYTES+2*FRAME_BYTES, true, native_transfer)
  if !testing.expect(t, ok) {return}
  summary, result := inspect(&owner, token, h.identity, 3, digest)
  if variant == 0 {
   testing.expect(t, result.reason == .None && summary.digest == digest)
  } else {
   testing.expect(t, result.reason == .Corrupt && summary == (Summary{}))
  }
  testing.expect(t, !owner.poisoned)
 }
}

// A special file at the public inspection boundary must remain untouched.
@(test)
inspect_rejects_fifo_journal_without_revoking_owner :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','i','f','o','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 root := posix.open(cstring(&path[0]), {.DIRECTORY})
 if root < 0 {testing.expect(t, false); return}
 defer posix.close(root)
 defer posix.unlinkat(root, "owner.lock", {})
 meta, ok := fd_metadata(i32(root))
 if !testing.expect(t, ok) {return}
 owner: Owner
 token, status := acquire(&owner, i32(root), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 defer close(&owner, token)
 dir, reserved := reserve_directory(&owner, token, 7)
 if !testing.expect(t, reserved.reason == .None && dir >= 0) {return}
 defer posix.close(posix.FD(dir))
 defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
 if !testing.expect(t, posix.mkfifoat(posix.FD(dir), "journal", transmute(posix.mode_t)u16(0o600)) == .OK) {return}
 defer posix.unlinkat(posix.FD(dir), "journal", {})
 before, exists := named_metadata(dir, "journal")
 if !testing.expect(t, exists) {return}
 identity := rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
 summary, result := inspect(&owner, token, identity, 0, {})
 testing.expect(t, result.reason == .Policy && summary == (Summary{}))
 after, retained := named_metadata(dir, "journal")
 testing.expect(t, retained && same_inode(before, after))
 testing.expect(t, !owner.poisoned && validate_owner_binding(&owner, token) == .None)
}

// A window journal of `old` frames and one appended frame, with the successor
// cursor installed. The last record carries a terminal.
@(private = "file")
Appended :: struct {
 path:        [18]u8,
 root, file:  posix.FD,
 dir:         i32,
 owner:       Owner,
 token:       u64,
 head:        ^rs.Workspace,
 predecessor, successor: Stamp,
 terminal:    rs.Terminal,
 frames:      int,
}

@(private = "file")
appended_open :: proc(t: ^testing.T, fx: ^Appended, old: int) -> bool {
 fx.path = [18]u8{'.','r','a','v','e','n','/','i','s','u','-','X','X','X','X','X','X',0}
 fx.root, fx.file, fx.dir = -1, -1, -1
 if !testing.expect(t, posix.mkdtemp(&fx.path[0]) != nil) {return false}
 fx.root = posix.open(cstring(&fx.path[0]), {.DIRECTORY})
 if !testing.expect(t, fx.root >= 0) {return false}
 meta, ok := fd_metadata(i32(fx.root))
 if !testing.expect(t, ok) {return false}
 token, status := acquire(&fx.owner, i32(fx.root), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return false}
 fx.token = token
 dir, reserved := reserve_directory(&fx.owner, token, 7)
 if !testing.expect(t, reserved.reason == .None) {return false}
 fx.dir = i32(dir)
 fx.file = posix.openat(posix.FD(dir), "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, fx.file >= 0) {return false}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 bytes, valid := encode_window_header(h)
 if !testing.expect(t, valid) {return false}
 _, ok = transfer_all(i32(fx.file), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, ok) {return false}
 digest: Digest
 copy(digest[:], bytes[112:144])
 fx.frames = old+1
 before: Digest
 for i in 0..<fx.frames {
  revision := u64(i+2)
  record := rs.Record{identity = h.identity, expected = revision-1, revision = revision}
  if i == old {
   before = digest
   fx.terminal = {identity = h.identity, revision = revision, cause = .Failed}
   record.terminal = fx.terminal
  }
  body := write_record_body(record)
  frame, next, encoded := encode_frame_version(body[:], digest, IMAGE_VERSION_WINDOW)
  if !testing.expect(t, encoded) {return false}
  _, ok = transfer_all(i32(fx.file), frame[:], u64(HEADER_BYTES+i*FRAME_BYTES), true, native_transfer)
  if !testing.expect(t, ok) {return false}
  digest = next
 }
 if !appended_seal(t, fx, digest) {return false}
 fx.head = new(rs.Workspace)
 if !testing.expect(t, fx.head != nil) {return false}
 last := u64(fx.frames+1)
 fx.head.header, fx.head.revision = h, last
 stamp, reason := install_cursor(&fx.owner, token, i32(posix.getpid()), fx.head, {identity = h.identity, revision = last, digest = digest})
 if !testing.expect(t, reason == .None) {return false}
 fx.successor = stamp
 fx.predecessor = stamp
 fx.predecessor.cursor -= 1
 fx.predecessor.revision = last-1
 fx.predecessor.digest = before
 return true
}

@(private = "file")
appended_seal :: proc(t: ^testing.T, fx: ^Appended, digest: Digest) -> bool {
 seal, sealed := encode_seal(u64(fx.frames+1), digest)
 if !testing.expect(t, sealed) {return false}
 _, ok := transfer_all(i32(fx.file), seal[:], u64(HEADER_BYTES+fx.frames*FRAME_BYTES), true, native_transfer)
 return testing.expect(t, ok)
}

@(private = "file")
appended_close :: proc(fx: ^Appended) {
 free(fx.head)
 if fx.file >= 0 {
  posix.close(fx.file)
  posix.unlinkat(posix.FD(fx.dir), "journal", {})
 }
 if fx.dir >= 0 {posix.close(posix.FD(fx.dir))}
 if fx.token != 0 {close(&fx.owner, fx.token)}
 if fx.root >= 0 {
  posix.unlinkat(fx.root, "0000000000000007", {.REMOVEDIR})
  posix.unlinkat(fx.root, "owner.lock", {})
  posix.close(fx.root)
 }
 posix.rmdir(cstring(&fx.path[0]))
}

// Rewrites the journal with one interior record changed and every later digest
// and the seal recomputed, so it is internally consistent.
@(private = "file")
appended_reseal :: proc(t: ^testing.T, fx: ^Appended) -> bool {
 digest: Digest
 head: [HEADER_BYTES]u8
 _, ok := transfer_all(i32(fx.file), head[:], 0, false, native_transfer)
 if !testing.expect(t, ok) {return false}
 copy(digest[:], head[112:144])
 for i in 0..<fx.frames {
  frame: [FRAME_BYTES]u8
  at := u64(HEADER_BYTES+i*FRAME_BYTES)
  _, ok = transfer_all(i32(fx.file), frame[:], at, false, native_transfer)
  if !testing.expect(t, ok) {return false}
  body: [1042]u8
  copy(body[:], frame[14:1056])
  if i == 0 {body[88] ~= 1} // now_ms of the first record
  changed, next, encoded := encode_frame_version(body[:], digest, IMAGE_VERSION_WINDOW)
  if !testing.expect(t, encoded) {return false}
  _, ok = transfer_all(i32(fx.file), changed[:], at, true, native_transfer)
  if !testing.expect(t, ok) {return false}
  digest = next
 }
 return appended_seal(t, fx, digest)
}

@(private = "file")
refused_barrier :: proc "contextless" (file, directory: i32) -> Reason {
 return .IO
}

// One decode and both wire passes, whatever the prefix length.
@(test)
a_successor_inspection_decodes_only_the_final_record :: proc(t: ^testing.T) {
 for old in ([4]int{0, 1, 16, 17}) {
  fx: Appended
  defer appended_close(&fx)
  if !appended_open(t, &fx, old) {return}
  record_decodes, frame_checks = 0, 0
  summary, status := inspect_successor(&fx.owner, fx.token, fx.predecessor, fx.successor, fx.head)
  testing.expectf(t, status.reason == .None, "%d: %v", old, status.reason)
  testing.expect_value(t, record_decodes, 1)
  testing.expect_value(t, frame_checks, 2*(old+1))
  testing.expect(t, summary.revision == fx.successor.revision && summary.digest == fx.successor.digest && summary.mode == .Window)
  testing.expect(t, summary.terminal == fx.terminal && summary.identity == fx.successor.identity)
 }
}

@(test)
a_successor_inspection_refuses_what_the_append_did_not_install :: proc(t: ^testing.T) {
 fx: Appended
 defer appended_close(&fx)
 if !appended_open(t, &fx, 3) {return}
 refused :: proc(t: ^testing.T, summary: Summary, status: Status, want: Reason, name: string) {
  testing.expectf(t, status.reason == want && summary == (Summary{}), "%s: %v", name, status.reason)
 }

 stale := fx.successor
 stale.cursor -= 1
 summary, status := inspect_successor(&fx.owner, fx.token, fx.predecessor, stale, fx.head)
 refused(t, summary, status, .Stale, "stale cursor")
 two_back := fx.predecessor
 two_back.revision -= 1
 summary, status = inspect_successor(&fx.owner, fx.token, two_back, fx.successor, fx.head)
 refused(t, summary, status, .Stale, "not the direct predecessor")
 false_claim := fx.predecessor
 false_claim.digest[0] ~= 1
 summary, status = inspect_successor(&fx.owner, fx.token, false_claim, fx.successor, fx.head)
 refused(t, summary, status, .Corrupt, "false checkpoint")
 summary, status = inspect_successor_through(&fx.owner, fx.token, fx.predecessor, fx.successor, fx.head, refused_barrier)
 refused(t, summary, status, .IO, "barrier failure")
 // None of these cost the owner its cursor.
 testing.expect(t, !fx.owner.poisoned && fx.owner.workspace == fx.head && fx.owner.active_stamp == fx.successor)

 // One byte of an old frame changes in place.
 at := u64(HEADER_BYTES+20)
 one: [1]u8
 _, ok := transfer_all(i32(fx.file), one[:], at, false, native_transfer)
 if !testing.expect(t, ok) {return}
 one[0] ~= 1
 _, ok = transfer_all(i32(fx.file), one[:], at, true, native_transfer)
 if !testing.expect(t, ok) {return}
 summary, status = inspect_successor(&fx.owner, fx.token, fx.predecessor, fx.successor, fx.head)
 refused(t, summary, status, .Corrupt, "interior edit")
 one[0] ~= 1
 _, ok = transfer_all(i32(fx.file), one[:], at, true, native_transfer)
 if !testing.expect(t, ok) {return}

 // A consistent replacement differs from the successor digest.
 if !appended_reseal(t, &fx) {return}
 summary, status = inspect_successor(&fx.owner, fx.token, fx.predecessor, fx.successor, fx.head)
 refused(t, summary, status, .Corrupt, "resealed replacement")
}

// A close that fails publishes nothing on any inspection path: the image's, the
// directory's or both. The image is closed first and each descriptor once; an
// earlier failure and its owner invalidation stay.
@(test)
an_inspection_publishes_nothing_when_a_descriptor_does_not_close :: proc(t: ^testing.T) {
 fx: Appended
 defer appended_close(&fx)
 if !appended_open(t, &fx, 2) {return}
 identity, revision, digest := fx.successor.identity, fx.successor.revision, fx.successor.digest
 wrong := digest
 wrong[0] ~= 1
 released :: proc(t: ^testing.T, summary: Summary, status: Status, want: Reason, release: Release_Fixture, name: string) {
  testing.expectf(t, status.reason == want && status.revision == 0 && summary == (Summary{}), "%s %d: %v", name, release.fail, status.reason)
  testing.expectf(t, release.calls == 2 && !release.kinds[0] && release.kinds[1], "%s %d: %d releases", name, release.fail, release.calls)
 }

 for fail in u8(1)..=3 {
  release := Release_Fixture{fail = fail}
  summary, status := inspect_selected(&fx.owner, fx.token, identity, revision, digest, nil, nil, nil, sync_selected, release_fixture, &release)
  released(t, summary, status, .IO, release, "ordinary")
  release = {fail = fail}
  summary, status = inspect_live_through(&fx.owner, fx.token, identity, fx.successor, fx.head, sync_selected, release_fixture, &release)
  released(t, summary, status, .IO, release, "live")
  release = {fail = fail}
  summary, status = inspect_successor_through(&fx.owner, fx.token, fx.predecessor, fx.successor, fx.head, sync_selected, release = release_fixture, release_ctx = &release)
  released(t, summary, status, .IO, release, "successor")
  // A close fault alone costs the owner nothing, and the next read is clean.
  testing.expect(t, !fx.owner.poisoned && fx.owner.workspace == fx.head && fx.owner.active_stamp == fx.successor)
  summary, status = inspect(&fx.owner, fx.token, identity, revision, digest)
  testing.expect(t, status.reason == .None && status.revision == revision && summary.digest == digest)
  summary, status = inspect_live(&fx.owner, fx.token, identity, fx.successor, fx.head)
  testing.expect(t, status.reason == .None && status.revision == revision && summary.digest == digest)
  summary, status = inspect_successor(&fx.owner, fx.token, fx.predecessor, fx.successor, fx.head)
  testing.expect(t, status.reason == .None && status.revision == revision && summary.digest == digest)
 }

 // An earlier validation failure keeps its reason.
 release := Release_Fixture{fail = 3}
 summary, status := inspect_selected(&fx.owner, fx.token, identity, revision, wrong, nil, nil, nil, sync_selected, release_fixture, &release)
 released(t, summary, status, .Corrupt, release, "ordinary after a failure")
 release = {fail = 3}
 summary, status = inspect_live_through(&fx.owner, fx.token, identity, fx.successor, fx.head, unsupported_barrier, release_fixture, &release)
 released(t, summary, status, .Unsupported, release, "live after a failure")
 release = {fail = 3}
 summary, status = inspect_successor_through(&fx.owner, fx.token, fx.predecessor, fx.successor, fx.head, unsupported_barrier, release = release_fixture, release_ctx = &release)
 released(t, summary, status, .Unsupported, release, "successor after a failure")
 testing.expect(t, !fx.owner.poisoned && fx.owner.workspace == fx.head)

 // Ownership loss still revokes the cursor when a close fails too.
 release = {fail = 3}
 summary, status = inspect_live_through(&fx.owner, fx.token, identity, fx.successor, fx.head, lost_barrier, release_fixture, &release)
 released(t, summary, status, .Ownership_Lost, release, "live after ownership loss")
 testing.expect(t, fx.owner.poisoned && fx.owner.workspace == nil && fx.owner.active_stamp == (Stamp{}))
}

@(private = "file")
unsupported_barrier :: proc "contextless" (file, directory: i32) -> Reason {
 return .Unsupported
}

@(private = "file")
lost_barrier :: proc "contextless" (file, directory: i32) -> Reason {
 return .Ownership_Lost
}
