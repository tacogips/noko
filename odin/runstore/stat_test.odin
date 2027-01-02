#+test
package runstore

import "core:testing"
import "core:sys/posix"

@(test)
native_metadata_snapshot :: proc(t: ^testing.T) {
 path := [19]u8{'.','r','a','v','e','n','/','s','t','a','t','-','X','X','X','X','X','X',0}
 fd := posix.mkstemp(cstring(&path[0]))
 testing.expect(t, fd >= 0)
 if fd < 0 {return}
 defer posix.unlink(cstring(&path[0]))
 defer posix.close(fd)
 opened, ok := fd_metadata(i32(fd))
 testing.expect(t, ok && opened.inode != 0 && opened.links == 1 && opened.size == 0)
 dir := posix.open(".raven", {}, {})
 testing.expect(t, dir >= 0)
 if dir < 0 {return}
 defer posix.close(dir)
 named, found := named_metadata(i32(dir), cstring(&path[7]))
 testing.expect(t, found && same_inode(named, opened))
 _, missing := named_metadata(i32(dir), "no-such-runstore-entry")
 testing.expect(t, !missing)
 _, invalid := fd_metadata(-1)
 testing.expect(t, !invalid)
}

// T3 prerequisite: a named lookup must describe the link itself, not its
// regular-file target. Acquisition still has to apply the privacy decision.
@(test)
native_named_metadata_does_not_follow_symlink :: proc(t: ^testing.T) {
 target := [21]u8{'.','r','a','v','e','n','/','t','a','r','g','e','t','-','X','X','X','X','X','X',0}
 link := [19]u8{'.','r','a','v','e','n','/','l','i','n','k','-','X','X','X','X','X','X',0}
 target_fd := posix.mkstemp(cstring(&target[0]))
 testing.expect(t, target_fd >= 0)
 if target_fd < 0 {return}
 defer posix.unlink(cstring(&target[0]))
 defer posix.close(target_fd)
 link_fd := posix.mkstemp(cstring(&link[0]))
 testing.expect(t, link_fd >= 0)
 if link_fd < 0 {return}
 posix.close(link_fd)
 defer posix.unlink(cstring(&link[0]))
 testing.expect(t, posix.unlink(cstring(&link[0])) == .OK)
 testing.expect(t, posix.symlink(cstring(&target[7]), cstring(&link[0])) == .OK)
 dir := posix.open(".raven", {}, {})
 testing.expect(t, dir >= 0)
 if dir < 0 {return}
 defer posix.close(dir)
 opened, opened_ok := fd_metadata(i32(target_fd))
 named, named_ok := named_metadata(i32(dir), cstring(&link[7]))
 testing.expect(t, opened_ok && named_ok)
 testing.expect(t, !same_inode(named, opened))
 testing.expect(t, !private_metadata(named, .Image, opened.device, opened.uid, true))
}
