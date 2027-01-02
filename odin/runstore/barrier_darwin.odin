package runstore

import "core:sys/posix"

// Darwin F_FULLFSYNC requests a volume flush through a retained regular file.
// The caller must validate and retain both bindings across this barrier. A
// failure gives no authority to expose or acknowledge the selected image.
@(private)
sync_selected :: proc "contextless" (file, directory: i32) -> Reason {
 if file < 0 || directory < 0 {return .Invalid}
 if posix.fsync(posix.FD(file)) != .OK {return .IO}
 if r := fullsync(file); r != .None {return r}
 if posix.fsync(posix.FD(directory)) != .OK {return .IO}
 if r := fullsync(file); r != .None {return r}
 return .None
}

// Only an unsupported-operation result means the volume cannot provide the
// barrier. Any other failure is a transient I/O failure, not proof that the
// storage lacks support.
@(private)
fullsync_reason :: proc "contextless" (errno_value: i32) -> Reason {
 switch errno_value {
 case 45, 102, 22: return .Unsupported // ENOTSUP, EOPNOTSUPP, EINVAL
 case: return .IO
 }
}

// Unit tests may trade the device cache flush for a plain fsync, because no test
// can observe a power loss. Every other build always flushes the device.
when ODIN_TEST {
	@(private) FULL_FLUSH :: #config(NOKO_TEST_FULL_FLUSH, true)
} else {
	@(private) FULL_FLUSH :: true
}

@(private)
fullsync :: proc "contextless" (fd: i32) -> Reason {
 when ODIN_TEST {
  full_flushes += 1
  start := cost_start()
 }
 result: i32
 when FULL_FLUSH {
  result = posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51))
 } else {
  result = i32(posix.fsync(posix.FD(fd)))
 }
 // Read errno before anything else can write it.
 failure: i32
 if result != 0 {failure = io_errno()^}
 when ODIN_TEST {cost_add(&full_flush_ns, start)}
 if result == 0 {return .None}
 return fullsync_reason(failure)
}
