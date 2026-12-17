#+build darwin
package main

// Offline Claude fixture wrapper. The pinned vendor fixture only accepts
// --model in its "model" scenario, while worker.execute always passes the
// request model. This wrapper records an independent launch marker and the
// fixture pid in the scenario cwd, strips the "--model <value>" pair for
// every scenario except "model", and execs the real fixture binary located
// beside the scenario directory (.raven/agentpolicy-fixtures/claude).
// Environment and cwd pass through unchanged via execve.

import "core:c"
import "core:os"
import "core:strings"
import posix "core:sys/posix"

foreign import fxenviron "system:c"

@(default_calling_convention = "c")
foreign fxenviron {
 @(link_name = "_NSGetEnviron") fx_environ :: proc() -> ^[^]cstring ---
}

write_file :: proc(name: string, flags: posix.O_Flags, data: string) {
 fd := posix.open(cstring(raw_data(name)), flags, posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IROTH})
 if fd < 0 { return }
 if len(data) > 0 { _ = posix.write(fd, raw_data(data), c.size_t(len(data))) }
 _ = posix.close(fd)
}

main :: proc() {
 buf: [4096]u8
 if posix.getcwd(raw_data(buf[:]), len(buf)) == nil { posix._exit(94) }
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 cwd := string(buf[:n])
 start := 0
 for i in 0 ..< len(cwd) {
  if cwd[i] == '/' { start = i + 1 }
 }
 scenario := cwd[start:]
 write_file("launches", {.WRONLY, .CREAT, .APPEND}, "x\n")
 pid_digits: [16]u8
 pid := int(posix.getpid())
 pi := len(pid_digits)
 if pid == 0 { pi -= 1; pid_digits[pi] = '0' }
 for pid > 0 { pi -= 1; pid_digits[pi] = byte('0' + pid % 10); pid /= 10 }
 write_file("pid", {.WRONLY, .CREAT, .TRUNC}, strings.concatenate({string(pid_digits[pi:]), "\n"}))
 real := strings.concatenate({cwd, "/../claude"})
 args := os.args
 strip := scenario != "model"
 argv := make([dynamic]cstring)
 i := 0
 for i < len(args) {
  if strip && args[i] == "--model" { i += 2; continue }
  append(&argv, strings.clone_to_cstring(args[i]))
  i += 1
 }
 append(&argv, nil)
 env := fx_environ()^
 _ = posix.execve(strings.clone_to_cstring(real), raw_data(argv[:]), env)
 posix._exit(127)
}
