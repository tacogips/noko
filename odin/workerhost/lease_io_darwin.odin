package workerhost

import "base:intrinsics"
import "core:c"
import "core:mem"
import "core:sys/posix"
import placement "../placement"
import store "../placementstore"

@(private)
Lease_Address :: struct {
	len, family: u8,
	port: u16be,
	ip: [4]u8,
	padding: [8]u8,
}

foreign import lease_libc "system:System"

@(default_calling_convention = "c")
foreign lease_libc {
	@(private, link_name = "sysctlbyname")
	lease_sysctl :: proc(name: cstring, out: rawptr, n: ^uint, input: rawptr, input_len: uint) -> c.int ---
	@(private, link_name = "socket")
	lease_socket :: proc(domain, kind, protocol: c.int) -> c.int ---
	@(private, link_name = "connect")
	lease_connect :: proc(fd: c.int, addr: ^Lease_Address, n: u32) -> c.int ---
	@(private, link_name = "accept")
	lease_accept :: proc(fd: c.int, addr: ^Lease_Address, n: ^u32) -> c.int ---
	@(private, link_name = "getsockname")
	lease_sockname :: proc(fd: c.int, addr: ^Lease_Address, n: ^u32) -> c.int ---
	@(private, link_name = "getsockopt")
	lease_sockopt :: proc(fd, level, name: c.int, value: rawptr, size: ^u32) -> c.int ---
}

LEASE_POLL_OUT :: 4
LEASE_AGAIN :: 35
LEASE_IN_PROGRESS :: 36
LEASE_HEARTBEAT_MS :: 250
LEASE_LOOP_MS :: 20

@(private)
lease_elapsed :: proc(start, now, duration: u64) -> bool {
	return now < start || now - start >= duration
}

@(private)
lease_boot :: proc() -> (placement.Lease_Id, bool) {
	buf: [37]u8
	n := uint(len(buf))
	if lease_sysctl("kern.bootsessionuuid", raw_data(buf[:]), &n, nil, 0) != 0 || n != uint(len(buf)) || buf[36] != 0 {
		return {}, false
	}
	text: [32]u8
	at := 0
	for byte, index in buf[:36] {
		if index == 8 || index == 13 || index == 18 || index == 23 {
			if byte != '-' {return {}, false}
			continue
		}
		text[at] = byte + ('a' - 'A') if byte >= 'A' && byte <= 'F' else byte
		at += 1
	}
	id: placement.Lease_Id
	if !unhex(text[:], id[:]) || id == {} {return {}, false}
	return id, true
}

@(private)
lease_nonblocking :: proc(fd: i32) -> bool {
	d := posix.FD(fd)
	flags := posix.fcntl(d, .GETFL)
	return flags >= 0 && posix.fcntl(d, .SETFL, flags | 4) >= 0 && posix.fcntl(d, .SETFD, c.int(1)) >= 0
}

@(private)
lease_poll :: proc(fd: i32, events: c.short, timeout: i32) -> bool {
	poll := Pollfd{fd = fd, events = events}
	return c_poll(&poll, 1, timeout) > 0 && poll.revents != 0
}

@(private)
lease_read_bootstrap :: proc(role: Lease_Record, out: ^Lease_Bootstrap) -> (placement.Digest, bool) {
	buf: [LEASE_BOOTSTRAP_MAX + 5]u8
	defer mem.zero_explicit(&buf, size_of(buf))
	info: posix.stat_t
	if posix.fstat(3, &info) != .OK || transmute(u16)info.st_mode & 0o170000 != 0o010000 || !lease_nonblocking(3) {return {}, false}
	start := now_ms()
	n := 0
	ok := false
	for n < len(buf) && !lease_elapsed(start, now_ms(), 5000) {
		if !lease_poll(3, POLLIN, 20) {continue}
		got := c_read(3, raw_data(buf[n:]), uint(len(buf) - n))
		if got < 0 {
			if c_errno()^ == EINTR || c_errno()^ == LEASE_AGAIN {continue}
			break
		}
		if got == 0 {
			ok = true
			break
		}
		n += got
	}
	closed := c_close(3) == 0
	if !closed || !ok || n < 5 {return {}, false}
	reader := Lease_Decoder{bytes = buf[:n]}
	if lease_decode_uint(&reader, 4) != u64(n - 4) || !lease_decode_bootstrap(buf[4:n], role, out) {return {}, false}
	// The private store keeps the configuration fingerprint, never bootstrap bytes.
	return sha256(buf[4:n]), true
}

@(private)
Lease_Path :: struct {
	canonical: [1024]u8,
	size: int,
}

@(private)
lease_file_check :: proc(root: i32, name: cstring) -> (bool, store.Error) {
	st: posix.stat_t
	rc := posix.fstatat(posix.FD(root), name, &st, {.SYMLINK_NOFOLLOW})
	if rc != .OK && c_errno()^ == 2 {return false, .None}
	if rc != .OK || !private_file(st) {return false, .Corrupt}
	return true, .None
}

@(private)
lease_db_path :: proc(root: i32, path: string, peer, fresh: bool, out: ^Lease_Path) -> store.Error {
	options := [2]cstring{"control.db", "peer.db"}
	journals := [2]cstring{"control.db-journal", "peer.db-journal"}
	forbidden := [4]cstring{"control.db-wal", "control.db-shm", "peer.db-wal", "peer.db-shm"}
	index := int(peer)
	db, err := lease_file_check(root, options[index])
	if err != .None {return err}
	journal, jerr := lease_file_check(root, journals[index])
	if jerr != .None {return jerr}
	other, oerr := lease_file_check(root, options[1 - index])
	if oerr != .None || other {return .Corrupt}
	for name in forbidden {
		exists, e := lease_file_check(root, name)
		if exists || e != .None {return .Corrupt}
	}
	if fresh && (db || journal) {return .Corrupt}
	if !fresh && !db {return .Corrupt if journal else .Missing}
	suffix := "/peer.db" if peer else "/control.db"
	if len(path) > 900 - len(suffix) {return .Invalid}
	out.size = copy(out.canonical[:], path)
	out.size += copy(out.canonical[out.size:], suffix)
	return .None
}

@(private)
lease_root_identity :: proc(root: i32, fingerprint: placement.Digest) -> (store.Lease_Identity, bool) {
	info: posix.stat_t
	if posix.fstat(posix.FD(root), &info) != .OK || !private_dir(info) ||
	   info.st_ino == 0 || u64(info.st_ino) > u64(max(i64)) {return {}, false}
	return {fingerprint, i64(u32(info.st_dev)), i64(info.st_ino)}, true
}

@(private)
lease_lock_root :: proc(root: i32) -> (i32, bool) {
	fresh := root_is_empty(root)
	flags: posix.O_Flags = {.CLOEXEC, .NOFOLLOW, .RDWR}
	if fresh {flags |= {.CREAT, .EXCL}}
	fd := i32(posix.openat(posix.FD(root), "lease-owner", flags, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return -1, false}
	info: posix.stat_t
	if posix.fstat(posix.FD(fd), &info) != .OK || !private_file(info) || !try_lock(fd) ||
	   (fresh && (c_fsync(fd) != 0 || c_fsync(root) != 0)) {
		_ = c_close(fd)
		return -1, false
	}
	return fd, fresh
}

@(private)
lease_listener :: proc(fd: i32) -> bool {
	addr: Lease_Address
	n := u32(size_of(addr))
	kind: c.int
	size := u32(size_of(kind))
	// Darwin returns ENOPROTOOPT for SO_ACCEPTCONN. The first byte of
	// TCP_CONNECTION_INFO is the TCP FSM state (TCPS_LISTEN = 1).
	info: [256]u8
	info_size := u32(len(info))
	return lease_sockname(fd, &addr, &n) == 0 && n == size_of(addr) &&
	       addr.len == size_of(addr) && addr.family == 2 && addr.ip == {127, 0, 0, 1} && addr.port != 0 &&
	       lease_sockopt(fd, 6, 0x106, &info, &info_size) == 0 && info_size >= 1 && info[0] == 1 &&
	       lease_sockopt(fd, 0xffff, 0x1008, &kind, &size) == 0 && kind == 1 && lease_nonblocking(fd)
}

@(private)
Lease_Link_Phase :: enum u8 {Free, Connecting, Challenge, Proof, Confirm, Active}

@(private)
Lease_Link :: struct {
	fd: i32,
	phase: Lease_Link_Phase,
	opened, contact, last_send, queued_at, read_at: u64,
	in_len, out_len, out_pos: int,
	out_kind: Lease_Message,
	input, output: [LEASE_FRAME_MAX + 4]u8,
	session: Lease_Session,
	transcript: Lease_Transcript,
}

@(private)
lease_link_close :: proc(link: ^Lease_Link) -> bool {
	ok := link.phase == .Free || c_close(link.fd) == 0
	mem.zero_explicit(link, size_of(link^))
	return ok
}

@(private)
lease_dial :: proc(link: ^Lease_Link, port: u16, now: u64) -> bool {
	fd := lease_socket(2, 1, 6)
	if fd < 0 {return false}
	if !lease_nonblocking(fd) {
		_ = c_close(fd)
		return false
	}
	addr := Lease_Address{len = size_of(Lease_Address), family = 2, port = u16be(port), ip = {127, 0, 0, 1}}
	rc := lease_connect(fd, &addr, size_of(addr))
	if rc != 0 && c_errno()^ != LEASE_IN_PROGRESS {
		_ = c_close(fd)
		return false
	}
	link.fd, link.phase, link.opened, link.contact = fd, .Connecting, now, now
	if rc == 0 {link.phase = .Challenge}
	return true
}

@(private)
lease_dial_check :: proc(link: ^Lease_Link) -> bool {
	if !lease_poll(link.fd, LEASE_POLL_OUT, 0) {return true}
	err: c.int
	size := u32(size_of(err))
	if lease_sockopt(link.fd, 0xffff, 0x1007, &err, &size) != 0 || err != 0 {return false}
	link.phase = .Challenge
	return true
}

@(private)
lease_queue_raw :: proc(link: ^Lease_Link, bytes: []u8, now: u64) -> bool {
	if link.out_len != 0 || len(bytes) < 1 || len(bytes) > LEASE_FRAME_MAX {return false}
	lease_encode_uint(link.output[:4], u64(len(bytes)))
	copy(link.output[4:], bytes)
	link.out_len, link.queued_at = len(bytes) + 4, now
	return true
}

@(private)
lease_queue :: proc(link: ^Lease_Link, kind: Lease_Message, bytes: []u8, now: u64) -> bool {
	if link.out_len != 0 {return false}
	size := lease_seal(&link.session, kind, bytes, link.output[:])
	if size == 0 {return false}
	link.out_len, link.queued_at, link.out_kind = size, now, kind
	return true
}

@(private)
lease_flush :: proc(link: ^Lease_Link, now: u64) -> bool {
	if link.out_len == 0 {return true}
	if lease_elapsed(link.queued_at, now, placement.LEASE_SILENCE_MS) {return false}
	n := c_write(link.fd, raw_data(link.output[link.out_pos:]), uint(link.out_len - link.out_pos))
	if n < 0 {return c_errno()^ == EINTR || c_errno()^ == LEASE_AGAIN}
	if n == 0 {return false}
	link.out_pos += n
	if link.out_pos == link.out_len {
		link.out_len, link.out_pos, link.last_send, link.out_kind = 0, 0, now, .Invalid
	}
	return true
}

// At most one frame is read per turn, without reading any bytes of its successor.
// The slice expires at lease_consume. Size zero indicates no complete frame.
@(private)
lease_receive :: proc(link: ^Lease_Link, now: u64) -> ([]u8, bool) {
	if link.in_len > 0 && lease_elapsed(link.read_at, now, placement.LEASE_SILENCE_MS) {return nil, false}
	if lease_elapsed(link.contact, now, placement.LEASE_SILENCE_MS) {return nil, false}
	target := 4
	if link.in_len >= 4 {
		d := Lease_Decoder{bytes = link.input[:4]}
		n := lease_decode_uint(&d, 4)
		if n < 1 || n > LEASE_FRAME_MAX {return nil, false}
		target += int(n)
	}
	if link.in_len < target {
		got := c_read(link.fd, raw_data(link.input[link.in_len:]), uint(target - link.in_len))
		if got < 0 {return nil, c_errno()^ == EINTR || c_errno()^ == LEASE_AGAIN}
		if got == 0 {return nil, false}
		if link.in_len == 0 {link.read_at = now}
		link.in_len += got
	}
	if target == 4 || link.in_len != target {return nil, true}
	return link.input[:target], true
}

@(private)
lease_consume :: proc(link: ^Lease_Link, now: u64) {
	link.in_len, link.contact = 0, now
}

@(private)
lease_stop_signal: i32

@(private)
lease_on_stop :: proc "c" (_: posix.Signal) {
	intrinsics.atomic_store(&lease_stop_signal, 1)
}

@(private)
lease_install_signals :: proc() {
	intrinsics.atomic_store(&lease_stop_signal, 0)
	_ = posix.signal(.SIGTERM, lease_on_stop)
	_ = posix.signal(.SIGINT, lease_on_stop)
}

@(private)
lease_stopping :: proc() -> bool {
	return intrinsics.atomic_load(&lease_stop_signal) != 0
}
