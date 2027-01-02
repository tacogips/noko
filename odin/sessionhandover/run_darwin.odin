#+build darwin
package sessionhandover

// Private directory walks and the run ownership lock. No lock file is created
// and no run file is written.

import wb "../workboard"
import runstore "../runstore"
import rs "../runstate"
import "core:sys/posix"

foreign import session_libc "system:c"

@(default_calling_convention = "c")
foreign session_libc {
	@(private, link_name = "__error")
	session_errno :: proc() -> ^i32 ---
}

@(private)
ENOENT :: 2
MAX_PATH :: 1023
@(private)
MAX_NAME :: 255

// Open an absolute path one component at a time without following links.
@(private)
walk_directory :: proc(path: string) -> (fd: i32, ok: bool) {
	if len(path) == 0 || len(path) > MAX_PATH || path[0] != '/' {return -1, false}
	cur := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if cur < 0 {return -1, false}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {continue}
		part := path[start:i]
		start = i + 1
		if part == "" && i == len(path) {break}
		if part == "" || part == "." || part == ".." || len(part) > MAX_NAME {
			posix.close(posix.FD(cur))
			return -1, false
		}
		name: [MAX_NAME + 1]u8
		copy(name[:], part)
		next := i32(posix.openat(posix.FD(cur), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		posix.close(posix.FD(cur))
		if next < 0 {return -1, false}
		cur = next
	}
	return cur, true
}

// The owner must not move while it is live, so a Run stays in its frame.
@(private)
Run :: struct {
	owner: runstore.Owner,
	token: u64,
}

@(private)
run_close :: proc(run: ^Run) {
	if run.token != 0 {_ = runstore.close(&run.owner, run.token)}
	run.token = 0
}

// True when the named entry exists, or when its absence cannot be proved.
@(private)
entry_may_exist :: proc(root: i32, directory, entry: cstring) -> bool {
	dir := i32(posix.openat(posix.FD(root), directory, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if dir < 0 {return session_errno()^ != ENOENT}
	defer posix.close(posix.FD(dir))
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), entry, &st, {.SYMLINK_NOFOLLOW}) == .OK {return true}
	return session_errno()^ != ENOENT
}

// Lock the existing run root and read one run. A zero pin accepts the opened
// directory, which only a binding may do. Any other pin must match exactly.
@(private)
run_open :: proc(run: ^Run, path: string, identity: Run_Identity, pin_device, pin_inode: u64) -> (facts: wb.Run_Facts, o: Outcome) {
	root, ok := walk_directory(path)
	if !ok {return {}, {fault = .Unsafe_Run_Store}}
	defer posix.close(posix.FD(root))
	st: posix.stat_t
	if posix.fstat(posix.FD(root), &st) != .OK {return {}, {fault = .Unsafe_Run_Store}}
	device, inode := u64(u32(st.st_dev)), u64(st.st_ino)
	if pin_inode != 0 && (device != pin_device || inode != pin_inode) {return {}, {fault = .Unsafe_Run_Store}}
	token, status := runstore.acquire_existing(&run.owner, root, device, inode)
	if status.reason != .None {
		return {}, {fault = status.reason == .Busy ? Fault.Busy : Fault.Unsafe_Run_Store}
	}
	run.token = token

	wanted := rs.Identity{run_id = identity.run_id, definition = identity.definition, policy = identity.policy}
	summary, inspected := runstore.inspect(&run.owner, token, wanted, 0, {})
	if inspected.reason == .Identity_Mismatch {return {}, {why = .Run_Mismatch}}
	if inspected.reason != .None {return {}, {fault = .Run_Unavailable}}

	digits := "0123456789abcdef"
	plain: [17]u8
	host: [19]u8
	host[0], host[1] = 'h', '-'
	value := identity.run_id
	for i in 0 ..< 16 {
		plain[15 - i] = digits[int(value & 15)]
		host[17 - i] = plain[15 - i]
		value >>= 4
	}
	// A staged image means an unconfirmed commit that needs recovery first.
	if entry_may_exist(run.owner.root_fd, cstring(&plain[0]), "pending") {return {}, {fault = .Run_Unconfirmed}}
	cancelled := entry_may_exist(run.owner.root_fd, cstring(&host[0]), "cancel")

	facts = wb.Run_Facts {
		device     = device,
		inode      = inode,
		run_id     = summary.identity.run_id,
		definition = summary.identity.definition,
		policy     = summary.identity.policy,
		revision   = summary.revision,
		digest     = summary.digest,
		terminal   = cancelled || summary.terminal.cause != .None,
	}
	return
}
