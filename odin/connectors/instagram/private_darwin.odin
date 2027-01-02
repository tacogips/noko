package instagram

import "core:crypto"
import "core:mem"
import "core:sys/posix"
import store "../intentstore"

same_entry :: proc(a, b: posix.stat_t) -> bool {
 return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode &&
        a.st_uid == b.st_uid && a.st_nlink == b.st_nlink && a.st_size == b.st_size &&
        a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

directory_current :: proc(parent, dir: posix.FD, leaf: cstring) -> bool {
 held, named: posix.stat_t
 return store.private_directory(parent) && store.private_directory(dir) &&
        posix.fstat(dir, &held) == .OK &&
        posix.fstatat(parent, leaf, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
        held.st_dev == named.st_dev && held.st_ino == named.st_ino
}

private_dir :: proc(parent: posix.FD, leaf: cstring, create := false) -> posix.FD {
 if !store.private_directory(parent) || leaf == nil {return -1}
 if create && posix.mkdirat(parent, leaf, {.IRUSR, .IWUSR, .IXUSR}) != .OK &&
    posix.errno() != .EEXIST {return -1}
 fd := posix.openat(parent, leaf, {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
 if !directory_current(parent, fd, leaf) || (create && posix.fsync(parent) != .OK) {
  if fd >= 0 {_ = posix.close(fd)}
  return -1
 }
 return fd
}

// Result borrows buffer, including on reads of secret material. The caller
// owns wiping it. Durable reuse also syncs the payload and its directory.
read_private :: proc(dir: posix.FD, leaf: cstring, buffer: []u8, durable := false) -> ([]u8, bool) {
 if leaf == nil || !store.private_directory(dir) {return nil, false}
 fd := posix.openat(dir, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if fd < 0 {return nil, false}
 before, after, named: posix.stat_t
 size := 0
 read := store.private_input_stat(fd, &before) && before.st_size > 0 && i64(before.st_size) <= i64(len(buffer))
 if read {
  size = int(before.st_size)
  read = store.read_open(fd, buffer[:size]) &&
         (!durable || store.sync_payload(fd)) &&
         store.private_input_stat(fd, &after) && same_entry(before, after) &&
         posix.fstatat(dir, leaf, &named, {.SYMLINK_NOFOLLOW}) == .OK && same_entry(after, named)
 }
 closed := posix.close(fd) == .OK
 if !closed || !read || (durable && posix.fsync(dir) != .OK) {return nil, false}
 return buffer[:size], true
}

retain_private :: proc(dir: posix.FD, leaf: cstring, bytes, scratch: []u8) -> bool {
 if leaf == nil || !store.private_directory(dir) {return false}
 switch store.create_once(dir, leaf, bytes) {
 case .Durable: return true
 case .Uncertain: return false
 case .Exists:
  prior, readable := read_private(dir, leaf, scratch, true)
  return readable && len(prior) == len(bytes) && crypto.compare_constant_time(prior, bytes) == 1
 }
 return false
}

wipe :: proc(bytes: []u8) {
 if len(bytes) != 0 {mem.zero_explicit(raw_data(bytes), len(bytes))}
}
