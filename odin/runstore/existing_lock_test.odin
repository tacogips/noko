#+test
package runstore

import "core:sys/posix"
import "core:testing"

@(test)
existing_only_lock_never_creates :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','e','x','s','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {}, {})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}

 fd, created, reason := open_lock_entry(i32(dir), meta.device, meta.uid, false)
 testing.expect(t, fd < 0 && !created && reason == .Missing)
 entry: posix.stat_t
 testing.expect(t, posix.fstatat(dir, "owner.lock", &entry, {.SYMLINK_NOFOLLOW}) != .OK)

 owner: Owner
 token, status := acquire_existing(&owner, i32(dir), meta.device, meta.inode)
 testing.expect(t, token == 0 && status.reason == .Missing && owner == (Owner{}))
 testing.expect(t, posix.fstatat(dir, "owner.lock", &entry, {.SYMLINK_NOFOLLOW}) != .OK)

 first, made, made_reason := open_lock_entry(i32(dir), meta.device, meta.uid)
 if made_reason != .None {testing.expect(t, false); return}
 defer posix.unlinkat(dir, "owner.lock", {})
 testing.expect(t, made)
 testing.expect(t, posix.close(posix.FD(first)) == .OK)

 token, status = acquire_existing(&owner, i32(dir), meta.device, meta.inode)
 testing.expect(t, status.reason == .None && token != 0)
 if status.reason != .None {return}
 second: Owner
 _, busy := acquire_existing(&second, i32(dir), meta.device, meta.inode)
 testing.expect(t, busy.reason == .Busy)
 testing.expect(t, close(&owner, token).reason == .None)
}
