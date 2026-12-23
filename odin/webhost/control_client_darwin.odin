#+build darwin
package webhost

// The one-shot control client. It creates, repairs and retries nothing and
// never signals the published PID.

import "core:encoding/json"
import "core:mem"
import "core:sys/posix"
import "core:time"
import "../envlive"
import lw "../localweb"

Control_Error :: enum u8 {
	None,
	Not_Running,
	Unsafe,
	Stale_Publication,
	Timeout,
	Invalid_Reply,
}

@(private)
client_dir :: proc(parent: i32, name: string) -> (i32, Control_Error) {
	cname: [256]u8
	if parent < 0 || len(name) >= len(cname) {return -1, .Unsafe}
	copy(cname[:], name)
	st: posix.stat_t
	if posix.fstatat(posix.FD(parent), cstring(&cname[0]), &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return -1, .Not_Running if posix.errno() == .ENOENT else .Unsafe
	}
	fd := open_dir(parent, name, false)
	if fd < 0 {return -1, .Unsafe}
	return fd, .None
}

// The live publication must name the process at the other end of the socket.
@(private)
published_by :: proc(state: i32, pid: i32) -> bool {
	record: [lw.RECORD_MAX + 1]u8
	defer mem.zero_explicit(raw_data(record[:]), len(record))
	n, found := read_private(state, STATE_NAME, record[:])
	if found != .Safe {return false}
	if _, valid := lw.parse_record(record[:n]); !valid {return false}
	value, parse_err := json.parse(record[:n], json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {return false}
	defer json.destroy_value(value)
	object, is_object := value.(json.Object)
	if !is_object {return false}
	published, is_integer := object["pid"].(json.Integer)
	return is_integer && i64(published) == i64(pid)
}

@(private)
client_exchange :: proc(fd: i32, request: []u8, storage: []u8) -> (int, Control_Error) {
	if !send_all(fd, request) {return 0, .Invalid_Reply}
	// The server may already have closed. The reply decides.
	_ = posix.shutdown(posix.FD(fd), .WR)
	started := time.tick_now()
	used := 0
	for {
		left := CONTROL_DEADLINE - time.tick_since(started)
		if left <= 0 {return 0, .Timeout}
		fds := [1]posix.pollfd{{fd = posix.FD(fd), events = {.IN}}}
		ready := posix.poll(raw_data(fds[:]), 1, i32(left / time.Millisecond) + 1)
		if ready < 0 {
			if posix.errno() == .EINTR {continue}
			return 0, .Invalid_Reply
		}
		if ready == 0 {return 0, .Timeout}
		if used == len(storage) {return 0, .Invalid_Reply}
		room: int = len(storage) - used
		got := posix.recv(posix.FD(fd), raw_data(storage[used:]), uint(room), {})
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return 0, .Invalid_Reply
		}
		if got == 0 {return used, .None}
		used += int(got)
	}
}

// Ask the running owner for one status or reload. reply.identity borrows storage.
// reply is meaningful only when the result is None.
environment_control :: proc(
	home, profile: string,
	verb: envlive.Verb,
	identity: string,
	storage: ^[CONTROL_MAX + 1]u8,
) -> (reply: Control_Reply, err: Control_Error) {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	request_buf: [512]u8
	size, encoded := encode_request(request_buf[:], {verb, profile, identity})
	if !encoded {return {}, .Invalid_Reply}

	root := open_home(home)
	if root < 0 {return {}, .Not_Running}
	defer close_fd(root)
	state, state_err := client_dir(root, STATE_DIR)
	if state_err != .None {return {}, state_err}
	defer close_fd(state)
	parent, parent_err := client_dir(state, CONTROL_PARENT)
	if parent_err != .None {return {}, parent_err}
	defer close_fd(parent)
	dir, dir_err := client_dir(parent, profile)
	if dir_err != .None {return {}, dir_err}
	defer close_fd(dir)

	entry, found, missing := socket_entry(dir)
	if !found {return {}, .Not_Running if missing else .Unsafe}
	if !private_socket(entry) {return {}, .Unsafe}
	fd := new_socket()
	if fd < 0 {return {}, .Unsafe}
	defer close_fd(fd)
	connected, dead := connect_in(dir, fd)
	if !connected {return {}, .Not_Running if dead else .Unsafe}
	if !peer_is_owner(fd) {return {}, .Unsafe}
	pid, known := peer_pid(fd)
	if !known {return {}, .Unsafe}
	if !published_by(state, pid) {return {}, .Stale_Publication}

	used, exchange_err := client_exchange(fd, request_buf[:size], storage[:])
	if exchange_err != .None {return {}, exchange_err}
	decoded, valid := decode_reply(storage[:used])
	if !valid || (decoded.code == .Ok && decoded.identity != identity) {return {}, .Invalid_Reply}
	return decoded, .None
}
