package specialistcatalog

// Darwin file operations. Decisions stay in pure.odin. Every directory is opened
// through the caller's checked opener and every leaf is opened without following
// links.

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import catalog "../catalog"

foreign import system "system:System"
foreign system {
 @(link_name="flock") host_flock :: proc "c" (fd: i32, operation: i32) -> i32 ---
 @(link_name="fsync") host_fsync :: proc "c" (fd: i32) -> i32 ---
 arc4random_buf :: proc "c" (buf: rawptr, size: c.size_t) ---
 renameatx_np :: proc "c" (from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
 unlinkat :: proc "c" (fd: i32, name: cstring, flags: i32) -> i32 ---
 when ODIN_ARCH == .arm64 {
  @(link_name="fstatfs") host_statfs :: proc "c" (fd: i32, p: rawptr) -> i32 ---
 } else {
  @(link_name="fstatfs$INODE64") host_statfs :: proc "c" (fd: i32, p: rawptr) -> i32 ---
 }
}

// Atomic rename and sync are relied on for local filesystems only. The buffer
// covers Darwin struct statfs and word 8 holds f_flags.
@(private)
local_filesystem :: proc(fd: i32) -> bool {
 MNT_LOCAL :: u32(0x1000)
 fs: [272]u64
 return host_statfs(fd, raw_data(fs[:])) == 0 && u32(fs[8]) & MNT_LOCAL != 0
}

@(private) SNAPSHOT_NAME :: "specialist-catalog.json"
@(private) LOCK_EXCLUSIVE_NONBLOCK :: i32(2 | 4)

Status :: enum {
 Ok, Busy, Stale, Uninitialized, Unsafe_Path, Unsafe_Destination, Catalog_Refused,
 Recovery_Required, Too_Large, Cancelled, Write_Failed, Replaced_Unsynced, Out_Of_Memory,
}

// Cancellation checkpoints of one refresh, in order.
Stage :: enum { Fenced, Staging, Staged, Rename, Parent_Sync }

// working_dir and state_root are absolute and clean (see resolve_path). An empty
// state_root selects the default "state" below the working directory.
// open_directory returns an owned descriptor of a private directory or -1.
// checkpoint may be nil. Returning false cancels before the rename, or reports
// an unconfirmed sync after it.
Request :: struct {
 working_dir, state_root: string,
 open_directory: proc(path: string) -> i32,
 checkpoint: proc(data: rawptr, at: Stage) -> bool,
 checkpoint_data: rawptr,
}

// bytes is owned by allocator. A refused call returns the zero value.
Response :: struct {
 bytes: []u8,
 allocator: mem.Allocator,
}

release :: proc(r: ^Response) {
 if r == nil { return }
 if r.bytes != nil { delete(r.bytes, r.allocator) }
 r^ = {}
}

@(private)
File_Id :: struct { device, inode: u64 }

// working, private (.noko), config and store descriptors.
@(private)
Bound :: struct {
 fds: [4]i32,
 ids: [4]File_Id,
}

@(private) WORKING :: 0
@(private) PRIVATE :: 1
@(private) CONFIG :: 2
@(private) STORE :: 3

@(private)
close_bound :: proc(b: ^Bound) {
 for &fd in b.fds {
  if fd >= 0 { _ = posix.close(posix.FD(fd)) }
  fd = -1
 }
}

@(private)
descriptor_id :: proc(fd: i32) -> (File_Id, bool) {
 st: posix.stat_t
 if posix.fstat(posix.FD(fd), &st) != .OK { return {}, false }
 return {u64(st.st_dev), u64(st.st_ino)}, true
}

@(private)
Presence :: enum { Absent, Present, Unreadable }

@(private)
presence :: proc(parent: i32, name: cstring) -> Presence {
 st: posix.stat_t
 if posix.fstatat(posix.FD(parent), name, &st, {.SYMLINK_NOFOLLOW}) == {} { return .Present }
 if posix.errno() == .ENOENT { return .Absent }
 return .Unreadable
}

// True when ancestor is fd or one of its parents. Any failure counts as contained
// so that the caller refuses.
@(private)
contains :: proc(ancestor: File_Id, fd: i32) -> bool {
 current := i32(posix.openat(posix.FD(fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
 for _ in 0..<256 {
  if current < 0 { return true }
  here, ok := descriptor_id(current)
  if !ok || here == ancestor { break }
  parent := i32(posix.openat(posix.FD(current), "..", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
  _ = posix.close(posix.FD(current))
  current = parent
  if current < 0 { return true }
  above, above_ok := descriptor_id(current)
  if !above_ok { break }
  if above == here {
   _ = posix.close(posix.FD(current))
   return false
  }
 }
 if current >= 0 { _ = posix.close(posix.FD(current)) }
 return true
}

@(private)
open_child :: proc(req: Request, suffix: string) -> i32 {
 path := strings.concatenate({req.working_dir, suffix}, context.allocator)
 defer delete(path, context.allocator)
 return req.open_directory(path)
}

// empty reports a wholly uninitialized default layout with nothing published.
@(private)
open_bound :: proc(req: Request) -> (b: Bound, empty: bool, status: Status) {
 b.fds = {-1, -1, -1, -1}
 success := false
 defer if !success { close_bound(&b) }
 if req.open_directory == nil || req.working_dir == "" { return b, false, .Unsafe_Path }
 b.fds[WORKING] = req.open_directory(req.working_dir)
 if b.fds[WORKING] < 0 { return b, false, .Unsafe_Path }
 private_presence := presence(b.fds[WORKING], ".noko")
 if private_presence == .Unreadable { return b, false, .Unsafe_Path }
 config_presence, snapshot_presence := Presence.Absent, Presence.Absent
 if private_presence == .Present {
  b.fds[PRIVATE] = open_child(req, "/.noko")
  if b.fds[PRIVATE] < 0 { return b, false, .Unsafe_Path }
  config_presence = presence(b.fds[PRIVATE], "config")
  snapshot_presence = presence(b.fds[PRIVATE], SNAPSHOT_NAME)
 }
 explicit := req.state_root != ""
 store_presence := Presence.Present
 if !explicit { store_presence = presence(b.fds[WORKING], "state") }
 if config_presence == .Unreadable || store_presence == .Unreadable || snapshot_presence == .Unreadable { return b, false, .Unsafe_Path }
 if !explicit && config_presence == .Absent && store_presence == .Absent {
  // A published snapshot without its authority is never trusted.
  if snapshot_presence == .Present { return b, false, .Catalog_Refused }
  success = true
  return b, true, .Ok
 }
 if config_presence == .Absent || store_presence == .Absent { return b, false, .Catalog_Refused }
 b.fds[CONFIG] = open_child(req, "/.noko/config")
 if explicit {
  b.fds[STORE] = req.open_directory(req.state_root)
 } else {
  b.fds[STORE] = open_child(req, "/state")
 }
 if b.fds[CONFIG] < 0 || b.fds[STORE] < 0 { return b, false, .Unsafe_Path }
 for fd, i in b.fds {
  id, ok := descriptor_id(fd)
  if !ok { return b, false, .Unsafe_Path }
  b.ids[i] = id
 }
 // The store must be disjoint from the output and configuration directory.
 if contains(b.ids[PRIVATE], b.fds[STORE]) || contains(b.ids[STORE], b.fds[PRIVATE]) { return b, false, .Unsafe_Path }
 success = true
 return b, false, .Ok
}

@(private)
catalog_status :: proc(err: catalog.Error) -> Status {
 #partial switch err {
 case .None: return .Ok
 case .Busy: return .Busy
 case .Unknown: return .Recovery_Required
 case .Out_Of_Memory: return .Out_Of_Memory
 }
 return .Catalog_Refused
}

@(private)
open_owner :: proc(b: Bound) -> (catalog.Owner, Status) {
 root := catalog.Verified_Root{
  store_fd = b.fds[STORE], config_fd = b.fds[CONFIG],
  device = b.ids[STORE].device, inode = b.ids[STORE].inode,
  config_device = b.ids[CONFIG].device, config_inode = b.ids[CONFIG].inode,
 }
 owner, err := catalog.open_reader(root)
 return owner, catalog_status(err)
}

@(private)
enumerate :: proc(owner: ^catalog.Owner, a: mem.Allocator) -> (catalog.Published_Set, Status) {
 set, err := catalog.enumerate_active(owner, catalog.Caller{principal = "local", read = true}, a)
 return set, catalog_status(err)
}

@(private)
project :: proc(set: catalog.Published_Set, a: mem.Allocator) -> ([]u8, Status) {
 cards, err := make([]Card, set.count, a)
 if err != nil { return nil, .Out_Of_Memory }
 defer delete(cards, a)
 for i in 0..<set.count {
  entry := &set.entries[i]
  cards[i] = {workflow_id = string(entry.id[:entry.id_len]), revision = entry.revision}
 }
 sort_cards(cards)
 return encode_reply(cards, a)
}

// list reads current authority. It never consults the published file and never
// writes anything.
list :: proc(req: Request, a: mem.Allocator) -> (Response, Status) {
 b, empty, status := open_bound(req)
 if status != .Ok { return {}, status }
 defer close_bound(&b)
 if empty {
  bytes, encoded := encode_reply(nil, a)
  if encoded != .Ok { return {}, encoded }
  return {bytes, a}, .Ok
 }
 owner, opened := open_owner(b)
 if opened != .Ok { return {}, opened }
 defer _ = catalog.close(&owner)
 set, read := enumerate(&owner, a)
 if read != .Ok { return {}, read }
 defer catalog.release_published(&set)
 bytes, encoded := project(set, a)
 if encoded != .Ok { return {}, encoded }
 return {bytes, a}, .Ok
}

@(private)
Leaf :: struct {
 present: bool,
 id: File_Id,
 digest: [32]u8,
}

// A published leaf must be a caller-owned regular single-link 0600 file.
@(private)
read_leaf :: proc(parent: i32, name: cstring, a: mem.Allocator) -> (Leaf, Status) {
 st: posix.stat_t
 if posix.fstatat(posix.FD(parent), name, &st, {.SYMLINK_NOFOLLOW}) != {} {
  if posix.errno() == .ENOENT { return {}, .Ok }
  return {}, .Unsafe_Destination
 }
 if !posix.S_ISREG(st.st_mode) || st.st_uid != posix.geteuid() || transmute(u16)st.st_mode & 0o7777 != 0o600 || st.st_nlink != 1 || st.st_size > MAX_REPLY_BYTES {
  return {}, .Unsafe_Destination
 }
 fd := i32(posix.openat(posix.FD(parent), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
 if fd < 0 { return {}, .Unsafe_Destination }
 defer _ = posix.close(posix.FD(fd))
 id, ok := descriptor_id(fd)
 if !ok || id != (File_Id{u64(st.st_dev), u64(st.st_ino)}) { return {}, .Unsafe_Destination }
 buf, err := make([]u8, 64 * 1024, a)
 if err != nil { return {}, .Out_Of_Memory }
 defer delete(buf, a)
 hash: sha2.Context_256
 sha2.init_256(&hash)
 total := 0
 for {
  n := posix.read(posix.FD(fd), raw_data(buf), c.size_t(len(buf)))
  if n < 0 { return {}, .Unsafe_Destination }
  if n == 0 { break }
  total += int(n)
  if total > MAX_REPLY_BYTES { return {}, .Unsafe_Destination }
  sha2.update(&hash, buf[:int(n)])
 }
 leaf := Leaf{present = true, id = id}
 sha2.final(&hash, leaf.digest[:])
 return leaf, .Ok
}

@(private)
proceed :: proc(req: Request, at: Stage) -> bool {
 return req.checkpoint == nil || req.checkpoint(req.checkpoint_data, at)
}

@(private)
same_heads :: proc(a, b: catalog.Published_Set) -> bool {
 if a.count != b.count { return false }
 for i in 0..<a.count {
  if a.entries[i] != b.entries[i] { return false }
 }
 return true
}

@(private)
same_roots :: proc(req: Request, held: Bound) -> bool {
 again, empty, status := open_bound(req)
 if status != .Ok { return false }
 defer close_bound(&again)
 return !empty && again.ids == held.ids
}

// refresh publishes a complete verified reply at .noko/specialist-catalog.json.
// Every refusal before the rename keeps the previous file or absence.
refresh :: proc(req: Request, a: mem.Allocator) -> (Response, Status) {
 b, empty, status := open_bound(req)
 if status != .Ok { return {}, status }
 defer close_bound(&b)
 if empty { return {}, .Uninitialized }
 // The .noko directory descriptor is the fence shared by all refresh writers.
 if host_flock(b.fds[PRIVATE], LOCK_EXCLUSIVE_NONBLOCK) != 0 { return {}, .Busy }
 if !local_filesystem(b.fds[PRIVATE]) { return {}, .Unsafe_Destination }
 if !proceed(req, .Fenced) { return {}, .Cancelled }
 before, leaf_status := read_leaf(b.fds[PRIVATE], SNAPSHOT_NAME, a)
 if leaf_status != .Ok { return {}, leaf_status }
 owner, opened := open_owner(b)
 if opened != .Ok { return {}, opened }
 defer _ = catalog.close(&owner)
 set, read := enumerate(&owner, a)
 if read != .Ok { return {}, read }
 defer catalog.release_published(&set)
 bytes, encoded := project(set, a)
 if encoded != .Ok { return {}, encoded }
 published := false
 defer if !published { delete(bytes, a) }

 name: [64]u8
 prefix := ".specialist-catalog."
 copy(name[:], prefix)
 random: [16]u8
 arc4random_buf(&random[0], len(random))
 digits := "0123456789abcdef"
 for value, i in random {
  name[len(prefix)+2*i] = digits[int(value >> 4)]
  name[len(prefix)+2*i+1] = digits[int(value & 15)]
 }
 staging := cstring(&name[0])
 fd := i32(posix.openat(posix.FD(b.fds[PRIVATE]), staging, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
 if fd < 0 { return {}, .Write_Failed }
 staged_id, staged_ok := descriptor_id(fd)
 renamed := false
 // Remove only the file this call created.
 defer {
  _ = posix.close(posix.FD(fd))
  st: posix.stat_t
  if !renamed && staged_ok && posix.fstatat(posix.FD(b.fds[PRIVATE]), staging, &st, {.SYMLINK_NOFOLLOW}) == {} &&
     staged_id == (File_Id{u64(st.st_dev), u64(st.st_ino)}) {
   _ = unlinkat(b.fds[PRIVATE], staging, 0)
  }
 }
 if !staged_ok || posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK { return {}, .Write_Failed }
 if !proceed(req, .Staging) { return {}, .Cancelled }
 used := 0
 for used < len(bytes) {
  remaining := len(bytes) - used
  n := posix.write(posix.FD(fd), raw_data(bytes[used:]), c.size_t(remaining))
  if n <= 0 { return {}, .Write_Failed }
  used += int(n)
 }
 if host_fsync(fd) != 0 { return {}, .Write_Failed }
 expected: [32]u8
 hash: sha2.Context_256
 sha2.init_256(&hash)
 sha2.update(&hash, bytes)
 sha2.final(&hash, expected[:])
 written, written_status := read_leaf(b.fds[PRIVATE], staging, a)
 if written_status == .Out_Of_Memory { return {}, .Out_Of_Memory }
 complete := written_status == .Ok && written.present && written.id == staged_id && written.digest == expected
 if !proceed(req, .Staged) { return {}, .Cancelled }

 // Recheck everything observed while both fences are still held.
 again, again_status := enumerate(&owner, a)
 defer catalog.release_published(&again)
 if again_status == .Out_Of_Memory { return {}, .Out_Of_Memory }
 current, current_status := read_leaf(b.fds[PRIVATE], SNAPSHOT_NAME, a)
 if current_status == .Out_Of_Memory { return {}, .Out_Of_Memory }
 facts := Publish_Facts{
  refresh = true,
  fence_held = true,
  staged_complete = complete,
  destination_same = current_status == .Ok && current == before,
  root_same = same_roots(req, b),
  authority_same = again_status == .Ok && again.authority == set.authority,
  commit_same = again_status == .Ok && again.commit == set.commit,
  heads_same = again_status == .Ok && same_heads(set, again),
 }
 switch decide_publish(facts) {
 case .Busy: return {}, .Busy
 case .Stale: return {}, .Stale
 case .Refuse: return {}, .Write_Failed
 case .Replace:
 }
 if !proceed(req, .Rename) { return {}, .Cancelled }
 if renameatx_np(b.fds[PRIVATE], staging, b.fds[PRIVATE], SNAPSHOT_NAME, 0) != 0 { return {}, .Write_Failed }
 renamed = true
 if !proceed(req, .Parent_Sync) || host_fsync(b.fds[PRIVATE]) != 0 { return {}, .Replaced_Unsynced }
 published = true
 return {bytes, a}, .Ok
}
