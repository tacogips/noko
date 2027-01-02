#+build darwin
package webhost

import "core:mem"
import "core:sys/posix"
import "core:time"
import lw "../localweb"
import wl "../webauth/local"

foreign import account_libc "system:c"

@(default_calling_convention = "c")
foreign account_libc {
	@(private, link_name = "acl_get_fd_np")
	account_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	account_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "renameatx_np")
	account_rename_exclusive :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

// Descriptors retain each identity across rename and removal, from startup
// through drain and discovery withdrawal. The socket name is pinned by Control.
@(private)
Account_Custody :: struct {
	home: string, // borrowed for serve
	home_chain: wl.Account_Chain,
	home_fd, state, lock, published, control_parent: i32,
	state_missing: bool,
	lock_broken: bool,
}

@(private)
account_custody_init :: proc(c: ^Account_Custody, home: string) {
	c^ = {home = home, home_fd = -1, state = -1, lock = -1, published = -1, control_parent = -1}
}

@(private)
account_close_fd :: proc(fd: i32) -> bool {
	return fd < 0 || posix.close(posix.FD(fd)) == .OK
}

@(private)
account_custody_close :: proc(c: ^Account_Custody) -> bool {
	ok := true
	for fd in ([5]i32{c.published, c.lock, c.control_parent, c.state, c.home_fd}) {
		ok = account_close_fd(fd) && ok
	}
	account_custody_init(c, "")
	return ok
}

@(private)
account_identity :: proc(st: posix.stat_t) -> wl.Account_Pin {
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

@(private)
account_same_file :: proc(a, b: posix.stat_t) -> bool {
	return account_identity(a) == account_identity(b) &&
	       a.st_birthtimespec == b.st_birthtimespec && a.st_gen == b.st_gen
}

@(private)
account_no_acl :: proc(fd: i32) -> bool {
	posix.set_errno(.NONE)
	acl := account_acl_get(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl == nil {return posix.errno() == .ENOENT}
	_ = account_acl_free(acl)
	return false
}

@(private)
account_path_exact :: proc(fd: i32, path: string) -> bool {
	absolute: [posix.PATH_MAX]u8
	return len(path) < len(absolute) &&
	       posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(50), &absolute) == 0 && // F_GETPATH
	       string(absolute[:len(path)]) == path && absolute[len(path)] == 0
}

// Reopen HOME from / and retain the identity of every component. An exact
// spelling plus the descriptor chain also rules out case aliases on Darwin.
@(private)
account_walk_home :: proc(path: string, chain: ^wl.Account_Chain) -> i32 {
	chain^ = {}
	if len(path) < 2 || len(path) >= posix.PATH_MAX || path[0] != '/' {return -1}
	flags := posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}
	fd := i32(posix.open("/", flags))
	if fd < 0 {return -1}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' && path[i] != 0 {continue}
		part := path[start:i]
		if part == "" || part == "." || part == ".." || len(part) > 255 ||
		   (i < len(path) && path[i] == 0) || chain.count >= len(chain.ids) - 1 {
			_ = account_close_fd(fd)
			return -1
		}
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) != .OK {
			_ = account_close_fd(fd)
			return -1
		}
		chain.ids[chain.count] = account_identity(st)
		chain.count += 1
		name: [256]u8
		copy(name[:255], part)
		next := i32(posix.openat(posix.FD(fd), cstring(&name[0]), flags))
		if !account_close_fd(fd) || next < 0 {
			_ = account_close_fd(next)
			return -1
		}
		fd, start = next, i + 1
	}
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !account_path_exact(fd, path) {
		_ = account_close_fd(fd)
		return -1
	}
	chain.ids[chain.count] = account_identity(st)
	chain.count += 1
	return fd
}

@(private)
account_chain_has :: proc(chain: ^wl.Account_Chain, id: wl.Account_Pin) -> bool {
	for entry in chain.ids[:chain.count] {
		if entry == id {return true}
	}
	return false
}

@(private)
account_home_current :: proc(c: ^Account_Custody) -> bool {
	chain: wl.Account_Chain
	fresh := account_walk_home(c.home, &chain)
	return fresh >= 0 && account_close_fd(fresh) && chain == c.home_chain &&
	       account_path_exact(c.home_fd, c.home)
}

@(private)
account_entry_matches :: proc(dir: i32, name: cstring, fd: i32, mode: u32) -> bool {
	if _, ok := entry_ok(fd, mode); !ok || !account_no_acl(fd) {return false}
	held, named: posix.stat_t
	return posix.fstat(posix.FD(fd), &held) == .OK &&
	       posix.fstatat(posix.FD(dir), name, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
	       account_same_file(held, named) && held.st_mode == named.st_mode &&
	       held.st_uid == named.st_uid && held.st_nlink == named.st_nlink
}

@(private)
account_state_disjoint :: proc(c: ^Account_Custody, auth: ^wl.Account_Preflight) -> bool {
	state: posix.stat_t
	return posix.fstat(posix.FD(c.state), &state) == .OK &&
	       !account_chain_has(&auth.chain, account_identity(state))
}

// Check ancestors before creating .noko. If .noko already exists, also check
// its identity against the auth chain, including the auth root itself.
@(private)
account_home_disjoint :: proc(c: ^Account_Custody, auth: ^wl.Account_Preflight) -> bool {
	c.home_fd = account_walk_home(c.home, &c.home_chain)
	if c.home_fd < 0 || account_chain_has(&c.home_chain, auth.chain.ids[auth.chain.count - 1]) {return false}
	st: posix.stat_t
	if posix.fstatat(posix.FD(c.home_fd), STATE_DIR, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		c.state_missing = posix.errno() == .ENOENT
		return c.state_missing
	}
	c.state = open_dir(c.home_fd, STATE_DIR, false)
	return account_entry_matches(c.home_fd, STATE_DIR, c.state, MODE_DIR_PRIVATE) &&
	       account_state_disjoint(c, auth)
}

@(private)
account_open_state :: proc(c: ^Account_Custody, auth: ^wl.Account_Preflight) -> bool {
	if !account_home_current(c) {return false}
	if c.state_missing {c.state = open_dir(c.home_fd, STATE_DIR, true)}
	return account_entry_matches(c.home_fd, STATE_DIR, c.state, MODE_DIR_PRIVATE) &&
	       account_state_disjoint(c, auth)
}

@(private)
account_pin_control :: proc(c: ^Account_Custody, control: ^Control) -> bool {
	c.control_parent = open_dir(c.state, CONTROL_PARENT, false)
	return account_entry_matches(c.state, CONTROL_PARENT, c.control_parent, MODE_DIR_PRIVATE) &&
	       account_entry_matches(c.control_parent, "default", control.dir, MODE_DIR_PRIVATE) &&
	       account_entry_matches(control.dir, CONTROL_LOCK, control.lock, MODE_FILE_PRIVATE) &&
	       socket_is_ours(control)
}

@(private)
Account_Lock_State :: enum {failed, busy, checked}

@(private)
account_try_lock :: proc(host: ^Account_Host) -> Account_Lock_State {
	c := &host.custody
	if c.lock < 0 || c.lock_broken ||
	   !account_entry_matches(c.state, LOCK_NAME, c.lock, MODE_FILE_PRIVATE) {return .failed}
	if wh_flock(c.lock, 2 | 4) == 0 {return .checked} // LOCK_EX | LOCK_NB
	err := posix.errno()
	return .busy if err == .EAGAIN || err == .EINTR else .failed
}

@(private)
account_unlock :: proc(host: ^Account_Host) {
	if wh_flock(host.custody.lock, 8) == 0 {return} // LOCK_UN
	host.custody.lock_broken = true
	_ = lw.account_pins(&host.guard, {.publication_lock})
	_ = lw.account_observe(&host.guard, .poll, .checked)
}

@(private)
account_record_bytes :: proc(fd: i32, record: []u8) -> bool {
	buffer: [lw.RECORD_BUF + 1]u8
	defer mem.zero_explicit(raw_data(buffer[:]), len(buffer))
	if len(record) >= len(buffer) {return false}
	total := 0
	// Bound interruptions as well as bytes so this cut cannot hold the lock
	// indefinitely. Read one extra byte to prove EOF at the required length.
	for _ in 0 ..< len(buffer) + 16 {
		got := posix.pread(posix.FD(fd), raw_data(buffer[total:]), uint(len(buffer) - total), posix.off_t(total))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got < 0 {return false}
		if got == 0 {return total == len(record) && string(buffer[:total]) == string(record)}
		total += int(got)
		if total > len(record) {return false}
	}
	return false
}

// Called under the pinned lock. A foreign name is left alone even when its
// bytes happen to equal ours. The descriptor prevents inode reuse.
@(private)
account_record_current :: proc(host: ^Account_Host) -> lw.Account_Record_Observation {
	c := &host.custody
	named: posix.stat_t
	if posix.fstatat(posix.FD(c.state), STATE_NAME, &named, {.SYMLINK_NOFOLLOW}) != .OK {
		return .missing if posix.errno() == .ENOENT else .other
	}
	if account_entry_matches(c.state, STATE_NAME, c.published, MODE_FILE_PRIVATE) &&
	   account_record_bytes(c.published, host.record) &&
	   account_entry_matches(c.state, STATE_NAME, c.published, MODE_FILE_PRIVATE) {
		return .exact
	}
	return .other
}

@(private)
account_cleanup_pins :: proc(c: ^Account_Custody) -> lw.Account_Pin_Failures {
	failures: lw.Account_Pin_Failures
	if !account_home_current(c) || !account_entry_matches(c.home_fd, STATE_DIR, c.state, MODE_DIR_PRIVATE) {
		failures += {.state_directory}
	}
	if !account_entry_matches(c.state, LOCK_NAME, c.lock, MODE_FILE_PRIVATE) {
		failures += {.publication_lock}
	}
	return failures
}

// A busy lock permits checking the independent pins, while the record stays
// unobserved. Both standard authority predicates must also hold when published.
@(private)
account_sample :: proc(host: ^Account_Host, locked: bool) {
	c, control := &host.custody, &host.control
	failures := account_cleanup_pins(c)
	if wl.account_preflight_revalidate(&host.auth, host.allocator) != .None {
		failures += {.control_authority}
	}
	if !account_entry_matches(c.state, CONTROL_PARENT, c.control_parent, MODE_DIR_PRIVATE) ||
	   !account_entry_matches(c.control_parent, "default", control.dir, MODE_DIR_PRIVATE) {
		failures += {.control_directory}
	}
	if !account_entry_matches(control.dir, CONTROL_LOCK, control.lock, MODE_FILE_PRIVATE) {
		failures += {.control_lock}
	}
	socket, found, _ := socket_entry(control.dir)
	if !found || socket != control.identity || !socket_is_ours(control) {failures += {.control_socket}}
	if locked {
		if c.published >= 0 {
			if !serve_stopping() && !control_authority(control) {failures += {.control_authority}}
			if !publication_live(c.state, host.record) {failures += {.publication_live}}
		}
		observation := account_record_current(host)
		_ = lw.account_record_observed(&host.guard, observation)
		if c.published >= 0 && observation != .exact {failures += {.published_file}}
	}
	_ = lw.account_pins(&host.guard, failures)
}

// Create a private, exclusive stage and publish only into an absent name.
// Foreign stages are skipped. Keep a read descriptor across the rename.
@(private)
account_create_record :: proc(host: ^Account_Host) -> bool {
	c, record := &host.custody, host.record
	RENAME_EXCL :: 4
	for stage in ([4]cstring{".account-web.0.tmp", ".account-web.1.tmp", ".account-web.2.tmp", ".account-web.3.tmp"}) {
		writer := i32(posix.openat(posix.FD(c.state), stage, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
		                          transmute(posix.mode_t)u16(0o600)))
		if writer < 0 {
			if posix.errno() == .EEXIST {continue}
			return false
		}
		staged: posix.stat_t
		pinned := posix.fstat(posix.FD(writer), &staged) == .OK
		written := pinned && posix.fchmod(posix.FD(writer), transmute(posix.mode_t)u16(0o600)) == .OK &&
		           account_entry_matches(c.state, stage, writer, MODE_FILE_PRIVATE) &&
		           write_fd(writer, record) && posix.fsync(posix.FD(writer)) == .OK
		reader := i32(-1)
		if written {reader = i32(posix.openat(posix.FD(c.state), stage, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))}
		held: posix.stat_t
		ours := reader >= 0 && posix.fstat(posix.FD(reader), &held) == .OK && account_same_file(staged, held)
		if close_stage(writer) && ours && account_record_bytes(reader, record) {
			account_sample(host, true)
			if lw.account_publish_allowed(host.guard) && !serve_stopping() &&
			   account_entry_matches(c.state, stage, reader, MODE_FILE_PRIVATE) &&
			   account_rename_exclusive(c.state, stage, c.state, STATE_NAME, RENAME_EXCL) == 0 {
				c.published = reader
				return true
			}
		}
		named: posix.stat_t
		if pinned && posix.fstatat(posix.FD(c.state), stage, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		   account_same_file(staged, named) {
			_ = posix.unlinkat(posix.FD(c.state), stage, {})
		}
		_ = account_close_fd(reader)
		return false
	}
	return false
}

@(private)
account_withdraw :: proc(host: ^Account_Host) -> bool {
	if !lw.account_cleanup_lock_needed(host.guard) {
		_ = lw.account_unpublish(&host.guard, .checked)
		return true
	}
	// A bounded wait for cleanup only. Service never waits for this lock.
	lock := account_try_lock(host)
	for _ in 0 ..< 1000 {
		if lock != .busy {break}
		time.sleep(5 * time.Millisecond)
		lock = account_try_lock(host)
	}
	if lock != .checked {
		_ = lw.account_unpublish(&host.guard, .lock_error)
		return false
	}
	c := &host.custody
	_ = lw.account_pins(&host.guard, account_cleanup_pins(c))
	_ = lw.account_record_observed(&host.guard, account_record_current(host))
	outcome := lw.Account_Unpublish.checked
	if lw.account_unlink_allowed(host.guard) && posix.unlinkat(posix.FD(c.state), STATE_NAME, {}) != .OK {
		outcome = .unlink_error
	}
	removed := lw.account_unpublish(&host.guard, outcome) != .cleanup_error
	account_unlock(host)
	return removed && !c.lock_broken
}
