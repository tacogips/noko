#+build darwin
// Durable replacement of the index under the exclusive lock.
package pluginregistry_local

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:sys/posix"
import reg ".."

// A complete synced file under a private name, not yet visible as the index.
@(private)
Staged :: struct {
	name: Path,
	meta: Meta,
}

// Creates a new private file with a unique name, writes and fully syncs it.
// Nothing is left behind on failure.
@(private)
stage_file :: proc(dir: i32, prefix: string, data: []u8) -> (staged: Staged, status: reg.Status) {
	fd: i32 = -1
	for attempt in 0 ..< 64 {
		staged.name = {}
		staged.name.n = len(fmt.bprintf(staged.name.buf[:PATH_CAP], "%s.%d.%d", prefix, int(posix.getpid()), attempt))
		fd = i32(posix.openat(posix.FD(dir), cstring(&staged.name.buf[0]), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 || plr_errno()^ != EEXIST {break}
	}
	if fd < 0 {return staged, .IO}
	open := true
	defer {
		if open {close_fd(fd)}
		if status != .Ok {_ = posix.unlinkat(posix.FD(dir), cstring(&staged.name.buf[0]), {})}
	}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {return staged, .IO}
	meta, private := private_file(fd)
	if !private {return staged, .Unsafe}
	staged.meta = meta
	if fault_hit(.Short_Write) {
		_ = write_all(fd, data[:len(data) / 2])
		return staged, .IO
	}
	if !write_all(fd, data) {return staged, .IO}
	// F_FULLFSYNC is required. A filesystem without it is refused.
	if fault_hit(.File_Sync) || !full_sync(fd) {return staged, .IO}
	open = false
	if posix.close(posix.FD(fd)) != .OK {return staged, .IO}
	return staged, .Ok
}

@(private)
full_sync :: proc(fd: i32) -> bool {
	return posix.fsync(posix.FD(fd)) == .OK && posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0
}

@(private)
run_commit_hook :: proc() {
	when FAULTS {
		if commit_hook != nil {commit_hook()}
	}
}

// The atomic rename is the commit. After it nothing is retried or rolled back.
@(private)
commit_index :: proc(store: ^Store, index: Index, staged: ^Staged, data: []u8, a: runtime.Allocator) -> reg.Status {
	name := cstring(&staged.name.buf[0])
	if fault_hit(.Rename) || posix.renameat(posix.FD(store.dir), name, posix.FD(store.dir), INDEX_NAME) != .OK {
		// An unchanged index proves a clean failure. Anything else is unknown.
		old, _, found, status := read_private(store.dir, INDEX_NAME, reg.MAX_DOCUMENT_BYTES, a)
		defer delete(old, a)
		unchanged := status == .Ok && found == index.found && bytes.equal(old, index.data) && check_current(store) == .Ok
		return unchanged ? .IO : .Uncertain
	}
	if fault_hit(.Dir_Sync) || posix.fsync(posix.FD(store.dir)) != .OK {return .Uncertain}
	if fault_hit(.Reopen) {return .Uncertain}
	current, meta, found, status := read_private(store.dir, INDEX_NAME, reg.MAX_DOCUMENT_BYTES, a)
	defer delete(current, a)
	if status != .Ok || !found || meta.device != staged.meta.device || meta.inode != staged.meta.inode || !bytes.equal(current, data) {
		return .Uncertain
	}
	return check_current(store) == .Ok ? .Ok : .Uncertain
}

@(private)
INDEX_STAGE :: ".registry.stage"

// Only the scratch created here is ever removed.
@(private)
publish :: proc(store: ^Store, index: Index, data: []u8, adm: ^Admission) -> reg.Status {
	staged := stage_file(store.dir, INDEX_STAGE, data) or_return
	run_commit_hook()
	status := revalidate(store, index, adm)
	if status == .Ok {status = commit_index(store, index, &staged, data, adm.allocator)}
	// A committed stage no longer has this name.
	if status != .Ok {_ = posix.unlinkat(posix.FD(store.dir), cstring(&staged.name.buf[0]), {})}
	return status
}
