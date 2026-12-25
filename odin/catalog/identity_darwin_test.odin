#+test
package catalog

import "core:testing"
import "core:sys/posix"

foreign import test_system "system:System"
foreign test_system {
 mkstemp :: proc "c" (template: [^]u8) -> i32 ---
 @(link_name="close") test_close :: proc "c" (fd: i32) -> i32 ---
 getenv :: proc "c" (name: cstring) -> cstring ---
}

@(test)
writer_lock_and_sync :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 testing.expect(t, tmp != nil)
 if tmp == nil { return }
 path: [4096]u8
 dir := string(tmp)
 suffix := "catalog-lock.XXXXXX"
 testing.expect(t, len(dir) + len(suffix) + 2 < len(path))
 if len(dir) + len(suffix) + 2 >= len(path) { return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 fd := mkstemp(&path[0])
 testing.expect(t, fd >= 0)
 if fd < 0 { return }
 defer _ = test_close(fd)
 testing.expect(t, lock_exclusive(fd) == .None)
 testing.expect(t, durable_sync(fd) == .None)
}

@(test)
descriptor_identity_checks :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 dir := string(tmp)
 path: [4096]u8
 suffix := "identity.XXXXXX"
 if len(dir) + len(suffix) + 2 >= len(path) { testing.expect(t, false); return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 fd := mkstemp(&path[0])
 parent := i32(posix.open(tmp, {}))
 if fd < 0 || parent < 0 { testing.expect(t, false); return }
 defer _ = test_close(fd)
 defer _ = test_close(parent)
 id, ok := validate_identity(parent, fd, cstring(&path[len(dir)+1]), false)
 testing.expect(t, ok && id.inode != 0)
 _, wrong_kind := validate_identity(parent, fd, cstring(&path[len(dir)+1]), true)
 testing.expect(t, !wrong_kind)
 _, traversal := validate_identity(parent, fd, "../identity", false)
 testing.expect(t, !traversal)
}

@(test)
candidate_and_writer_acquisition :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 parent := i32(posix.open(tmp, {}))
 if parent < 0 { testing.expect(t, false); return }
 defer _ = test_close(parent)
 // Use a unique leaf from mkstemp, then retain it as the lock file.
 path: [4096]u8
 dir := string(tmp)
 suffix := "catalog-owner.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 initial := mkstemp(&path[0])
 if initial < 0 { testing.expect(t, false); return }
 _ = test_close(initial)
 name := cstring(&path[len(dir)+1])
 writer, err := acquire_writer(parent, name)
 testing.expect(t, err == .None)
 if err != .None { return }
 defer _ = test_close(writer)
 other, busy := acquire_writer(parent, name)
 testing.expect(t, busy == .Busy)
 if other >= 0 { _ = test_close(other) }
 candidate, result := open_candidate(parent, name, false)
 testing.expect(t, result == .None && candidate.identity.inode != 0 && candidate.path[0] == '/')
 if result == .None { _ = test_close(candidate.fd) }
}

@(test)
private_schema_open_revalidates_authority :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 parent := i32(posix.open(tmp, {}))
 if parent < 0 { testing.expect(t, false); return }
 defer _ = test_close(parent)
 path: [4096]u8
 dir := string(tmp)
 suffix := "catalog-schema.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 fd := mkstemp(&path[0])
 if fd < 0 { testing.expect(t, false); return }
 _ = test_close(fd)
 name := cstring(&path[len(dir)+1])
 candidate, err := open_candidate(parent, name, false)
 testing.expect(t, err == .None)
 if err != .None { return }
 defer _ = test_close(candidate.fd)
 authority: [16]u8
 authority[0] = 1
 db, init_err := sql_open_private(parent, name, &candidate, authority, .Init)
 testing.expect(t, init_err == .None)
 if init_err != .None { return }
 testing.expect(t, sql_close(db) == .None)
 reopened, reopen_err := sql_open_private(parent, name, &candidate, authority, .Existing)
 testing.expect(t, reopen_err == .None)
 if reopen_err == .None { testing.expect(t, sql_close(reopened) == .None) }
 authority[0] = 2
 wrong_db, wrong_err := sql_open_private(parent, name, &candidate, authority, .Existing)
 testing.expect(t, wrong_err == .Corrupt && wrong_db == nil)
}
