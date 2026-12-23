#+build darwin
package webhost

// Private Unix socket primitives. The socket is always addressed by its short
// name from a verified directory descriptor, selected for this thread only. The
// process working directory never changes and no path is truncated.

import "core:sys/posix"

foreign import control_libc "system:c"

@(default_calling_convention = "c")
foreign control_libc {
	@(private, link_name = "pthread_fchdir_np")
	wh_thread_fchdir :: proc(fd: i32) -> i32 ---
	@(private, link_name = "getpeereid")
	wh_getpeereid :: proc(fd: i32, uid: ^u32, gid: ^u32) -> i32 ---
}

@(private)
CONTROL_PARENT :: "serve-control"
@(private)
CONTROL_SOCKET :: "control.sock"
@(private)
CONTROL_LOCK :: "control.lock"
@(private)
MODE_SOCKET_PRIVATE :: 0o140600

@(private)
Socket_Address :: struct {
	length, family: u8,
	path:           [104]u8,
}

@(private)
Socket_Identity :: struct {
	device, inode: u64,
	mode, uid:     u32,
}

@(private)
socket_address :: proc() -> Socket_Address {
	address := Socket_Address{length = size_of(Socket_Address), family = 1} // AF_UNIX
	name := CONTROL_SOCKET
	copy(address.path[:len(address.path) - 1], name)
	return address
}

// Identity of the socket entry without following a link. missing is true only
// for a proven absence.
@(private)
socket_entry :: proc(dir: i32) -> (identity: Socket_Identity, found, missing: bool) {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), CONTROL_SOCKET, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return {}, false, posix.errno() == .ENOENT
	}
	identity = {u64(u32(st.st_dev)), u64(st.st_ino), u32(transmute(posix._mode_t)st.st_mode), u32(st.st_uid)}
	return identity, true, false
}

@(private)
private_socket :: proc(identity: Socket_Identity) -> bool {
	return identity.mode == MODE_SOCKET_PRIVATE && identity.uid == u32(posix.geteuid())
}

@(private)
new_socket :: proc() -> i32 {
	fd := i32(posix.socket(.UNIX, .STREAM, posix.Protocol(0)))
	if fd < 0 {return -1}
	if posix.fcntl(posix.FD(fd), .SETFD, i32(1)) < 0 {
		close_fd(fd)
		return -1
	}
	return fd
}

@(private)
set_nonblocking :: proc(fd: i32) -> bool {
	O_NONBLOCK_FLAG :: 4
	flags := posix.fcntl(posix.FD(fd), .GETFL)
	return flags >= 0 && posix.fcntl(posix.FD(fd), .SETFL, flags | O_NONBLOCK_FLAG) >= 0
}

@(private)
bind_in :: proc(dir, fd: i32) -> bool {
	address := socket_address()
	if wh_thread_fchdir(dir) != 0 {return false}
	bound := posix.bind(posix.FD(fd), (^posix.sockaddr)(&address), posix.socklen_t(size_of(address))) == .OK
	restored := wh_thread_fchdir(-1) == 0
	return bound && restored
}

@(private)
restrict_in :: proc(dir: i32) -> bool {
	if wh_thread_fchdir(dir) != 0 {return false}
	changed := posix.chmod(CONTROL_SOCKET, transmute(posix.mode_t)u16(0o600)) == .OK
	restored := wh_thread_fchdir(-1) == 0
	return changed && restored
}

// dead reports a proven absent listener.
@(private)
connect_in :: proc(dir, fd: i32) -> (connected, dead: bool) {
	address := socket_address()
	if wh_thread_fchdir(dir) != 0 {return false, false}
	connected = posix.connect(posix.FD(fd), (^posix.sockaddr)(&address), posix.socklen_t(size_of(address))) == .OK
	if !connected {
		code := posix.errno()
		dead = code == .ECONNREFUSED || code == .ENOENT
	}
	if wh_thread_fchdir(-1) != 0 {return false, false}
	return connected, dead
}

@(private)
peer_is_owner :: proc(fd: i32) -> bool {
	uid, gid: u32
	return wh_getpeereid(fd, &uid, &gid) == 0 && uid == u32(posix.geteuid())
}

@(private)
peer_pid :: proc(fd: i32) -> (i32, bool) {
	LOCAL_PEERPID :: 2 // at level SOL_LOCAL == 0
	pid: i32
	length := posix.socklen_t(size_of(pid))
	if posix.getsockopt(posix.FD(fd), 0, posix.Sock_Option(LOCAL_PEERPID), &pid, &length) != .OK {return 0, false}
	return pid, pid > 0
}

@(private)
send_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		left: int = len(data) - done
		sent := posix.send(posix.FD(fd), raw_data(data[done:]), uint(left), {.NOSIGNAL})
		if sent < 0 && posix.errno() == .EINTR {continue}
		if sent <= 0 {return false}
		done += int(sent)
	}
	return true
}
