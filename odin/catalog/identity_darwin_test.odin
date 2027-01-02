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
 parent := binding_test_dir()
 if !testing.expect(t, parent >= 0) { return }
 dir := posix.FD(parent)
 defer testing.expect(t, posix.close(dir) == .OK)
 name :: cstring("writer")
 writer, err := acquire_writer(parent, name)
 if !testing.expect(t, err == .None && writer >= 0) { return }
 other, busy := acquire_writer(parent, name)
 testing.expect(t, busy == .Busy)
 if other >= 0 { testing.expect(t, test_close(other) == 0) }
 expect_writer_open_failure(t, parent, name, .ENOENT, .Busy)
 candidate, result := open_candidate(parent, name, false)
 testing.expect(t, result == .None && candidate.identity.inode != 0 && candidate.path[0] == '/')
 if result == .None { testing.expect(t, test_close(candidate.fd) == 0) }
 testing.expect(t, test_close(writer) == 0)

 expect_writer_open_failure(t, parent, name, .EACCES, .Invalid_Input)
 joined, joined_err := finish_writer_acquisition(parent, name, -1, .ENOENT)
 testing.expect(t, joined_err == .None && joined >= 0)
 if joined >= 0 {
  id, valid := validate_identity(parent, joined, name, false)
  testing.expect(t, valid && id == candidate.identity)
  expect_writer_open_failure(t, parent, name, .ENOENT, .Busy)
  testing.expect(t, test_close(joined) == 0)
 }

 st: posix.stat_t
 expect_writer_open_failure(t, parent, "missing", .ENOENT, .Invalid_Input)
 testing.expect(t, posix.fstatat(dir, "missing", &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT)
 if !testing.expect(t, posix.symlinkat(name, dir, "symlink") == .OK) { return }
 expect_writer_open_failure(t, parent, "symlink", .ENOENT, .Invalid_Input)
 if !testing.expect(t, posix.fstatat(dir, "symlink", &st, {.SYMLINK_NOFOLLOW}) == .OK) { return }
 testing.expect(t, posix.S_ISLNK(st.st_mode))
 if !testing.expect(t, posix.linkat(dir, name, dir, "hardlink", {}) == .OK) { return }
 expect_writer_open_failure(t, parent, "hardlink", .ENOENT, .Invalid_Input)
 if !testing.expect(t, posix.fstatat(dir, "hardlink", &st, {.SYMLINK_NOFOLLOW}) == .OK) { return }
 testing.expect(t, st.st_nlink == 2)
 if !testing.expect(t, posix.unlinkat(dir, "hardlink", {}) == .OK) { return }
 if !testing.expect(t, posix.fchmodat(dir, name, {.IRUSR}, {}) == .OK) { return }
 expect_writer_open_failure(t, parent, name, .ENOENT, .Invalid_Input)
 if !testing.expect(t, posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) == .OK) { return }
 testing.expect(t, transmute(u16)st.st_mode & 0o7777 == 0o400)
}

@(private = "file")
expect_writer_open_failure :: proc(t: ^testing.T, parent: i32, name: cstring, initial_errno: posix.Errno, expected: Error) {
 fd, err := finish_writer_acquisition(parent, name, -1, initial_errno)
 testing.expect_value(t, fd, i32(-1))
 testing.expect_value(t, err, expected)
 if fd >= 0 { testing.expect(t, test_close(fd) == 0) }
}

@(test)
catalog_open_respects_each_writer_lock :: proc(t: ^testing.T) {
 config := binding_test_dir()
 if !testing.expect(t, config >= 0) { return }
 defer testing.expect(t, test_close(config) == 0)
 store := binding_test_dir()
 if !testing.expect(t, store >= 0) { return }
 defer testing.expect(t, test_close(store) == 0)
 root := binding_test_root(store, config)
 owner, err := open(root, .Init, context.allocator)
 if !testing.expect(t, err == .None) { return }
 initial_state, initial_close_error := close_checked(&owner)
 if !testing.expect(t, initial_state == .Closed && initial_close_error == .None) { return }
 parents := [?]i32{config, store}
 leaves := [?]cstring{"catalog.authority.lock", "catalog.lock"}
 for name, index in leaves {
  held, lock_error := acquire_writer(parents[index], name)
  if !testing.expect(t, lock_error == .None) { return }
  blocked, blocked_error := open(root, .Existing, context.allocator)
  testing.expect_value(t, blocked_error, Error.Busy)
  if blocked_error == .None { testing.expect(t, close(&blocked) == .None) }
  testing.expect(t, test_close(held) == 0)
  owner, err = open(root, .Existing, context.allocator)
  if !testing.expect(t, err == .None) { return }
  state, close_error := close_checked(&owner)
  testing.expect(t, state == .Closed && close_error == .None)
 }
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
