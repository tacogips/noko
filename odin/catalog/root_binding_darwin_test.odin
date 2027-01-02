#+test
package catalog

import "core:testing"
import "core:sys/posix"

binding_test_dir :: proc() -> i32 {
 tmp := getenv("TMPDIR")
 if tmp == nil { return -1 }
 path: [4096]u8
 dir := string(tmp)
 suffix := "catalog-binding.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { return -1 }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { return -1 }
 return i32(posix.open(cstring(&path[0]), {}))
}

binding_test_root :: proc(store, config: i32) -> Verified_Root {
 s, c: posix.stat_t
 _ = posix.fstat(posix.FD(store), &s)
 _ = posix.fstat(posix.FD(config), &c)
 return {store_fd = store, config_fd = config, device = u64(s.st_dev), inode = u64(s.st_ino), config_device = u64(c.st_dev), config_inode = u64(c.st_ino)}
}

@(test)
root_binding_open_enforces_independent_directories :: proc(t: ^testing.T) {
 store := binding_test_dir(); config := binding_test_dir(); other_store := binding_test_dir(); other_config := binding_test_dir()
 testing.expect(t, store >= 0 && config >= 0 && other_store >= 0 && other_config >= 0)
 if store < 0 || config < 0 || other_store < 0 || other_config < 0 { return }
 defer _ = test_close(store); defer _ = test_close(config); defer _ = test_close(other_store); defer _ = test_close(other_config)
 root := binding_test_root(store, config)
 owner, err := open(root, .Init, context.allocator)
 testing.expect(t, err == .None)
 if err != .None { return }
 testing.expect(t, close(&owner) == .None)
 owner, err = open(root, .Existing, context.allocator)
 testing.expect(t, err == .None)
 if err == .None { testing.expect(t, close(&owner) == .None) }
 wrong := root; wrong.config_inode += 1
 _, err = open(wrong, .Existing, context.allocator)
 testing.expect(t, err != .None)
 missing := binding_test_root(store, other_config)
 _, err = open(missing, .Existing, context.allocator)
 testing.expect(t, err != .None)
 record, re := read_authority(config, "catalog.authority")
 testing.expect(t, re == .None)
 _, err = open(root, .Init, context.allocator)
 testing.expect(t, err == .Invalid_Input)
 retry_record, retry_err := read_authority(config, "catalog.authority")
 testing.expect(t, retry_err == .None && retry_record == record)
 _, pe := publish_authority(other_config, "catalog.authority", record)
 testing.expect(t, pe == .None)
 _, err = open(missing, .Existing, context.allocator)
 testing.expect(t, err != .None)
 cross := binding_test_root(other_store, config)
 _, err = open(cross, .Init, context.allocator)
 testing.expect(t, err == .Invalid_Input)
 preserved, preserved_err := read_authority(config, "catalog.authority")
 testing.expect(t, preserved_err == .None && preserved == record)
 st: posix.stat_t
 testing.expect(t, posix.fstatat(posix.FD(other_store), "catalog.sqlite", &st, {.SYMLINK_NOFOLLOW}) != {})
 _, err = open(cross, .Existing, context.allocator)
 testing.expect(t, err != .None)
 owner, err = open(root, .Existing, context.allocator)
 testing.expect(t, err == .None)
 if err == .None { testing.expect(t, close(&owner) == .None) }
}

@(test)
init_refuses_existing_authority_without_candidate :: proc(t: ^testing.T) {
 store := binding_test_dir(); config := binding_test_dir()
 testing.expect(t, store >= 0 && config >= 0)
 if store < 0 || config < 0 { return }
 defer _ = test_close(store); defer _ = test_close(config)
 root := binding_test_root(store, config)
 binding, valid := root_binding(root)
 testing.expect(t, valid)
 if !valid { return }
 binding.identity = {42, 99}
 published, pe := publish_authority(config, "catalog.authority", binding)
 testing.expect(t, pe == .None)
 if pe != .None { return }
 _, err := open(root, .Init, context.allocator)
 testing.expect(t, err == .Invalid_Input)
 preserved, re := read_authority(config, "catalog.authority")
 testing.expect(t, re == .None && preserved == published)
 st: posix.stat_t
 status := posix.fstatat(posix.FD(store), "catalog.sqlite", &st, {.SYMLINK_NOFOLLOW})
 testing.expect(t, status != {} && input_errno()^ == 2)
}
