package runstore

// Darwin F_GETPATH returns the opened object's path. A no-follow stat and
// identity comparison are still required: spelling alone grants no authority.
import "core:sys/posix"

@(private)
exact_basename :: proc "contextless" (path: string, expected: string) -> bool {
 if len(expected) == 0 {return false}
 end := 0
 for end < len(path) && path[end] != 0 {end += 1}
 // A full buffer without a terminating NUL is not a verified path.
 if end == len(path) || end == 0 {return false}
 start := end
 for start > 0 && path[start-1] != '/' {start -= 1}
 if start == 0 || end-start != len(expected) {return false}
 for i in 0..<len(expected) {
  if expected[i] == '/' || expected[i] == 0 || path[start+i] != expected[i] {return false}
 }
 return true
}

@(private)
verified_basename :: proc "contextless" (fd: i32, expected: string) -> bool {
 if fd < 0 {return false}
 path: [1024]u8
 if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(50), &path) != 0 {return false} // F_GETPATH
 return exact_basename(string(path[:]), expected)
}

// Public spelling of the run directory name for verified opens in other
// packages. It grants no authority. Callers must verify the opened directory.
run_directory_name :: proc "contextless" (id: u64) -> (name: [16]u8, ok: bool) {
 return run_name(id)
}

// A run directory name has exactly sixteen lowercase hexadecimal digits.
@(private)
run_name :: proc "contextless" (id: u64) -> (name: [16]u8, ok: bool) {
 if id == 0 {return {}, false}
 value := id
 digits := "0123456789abcdef"
 for i in 0..<16 {
  name[15-i] = digits[int(value & 15)]
  value >>= 4
 }
 return name, true
}
