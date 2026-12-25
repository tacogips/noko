#+test
#+build darwin
package catalog
import "core:testing"
import "core:sys/posix"
foreign import test_input_system "system:System"
foreign test_input_system {
 @(link_name="write") input_test_write :: proc "c" (fd: i32, p: rawptr, n: uint) -> int ---
 @(link_name="mkfifoat") input_test_fifo :: proc "c" (fd: i32, name: cstring, mode: u16) -> i32 ---
 @(link_name="symlinkat") input_test_symlink :: proc "c" (target: cstring, fd: i32, name: cstring) -> i32 ---
}
@(test)
input_snapshot_cases :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 path: [4096]u8
 dir := string(tmp)
 copy(path[:], dir); path[len(dir)] = '/'; copy(path[len(dir)+1:], "catalog-input.XXXXXX")
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return }
 root := i32(posix.open(cstring(&path[0]), {}))
 if root < 0 { testing.expect(t, false); return }
 defer _ = posix.close(posix.FD(root))
 fd := i32(posix.openat(posix.FD(root), "file", {.CREAT, .WRONLY, .EXCL}, transmute(posix.mode_t)u16(0o600)))
 if fd < 0 { testing.expect(t, false); return }
 data := "snapshot"
 testing.expect(t, input_test_write(fd, raw_data(data), uint(len(data))) == len(data))
 _ = posix.close(posix.FD(fd))
 bytes, e := read_input_file(root, "file", nil, context.allocator)
 testing.expect(t, e == .None && string(bytes) == data)
 if e == .None { delete(bytes) }
 testing.expect(t, input_test_fifo(root, "pipe", 0o600) == 0)
 batch, batch_error := read_input_batch(root, []string{"file", "pipe"}, nil, context.allocator)
 testing.expect(t, batch_error == .Invalid_Input_File && batch.count == 0)
 good_batch, good_error := read_input_batch(root, []string{"file", "file"}, nil, context.allocator)
 testing.expect(t, good_error == .None && good_batch.count == 2 && string(good_batch.items[0]) == data && string(good_batch.items[1]) == data)
 free_input_batch(&good_batch, context.allocator)
 testing.expect(t, input_test_symlink("file", root, "link") == 0)
 paths := [4]string{"pipe", "link", "../file", "/file"}
 for path in paths {
  _, failure := read_input_file(root, path, nil, context.allocator)
  testing.expect(t, failure == .Invalid_Input_File)
 }
 cancelled: u32 = 1
 _, failure := read_input_file(root, "file", &cancelled, context.allocator)
 testing.expect(t, failure == .Cancelled)
}
