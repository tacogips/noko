package runstore

import "core:sys/posix"
import "core:testing"
import rs "../runstate"
import fr "../flowrun"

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
 testing.expect(t, owner.workspace == nil && owner.active_stamp == (Stamp{}))
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fr.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fr.plan_release(&plan)
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 head, stamp, rebuilt := rebuild(&owner, token, h, {plan = plan, identity = h.identity}, 1, digest, nil, nil, a, b)
 testing.expect(t, rebuilt.reason == .None && head == a && stamp.revision == 1 && owner.workspace == head)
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
