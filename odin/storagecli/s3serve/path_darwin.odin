#+build darwin
package s3serve

import "core:sys/posix"
import storage "../../storage"
import cli ".."

// Pre-dispatch no-follow metadata check along the requested path. Missing
// components are legitimate: the worker decides absence or creates parents
// for an admitted PUT. It also checks off-path entries and the tree quotas.
path_status :: proc(m: ^Mount, req: storage.Request) -> storage.Status {
	base := m.dir
	owned := posix.FD(-1)
	status := storage.Status.Ok
	pending := req.name
	if req.verb == .List {pending = pending[:len(pending)-1]}
	for i := 0; ; i += 1 {
		if status = mount_live(m); status != .Ok {break}
		seg, more := "", true
		switch i {
		case 0: seg = storage.STORE_CHILD
		case 1: seg = req.bucket
		case: seg, pending, more = cut(pending, "/")
		}
		buf: [storage.MAX_NAME+1]u8
		copy(buf[:], seg)
		name := cstring(&buf[0])
		st: posix.stat_t
		if posix.fstatat(base, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
			if posix.errno() != .ENOENT {status = .Storage}
			break
		}
		if u64(u32(st.st_dev)) != m.grant.dir_dev || st.st_uid != posix.geteuid() ||
		   u32(transmute(posix._mode_t)st.st_mode) & 0o022 != 0 {
			status = .Storage
			break
		}
		dir := posix.S_ISDIR(st.st_mode)
		if !more {
			if req.verb == .List {
				if !dir {status = .Storage}
			} else if !posix.S_ISREG(st.st_mode) || st.st_nlink != 1 {
				status = .Storage
			}
			break
		}
		if !dir {
			status = .Storage
			break
		}
		child := posix.openat(base, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if child < 0 {
			status = .Storage
			break
		}
		opened: posix.stat_t
		same := posix.fstat(child, &opened) == .OK &&
			opened.st_dev == st.st_dev && opened.st_ino == st.st_ino
		closed := cli.close_fd(&owned)
		base, owned = child, child
		if !closed {
			status = .Cleanup_Failed
			break
		}
		if !same {
			status = .Storage
			break
		}
	}
	if !cli.close_fd(&owned) {return .Cleanup_Failed}
	return status
}
