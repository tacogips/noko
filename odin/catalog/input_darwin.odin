#+build darwin
package catalog

import "core:mem"
import "core:time"
import "core:sys/posix"

// The entire batch is owned by the caller only after every input succeeds.
Input_Batch :: struct {
 items: [8][]u8,
 count: int,
}

free_input_batch :: proc(batch: ^Input_Batch, a: mem.Allocator) {
 for i in 0..<batch.count {
  mem.zero_slice(batch.items[i])
  delete(batch.items[i], a)
 }
 batch^ = {}
}

read_input_batch :: proc(root: i32, paths: []string, cancelled: ^u32, a: mem.Allocator) -> (Input_Batch, Error) {
 batch: Input_Batch
 if len(paths) == 0 || len(paths) > len(batch.items) { return {}, .Invalid_Input_File }
 total := 0
 for path in paths {
  bytes, err := read_input_file(root, path, cancelled, a)
  if err != .None { free_input_batch(&batch, a); return {}, err }
  if len(bytes) > default_limits().max_total_bytes - total {
   mem.zero_slice(bytes); delete(bytes, a)
   free_input_batch(&batch, a); return {}, .Invalid_Input_File
  }
  total += len(bytes)
  batch.items[batch.count] = bytes
  batch.count += 1
 }
 return batch, .None
}

foreign import input_system "system:System"
foreign input_system {
 @(link_name="__error") input_errno :: proc "c" () -> ^i32 ---
 @(link_name="read") input_read :: proc "c" (fd: i32, p: rawptr, n: uint) -> int ---
 when ODIN_ARCH == .arm64 {
  @(link_name="fstatfs") input_statfs :: proc "c" (fd: i32, p: rawptr) -> i32 ---
 } else {
  @(link_name="fstatfs$INODE64") input_statfs :: proc "c" (fd: i32, p: rawptr) -> i32 ---
 }
}

// root is borrowed. The caller owns the returned bytes and must wipe and free them.
read_input_file :: proc(root: i32, path: string, cancelled: ^u32, a: mem.Allocator,
                        deadline: time.Tick = {}, stop: proc() -> bool = nil) -> ([]u8, Error) {
 if root < 0 || len(path) == 0 || len(path) > 4096 { return nil, .Invalid_Input_File }
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = cancelled, deadline = deadline, stop = stop}
 parent := root
 owned: i32 = -1
 defer if owned >= 0 { _ = posix.close(posix.FD(owned)) }
 start := 0
 for i in 0..=len(path) {
  if i < len(path) && path[i] != '/' { if path[i] == 0 { return nil, .Invalid_Input_File }; continue }
  part := path[start:i]
  if len(part) == 0 || part == "." || part == ".." || len(part) > 255 { return nil, .Invalid_Input_File }
  name: [256]u8
  copy(name[:], part)
  leaf := i == len(path)
  flags: posix.O_Flags = {.NOFOLLOW, .CLOEXEC, .NONBLOCK, .NOCTTY}
  if !leaf { flags |= {.DIRECTORY} }
  fd: i32
  for {
   if e := guard_check(&guard); e != .None { return nil, e }
   fd = i32(posix.openat(posix.FD(parent), cstring(&name[0]), flags, {}))
   if fd >= 0 || input_errno()^ != EINTR { break }
  }
  if fd < 0 { return nil, .Invalid_Input_File }
  if owned >= 0 { _ = posix.close(posix.FD(owned)) }
  owned = fd
  parent = fd
  start = i+1
 }
 st: posix.stat_t
 for {
  if e := guard_check(&guard); e != .None { return nil, e }
  if posix.fstat(posix.FD(owned), &st) == {} { break }
  if input_errno()^ != EINTR { return nil, .Invalid_Input_File }
 }
 if !posix.S_ISREG(st.st_mode) { return nil, .Invalid_Input_File }
 if st.st_size < 0 || i64(st.st_size) > i64(default_limits().max_item_bytes) { return nil, .Invalid_Input_File }
 fs: [272]u64
 for {
  if e := guard_check(&guard); e != .None { return nil, e }
  if input_statfs(owned, raw_data(fs[:])) == 0 { break }
  if input_errno()^ != EINTR { return nil, .Invalid_Input_File }
 }
 if u32(fs[8]) & MNT_LOCAL == 0 { return nil, .Invalid_Input_File }
 buf, err := make([]u8, default_limits().max_item_bytes + 1, a)
 if err != nil { return nil, .Out_Of_Memory }
 total := 0
 for total < len(buf) {
  if e := guard_check(&guard); e != .None { mem.zero_slice(buf); delete(buf, a); return nil, e }
  n := input_read(owned, &buf[total], uint(len(buf)) - uint(total))
  if n > 0 { total += n; continue }
  if n == 0 { break }
  if input_errno()^ == EINTR { continue }
  mem.zero_slice(buf); delete(buf, a); return nil, .Invalid_Input_File
 }
 if total > default_limits().max_item_bytes || i64(total) != i64(st.st_size) { mem.zero_slice(buf); delete(buf, a); return nil, .Invalid_Input_File }
 result, alloc_err := make([]u8, total, a)
 if alloc_err != nil { mem.zero_slice(buf); delete(buf, a); return nil, .Out_Of_Memory }
 copy(result, buf[:total])
 mem.zero_slice(buf); delete(buf, a)
 return result, .None
}
