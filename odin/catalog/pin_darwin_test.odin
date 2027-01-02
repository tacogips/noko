#+test
package catalog

import "core:testing"
import "core:sys/posix"


@(test)
pin_fences_delete :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-pin.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return }
 parent := i32(posix.open(cstring(&path[0]), {}))
 if parent < 0 { testing.expect(t, false); return }
 defer _ = posix.close(posix.FD(parent))
 st: posix.stat_t
 if posix.fstat(posix.FD(parent), &st) != {} { testing.expect(t, false); return }
 id := File_Identity{u64(st.st_dev), u64(st.st_ino)}
 wrong := id; wrong.inode += 1
 bad, e := acquire_pin(parent, wrong, 1, false)
 testing.expect(t, bad == -1 && e == .Corrupt)
 a, ea := acquire_pin(parent, id, 1, false)
 testing.expect(t, ea == .None)
 if ea != .None { return }
 b, eb := acquire_pin(parent, id, 1, false)
 testing.expect(t, eb == .None)
 blocked, busy := acquire_pin(parent, id, 1, true)
 testing.expect(t, blocked == -1 && busy == .In_Use)
 unrelated, unrelated_err := acquire_pin(parent, id, 2, true)
 testing.expect(t, unrelated_err == .None)
 if unrelated_err == .None { _ = posix.close(posix.FD(unrelated)) }
 _ = posix.close(posix.FD(a))
 blocked, busy = acquire_pin(parent, id, 1, true)
 testing.expect(t, blocked == -1 && busy == .In_Use)
 if eb == .None { _ = posix.close(posix.FD(b)) }
 x, ex := acquire_pin(parent, id, 1, true)
 testing.expect(t, ex == .None)
 if ex == .None { _ = posix.close(posix.FD(x)) }
}
