package main

// Independent public consumer of odin/specialistcatalog. It owns its directory
// opener, mutates its borrowed request after the call, releases twice and fails
// on any leak or bad free.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import sc "../../../odin/specialistcatalog"

open_private_directory :: proc(path: string) -> i32 {
 name := strings.clone_to_cstring(path, context.allocator)
 defer delete(name, context.allocator)
 fd := i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
 if fd < 0 { return -1 }
 st: posix.stat_t
 if posix.fstat(posix.FD(fd), &st) != .OK || st.st_uid != posix.geteuid() || transmute(u16)st.st_mode & 0o7777 != 0o700 {
  _ = posix.close(posix.FD(fd))
  return -1
 }
 return fd
}

consume :: proc(working_argument: string, a: mem.Allocator) -> bool {
 working := strings.clone(working_argument, a)
 defer delete(working, a)
 request := sc.Request{working_dir = working, open_directory = open_private_directory}
 response, status := sc.list(request, a)
 defer sc.release(&response)
 if status != .Ok { return false }
 before := strings.clone(string(response.bytes), a)
 defer delete(before, a)
 // The result must not borrow the request.
 mem.set(raw_data(working), 'x', len(working))
 if string(response.bytes) != before { return false }
 if _, err := os.write_string(os.stdout, before); err != nil { return false }
 sc.release(&response)
 sc.release(&response)
 return response.bytes == nil
}

main :: proc() {
 if len(os.args) != 2 { os.exit(2) }
 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, context.allocator)
 context.allocator = mem.tracking_allocator(&track)
 ok := consume(os.args[1], context.allocator)
 leaks, bad := len(track.allocation_map), len(track.bad_free_array)
 mem.tracking_allocator_destroy(&track)
 if !ok || leaks != 0 || bad != 0 { os.exit(1) }
}
