package runstore

import rs "../runstate"
import "core:sys/posix"

// Validate the complete candidate and flush its data before selection. The
// caller retains the descriptor, checks owner and directory bindings, and
// must close it once and recheck the name before attempting rename.
@(private)
prepare_pending :: proc(dir, fd: i32, device: u64, uid: u32, expected_header: rs.Header, expected: Summary) -> Reason {
 // This descriptor was already created and verified by this owner. Losing
 // its binding is ambiguity in an in-flight publication, not an initial
 // policy rejection; callers must revoke the owner and cursor.
 if !private_named_binding(dir, fd, "pending", .Image, device, uid) {return .Ownership_Lost}
 before, ok := fd_metadata(fd)
 if !ok {return .IO}
 header, summary, valid := validate_stream_envelope(fd, before.size, 0, {}, native_transfer)
 if !valid || header != expected_header || summary != expected {return .Corrupt}
 if posix.fsync(posix.FD(fd)) != .OK {return .IO}
 if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) != 0 {return .Unsupported}
 if !private_named_binding(dir, fd, "pending", .Image, device, uid) {return .Ownership_Lost}
 after, found := fd_metadata(fd)
 if !found || !same_inode(before, after) || before.size != after.size {return .Ownership_Lost}
 h2, s2, valid2 := validate_stream_envelope(fd, after.size, 0, {}, native_transfer)
 if !valid2 || h2 != header || s2 != summary {return .Corrupt}
 return .None
}
