package runstore

import "core:sys/posix"

// Darwin F_FULLFSYNC requests a volume flush through a retained regular file.
// The caller must validate and retain both bindings across this barrier. A
// failure gives no authority to expose or acknowledge the selected image.
@(private)
sync_selected :: proc "contextless" (file, directory: i32) -> Reason {
 if file < 0 || directory < 0 {return .Invalid}
 if posix.fsync(posix.FD(file)) != .OK {return .IO}
 if posix.fcntl(posix.FD(file), transmute(posix.FCNTL_Cmd)i32(51)) != 0 {return .Unsupported}
 if posix.fsync(posix.FD(directory)) != .OK {return .IO}
 if posix.fcntl(posix.FD(file), transmute(posix.FCNTL_Cmd)i32(51)) != 0 {return .Unsupported}
 return .None
}
