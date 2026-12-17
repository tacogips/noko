package runstore

import rs "../runstate"

// Validate a pinned selected image across the reopen durability barrier. The
// caller retains the descriptors and must validate the owner and run directory
// before and after this helper. No workspace or launch authority is returned.
@(private)
validate_selected :: proc(dir, fd: i32, device: u64, uid: u32, checkpoint_revision: u64, checkpoint: Digest) -> (header: rs.Header, summary: Summary, reason: Reason) {
 // The caller already pinned and checked this entry. Losing that binding is
 // ownership loss, including before the first read, and revokes its cursor.
 if !private_named_binding(dir, fd, "journal", .Image, device, uid) {return {}, {}, .Ownership_Lost}
 before, ok := fd_metadata(fd)
 if !ok {return {}, {}, .IO}
 h, s, valid := validate_stream_envelope(fd, before.size, checkpoint_revision, checkpoint, native_transfer)
 if !valid {return {}, {}, .Corrupt}
 if r := sync_selected(fd, dir); r != .None {return {}, {}, r}
 if !private_named_binding(dir, fd, "journal", .Image, device, uid) {return {}, {}, .Ownership_Lost}
 after, found := fd_metadata(fd)
 if !found || !same_inode(before, after) || before.size != after.size {return {}, {}, .Ownership_Lost}
 h2, s2, valid2 := validate_stream_envelope(fd, after.size, checkpoint_revision, checkpoint, native_transfer)
 if !valid2 || h != h2 || s != s2 {return {}, {}, .Corrupt}
 return h, s, .None
}
