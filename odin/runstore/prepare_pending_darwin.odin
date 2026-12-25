package runstore

import rs "../runstate"
import "core:sys/posix"

// One candidate synchronization: file flush plus volume flush. Package
// tests inject failures through this seam; production always uses
// native_pre_sync. Private so external importers cannot skip the barriers.
@(private)
Sync_Fn :: #type proc "contextless" (fd: i32) -> Reason

@(private)
native_pre_sync :: proc "contextless" (fd: i32) -> Reason {
 if posix.fsync(posix.FD(fd)) != .OK {return .IO}
 return fullsync(fd)
}

// Flush the candidate, then validate the complete synced image once. The
// caller retains the descriptor, checks owner and directory bindings, and
// must close it once and recheck the name before attempting rename. `pin_out`
// receives the window pin of the validated image, only on success.
@(private)
prepare_pending :: proc(dir, fd: i32, device: u64, uid: u32, expected_header: rs.Header, expected: Summary, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, sync: Sync_Fn = nil, pin_out: ^Window_Pin = nil) -> Reason {
 // This descriptor was already created and verified by this owner. Losing
 // its binding is ambiguity in an in-flight publication, not an initial
 // policy rejection; callers must revoke the owner and cursor.
 if !private_named_binding(dir, fd, "pending", .Image, device, uid) {return .Ownership_Lost}
 before, ok := fd_metadata(fd)
 if !ok {return .IO}
 if r := (sync != nil ? sync(fd) : native_pre_sync(fd)); r != .None {return r}
 if !private_named_binding(dir, fd, "pending", .Image, device, uid) {return .Ownership_Lost}
 after, found := fd_metadata(fd)
 if !found || !same_inode(before, after) || before.size != after.size {return .Ownership_Lost}
 pin: Window_Pin
 header, summary, valid := validate_stream_prefixes_checked(fd, after.size, 0, {}, 0, nil, 0, nil, native_transfer, cancel, cancel_ctx, pin_out = &pin)
 if valid != .None {return valid}
 if header != expected_header || summary != expected {return .Corrupt}
 if pin_out != nil {pin_out^ = pin}
 return .None
}
