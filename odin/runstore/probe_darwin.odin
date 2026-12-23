package runstore

import "core:sys/posix"

// Driver-only filesystem observation shared with runhost. Ordinary builds
// compile nothing from this file except the private pass-through wrappers.
// The wrappers record an attempt before the call, so failed calls count and
// errno is left as the call set it.

@(private)
RUNHOST_DRIVER :: #config(RUNHOST_DRIVER, false)

@(private)
sys_openat :: proc "contextless" (dir: posix.FD, name: cstring, flags: posix.O_Flags, mode: posix.mode_t = {}) -> posix.FD {
 when RUNHOST_DRIVER {probe_note("open", i32(dir), name)}
 return posix.openat(dir, name, flags, mode)
}

@(private)
sys_lstatat :: proc "contextless" (dir: posix.FD, name: cstring, out: ^posix.stat_t) -> posix.result {
 when RUNHOST_DRIVER {
  probe_note("stat", i32(dir), name)
  if errno_value, hit := probe_stat_fault(name); hit {
   io_errno()^ = errno_value
   return .FAIL
  }
 }
 return posix.fstatat(dir, name, out, {.SYMLINK_NOFOLLOW})
}

when RUNHOST_DRIVER {

 PROBE_LIMIT :: 65536

 foreign import probe_libc "system:c"
 @(default_calling_convention = "c")
 foreign probe_libc {
  @(private, link_name = "_exit")
  probe__exit :: proc(code: i32) ---
 }

 @(private)
 probe_fd: i32 = -1
 @(private)
 probe_count: int
 @(private)
 probe_faults: int

 @(private)
 probe_env :: proc "contextless" (key: cstring) -> string {
  value := posix.getenv(key)
  return value == nil ? "" : string(value)
 }

 @(private)
 probe_put :: proc "contextless" (buf: []u8, n: ^int, text: string) {
  for i in 0 ..< len(text) {
   if n^ >= len(buf) {return}
   buf[n^] = text[i]
   n^ += 1
  }
 }

 @(private)
 probe_put_uint :: proc "contextless" (buf: []u8, n: ^int, value: int) {
  digits: [20]u8
  i := len(digits)
  v := value
  for {
   i -= 1
   digits[i] = u8('0' + v % 10)
   v /= 10
   if v == 0 {break}
  }
  probe_put(buf, n, string(digits[i:]))
 }

 // One write per record, so records from concurrent threads stay whole.
 @(private)
 probe_emit :: proc "contextless" (line: string) {
  if probe_fd >= 0 {posix.write(posix.FD(probe_fd), raw_data(line), uint(len(line)))}
 }

 // Open the per-process evidence file named by RH_ACCESS_LOG.
 probe_begin :: proc "contextless" () {
  path := posix.getenv("RH_ACCESS_LOG")
  if path == nil || probe_fd >= 0 {return}
  probe_fd = i32(posix.open(path, {.WRONLY, .CREAT, .EXCL, .APPEND, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
  probe_emit("start\n")
 }

 probe_end :: proc "contextless" () {
  if probe_fd < 0 {return}
  buf: [64]u8
  n := 0
  probe_put(buf[:], &n, "done\t")
  probe_put_uint(buf[:], &n, probe_count)
  probe_put(buf[:], &n, "\n")
  probe_emit(string(buf[:n]))
 }

 // Record one attempt. The directory is named by the kernel from the
 // descriptor at this instant, so descriptor reuse cannot mislead it. A
 // descriptor the kernel cannot name is recorded as "?".
 probe_note :: proc "contextless" (op: string, dir: i32, name: cstring) {
  if probe_fd < 0 {return}
  if probe_count >= PROBE_LIMIT {
   if probe_count == PROBE_LIMIT {
    probe_emit("overflow\n")
    probe_count += 1
   }
   return
  }
  saved := io_errno()^
  defer io_errno()^ = saved
  buf: [2304]u8
  n := 0
  probe_put(buf[:], &n, op)
  probe_put(buf[:], &n, "\t")
  text := name == nil ? "" : string(name)
  if len(text) == 0 || text[0] != '/' {
   path: [1024]u8
   if dir >= 0 && posix.fcntl(posix.FD(dir), transmute(posix.FCNTL_Cmd)i32(50), &path) == 0 {
    probe_put(buf[:], &n, string(cstring(&path[0])))
   } else if dir >= 0 {
    probe_put(buf[:], &n, "?")
   }
   if len(text) != 0 {probe_put(buf[:], &n, "/")}
  }
  probe_put(buf[:], &n, text)
  probe_put(buf[:], &n, "\n")
  probe_count += 1
  probe_emit(string(buf[:n]))
 }

 probe_fault :: proc "contextless" (name: string) -> bool {
  return probe_env("RH_FAULT_POINT") == name
 }

 // RH_STAT_FAULT is NAME:ERRNO:COUNT. The first COUNT lookups of NAME fail.
 probe_stat_fault :: proc "contextless" (name: cstring) -> (errno_value: i32, hit: bool) {
  spec := probe_env("RH_STAT_FAULT")
  if len(spec) == 0 || name == nil {return}
  text := string(name)
  if len(spec) <= len(text) || spec[:len(text)] != text || spec[len(text)] != ':' {return}
  values: [2]int
  field := 0
  for i in len(text) + 1 ..< len(spec) {
   ch := spec[i]
   if ch == ':' {
    field += 1
    if field > 1 {return}
    continue
   }
   if ch < '0' || ch > '9' {return}
   values[field] = values[field] * 10 + int(ch - '0')
  }
  if probe_faults >= values[1] {return}
  probe_faults += 1
  return i32(values[0]), true
 }

 // Named crash and pause cuts for the reservation sequence.
 probe_cut :: proc "contextless" (name: string) {
  if probe_env("RH_CUT_EXIT") == name {probe__exit(42)}
  if probe_env("RH_CUT_PAUSE") == name {posix.raise(posix.Signal(posix.SIGSTOP))}
 }
}
