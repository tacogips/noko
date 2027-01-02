#+test
package runstore

import "core:testing"
import "core:sys/posix"

@(test)
native_private_binding_rejects_replaced_name :: proc(t: ^testing.T) {
 path := [19]u8{'.','r','a','v','e','n','/','b','i','n','d','-','X','X','X','X','X','X',0}
 fd := posix.mkstemp(cstring(&path[0]))
 testing.expect(t, fd >= 0)
 if fd < 0 {return}
 defer posix.close(fd)
 defer posix.unlink(cstring(&path[0]))
 dir := posix.open(".raven", {}, {})
 testing.expect(t, dir >= 0)
 if dir < 0 {return}
 defer posix.close(dir)
 meta, ok := fd_metadata(i32(fd))
 testing.expect(t, ok)
 name := cstring(&path[7])
 testing.expect(t, private_named_binding(i32(dir), i32(fd), name, .Lock, meta.device, meta.uid))
 testing.expect(t, !private_named_binding(i32(dir), i32(fd), name, .Lock, meta.device, meta.uid + 1))
 testing.expect(t, !private_named_binding(i32(dir), i32(fd), "missing", .Lock, meta.device, meta.uid))
 testing.expect(t, posix.unlink(cstring(&path[0])) == .OK)
 testing.expect(t, !private_named_binding(i32(dir), i32(fd), name, .Lock, meta.device, meta.uid))
}

// A new regular file at the same name must not validate an already-open
// descriptor. This exercises the production inode comparison, not ownership.
@(test)
native_private_binding_rejects_name_replacement :: proc(t: ^testing.T) {
 path := [19]u8{'.','r','a','v','e','n','/','b','n','d','a','-','X','X','X','X','X','X',0}
 replacement := [19]u8{'.','r','a','v','e','n','/','b','n','d','b','-','X','X','X','X','X','X',0}
 fd := posix.mkstemp(cstring(&path[0]))
 testing.expect(t, fd >= 0)
 if fd < 0 {return}
 defer posix.close(fd)
 defer posix.unlink(cstring(&path[0]))
 other := posix.mkstemp(cstring(&replacement[0]))
 testing.expect(t, other >= 0)
 if other < 0 {return}
 defer posix.close(other)
 defer posix.unlink(cstring(&replacement[0]))
 dir := posix.open(".raven", {}, {})
 testing.expect(t, dir >= 0)
 if dir < 0 {return}
 defer posix.close(dir)
 meta, ok := fd_metadata(i32(fd))
 testing.expect(t, ok)
 name := cstring(&path[7])
 testing.expect(t, private_named_binding(i32(dir), i32(fd), name, .Lock, meta.device, meta.uid))
 testing.expect(t, posix.rename(cstring(&replacement[0]), cstring(&path[0])) == 0)
 testing.expect(t, !private_named_binding(i32(dir), i32(fd), name, .Lock, meta.device, meta.uid))
 testing.expect(t, private_named_binding(i32(dir), i32(other), name, .Lock, meta.device, meta.uid))
}
