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

@(private)
fullsync :: proc "contextless" (fd: i32) -> Reason {
 if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0 {return .None}
 return fullsync_reason(io_errno()^)
}
