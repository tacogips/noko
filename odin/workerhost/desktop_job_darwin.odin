#+build darwin
package workerhost

import "core:c"
import "core:encoding/endian"
import "core:crypto/sha2"
import "core:sys/posix"

DESKTOP_VERB :: "__desktop-job"
DESKTOP_SLOTS :: 3
DESKTOP_VERSION :: 1 // durable slot image
DESKTOP_WIRE_VERSION :: 2

Desktop_Phase :: enum u8 {
	Empty, Intent, Prepare, Prepared_Ack, Reserved, Start_Ack, Admitted, Finished, Refused,
}

// Fixed-width wire values. All desktop peers use the same version and native
// Darwin byte order. The record has no pointers, text payloads, or padding.
Desktop_File :: struct #packed {device, inode: u64}
Desktop_Binding :: struct #packed {
	mode, scope, selected, active_count: u8,
	app, lifetime, store, config, catalog_store: Desktop_File,
	number, revision, selection, selection_generation: u64,
	catalog_revision: i64,
	member_generation: u64,
	active: [3]u64,
	profile, id: [128]u8,
	authority: [16]u8,
	birth_revision, birth_instance, plan_revision, plan_instance: [32]u8,
	replacement_revision, replacement_instance: [32]u8,
	operation: [32]u8,
}

Desktop_Record :: struct #packed {
	magic: [8]u8,
	version, slot: u8,
	parent, child: i32,
	parent_birth, child_birth, generation, ticket, deadline: u64,
	incarnation, nonce, image, preview, grant, owner: [32]u8,
	binding: Desktop_Binding,
}

Desktop_Frame :: struct #packed {
	record: Desktop_Record,
	phase: Desktop_Phase,
}

DESKTOP_MAGIC :: [8]u8{'N','O','K','O','D','E','S','K'}

Desktop_IO :: enum u8 {Waiting, Ready, Closed}
Desktop_Channel :: struct {
	fd: i32,
	incoming, outgoing: Desktop_Frame,
	read_at, write_at: int,
	sending: bool,
}

foreign import desktop_libc "system:System"

@(default_calling_convention = "c")
foreign desktop_libc {
	@(private, link_name = "socketpair")
	desktop_pair :: proc(domain, kind, protocol: c.int, fds: ^[2]i32) -> c.int ---
	@(private, link_name = "setsockopt")
	desktop_sockopt :: proc(fd, level, name: c.int, value: rawptr, len: u32) -> c.int ---
	@(private, link_name = "getsockopt")
	desktop_getsockopt :: proc(fd, level, name: c.int, value: rawptr, len: ^u32) -> c.int ---
	@(private, link_name = "getpeereid")
	desktop_peereid :: proc(fd: i32, uid, gid: ^u32) -> c.int ---
	@(private, link_name = "recv")
	desktop_recv :: proc(fd: i32, data: rawptr, size: uint, flags: c.int) -> int ---
	@(private, link_name = "proc_pidinfo")
	desktop_pidinfo :: proc(pid, flavor: i32, arg: u64, out: rawptr, size: i32) -> i32 ---
}

desktop_pid :: proc() -> i32 { return c_getpid() }
desktop_parent :: proc() -> i32 { return c_getppid() }

// proc_bsdinfo timestamps distinguish a PID reused by the kernel. A failed
// query requires a separate ESRCH observation before recovery treats it as gone.
desktop_birth :: proc(pid: i32) -> u64 {
	if pid <= 1 {return 0}
	info: [136]u8
	if desktop_pidinfo(pid, 3, 0, &info, len(info)) != len(info) {return 0}
	seconds := endian.unchecked_get_u64le(info[120:128])
	micros := endian.unchecked_get_u64le(info[128:136])
	if seconds == 0 || seconds > (max(u64) - 999999) / 1000000 || micros >= 1000000 {return 0}
	return seconds * 1000000 + micros
}

desktop_gone :: proc(pid: i32, birth: u64) -> bool {
	if pid <= 1 || birth == 0 {return false}
	current := desktop_birth(pid)
	if current != 0 {return current != birth}
	return c_kill(pid, 0) != 0 && posix.errno() == .ESRCH
}

desktop_arg_digest :: proc(args: []string) -> (digest: [32]u8, ok: bool) {
	// The catalog parser preserves its smaller data limits. This bounds custody
	// before allocating or calling the platform's more restrictive exec limit.
	if len(args) < 2 || len(args) > 320 {return {}, false}
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)string("noko-desktop-argv-v1"))
	total := 0
	for arg in args {
		if len(arg) >= 524288 || total > 524288 - len(arg) - 1 {return {}, false}
		for b in transmute([]u8)arg {if b == 0 {return {}, false}}
		total += len(arg) + 1
		n := u64(len(arg))
		sha2.update(&h, (cast(^[8]u8)&n)[:])
		sha2.update(&h, transmute([]u8)arg)
	}
	sha2.final(&h, digest[:])
	return digest, true
}

desktop_bind_channel :: proc(fd: i32) -> bool {
	nosigpipe: i32 = 1
	f := posix.FD(fd)
	return posix.fcntl(f, .SETFD, i32(1)) == 0 &&
		posix.fcntl(f, .SETFL, transmute(i32)posix.O_Flags{.NONBLOCK}) == 0 &&
		desktop_sockopt(fd, 0xffff, 0x1022, &nosigpipe, size_of(nosigpipe)) == 0
}

desktop_socket_pair :: proc() -> (ends: [2]i32, ok: bool) {
	if desktop_pair(1, 1, 0, &ends) != 0 {return {-1, -1}, false}
	if desktop_bind_channel(ends[0]) && desktop_bind_channel(ends[1]) {return ends, true}
	for fd in ends {_ = c_close(fd)}
	return {-1, -1}, false
}

desktop_peer :: proc(fd, parent: i32) -> bool {
	uid, gid: u32
	pid: i32
	n := u32(size_of(pid))
	return parent > 1 && desktop_peereid(fd, &uid, &gid) == 0 && uid == u32(posix.geteuid()) &&
		desktop_getsockopt(fd, 0, 2, &pid, &n) == 0 && n == size_of(pid) && pid == parent
}

desktop_channel_close :: proc(ch: ^Desktop_Channel) -> bool {
	fd := ch.fd
	ch^ = {fd = -1}
	return fd < 0 || c_close(fd) == 0
}

desktop_queue :: proc(ch: ^Desktop_Channel, frame: Desktop_Frame) -> bool {
	if ch.fd < 0 || ch.sending {return false}
	ch.outgoing, ch.sending = frame, true
	return true
}

desktop_flush :: proc(ch: ^Desktop_Channel) -> Desktop_IO {
	if ch.fd < 0 {return .Closed}
	if !ch.sending {return .Ready}
	bytes := (cast(^[size_of(Desktop_Frame)]u8)&ch.outgoing)[:]
	n := c_write(ch.fd, raw_data(bytes[ch.write_at:]), uint(len(bytes)) - uint(ch.write_at))
	if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) {return .Waiting}
	if n <= 0 || n > len(bytes) - ch.write_at {return .Closed}
	ch.write_at += n
	if ch.write_at < len(bytes) {return .Waiting}
	ch.outgoing, ch.write_at, ch.sending = {}, 0, false
	return .Ready
}

desktop_receive :: proc(ch: ^Desktop_Channel) -> (Desktop_Frame, Desktop_IO) {
	if ch.fd < 0 {return {}, .Closed}
	bytes := (cast(^[size_of(Desktop_Frame)]u8)&ch.incoming)[:]
	n := c_read(ch.fd, raw_data(bytes[ch.read_at:]), uint(len(bytes)) - uint(ch.read_at))
	if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) {return {}, .Waiting}
	if n <= 0 || n > len(bytes) - ch.read_at {return {}, .Closed}
	ch.read_at += n
	if ch.read_at < len(bytes) {return {}, .Waiting}
	frame := ch.incoming
	ch.incoming, ch.read_at = {}, 0
	return frame, .Ready
}

desktop_quiet :: proc(ch: ^Desktop_Channel) -> bool {
	if ch.fd < 0 {return false}
	tmp: u8
	// MSG_PEEK. Unexpected bytes after admission are a protocol failure.
	n := desktop_recv(ch.fd, &tmp, 1, 2)
	return n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR)
}

desktop_sleep :: proc() {_ = c_usleep(5000)}

Desktop_Slot_Phase :: enum u8 {Invalid, Idle, Intent, Prepared, Confirmed, Acknowledged}
Desktop_Slot_Record :: struct #packed {
	magic: [8]u8,
	version, slot: u8,
	phase: Desktop_Slot_Phase,
	child: i32,
	child_birth, generation, ticket: u64,
	lifetime: Desktop_File,
	binding: Desktop_Binding,
	checksum: [32]u8,
}

desktop_slot_record :: proc(record: Desktop_Record, phase: Desktop_Slot_Phase) -> Desktop_Slot_Record {
	return {DESKTOP_MAGIC, DESKTOP_VERSION, record.slot, phase, record.child, record.child_birth,
		record.generation, record.ticket, record.binding.lifetime, record.binding, {}}
}

@(private)
slot_checksum :: proc(record: ^Desktop_Slot_Record) -> [32]u8 {
	body := (cast(^[size_of(Desktop_Slot_Record)]u8)record)[:offset_of(Desktop_Slot_Record, checksum)]
	return sha256(body)
}

@(private)
slot_valid :: proc(record: ^Desktop_Slot_Record, slot: u8) -> bool {
	if record.magic != DESKTOP_MAGIC || record.version != DESKTOP_VERSION ||
	   record.slot != slot || record.lifetime.inode == 0 || record.checksum != slot_checksum(record) {return false}
	if record.phase == .Idle {
		return record.child == 0 && record.child_birth == 0 && record.ticket == 0 && record.binding == {}
	}
	if record.phase < .Intent || record.phase > .Acknowledged || record.generation == 0 ||
	   record.ticket == 0 || record.child <= 1 || record.child_birth == 0 {return false}
	b := record.binding
	return b.mode >= 1 && b.mode <= 4 && b.app.inode != 0 && b.lifetime.inode != 0 &&
		b.store.inode != 0 && b.operation != {} && b.lifetime == record.lifetime
}

Desktop_Slot_Read :: enum u8 {Damaged, Missing, Valid}

desktop_slot_read :: proc(dir: i32, slot: u8, sync_record := false) -> (Desktop_Slot_Record, Desktop_Slot_Read) {
	name_buf: [40]u8
	name := desktop_slot_name(slot, "record", &name_buf)
	fd := posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, .Missing if posix.errno() == .ENOENT else .Damaged}
	out: Desktop_Slot_Record
	bytes := (cast(^[size_of(Desktop_Slot_Record)]u8)&out)[:]
	_, matches := desktop_file_at(dir, name, i32(fd))
	st: posix.stat_t
	ok := matches && posix.fstat(fd, &st) == .OK && st.st_size == posix.off_t(len(bytes))
	at := 0
	for ok && at < len(bytes) {
		n := c_read(i32(fd), raw_data(bytes[at:]), uint(len(bytes)) - uint(at))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || n > len(bytes) - at {ok = false; break}
		at += n
	}
	if sync_record && ok {ok = c_fsync(i32(fd)) == 0}
	_, current := desktop_file_at(dir, name, i32(fd))
	closed := posix.close(fd) == .OK
	if !ok || !current || !closed || !slot_valid(&out, slot) {return {}, .Damaged}
	if sync_record && c_fsync(dir) != 0 {return {}, .Damaged}
	return out, .Valid
}

Desktop_Sync_Stage :: enum u8 {Before_File_Sync, After_File_Sync, Before_Directory_Sync, After_Directory_Sync}
Desktop_Sync_Observer :: proc(ctx: rawptr, slot: u8, phase: Desktop_Slot_Phase, stage: Desktop_Sync_Stage)

@(default_calling_convention = "c")
foreign desktop_libc {
	@(private, link_name = "renameat")
	desktop_rename :: proc(from_dir: i32, from: cstring, to_dir: i32, to: cstring) -> c.int ---
}

// Only the elected service calls this. A failed result is indeterminate and
// the caller quarantines the slot, including failures after the rename.
desktop_slot_write :: proc(dir: i32, expected, next: Desktop_Slot_Record,
	observer: Desktop_Sync_Observer = nil, ctx: rawptr = nil) -> (Desktop_Slot_Record, bool) {
	after := next
	after.checksum = slot_checksum(&after)
	if !slot_valid(&after, next.slot) {return {}, false}
	before, state := desktop_slot_read(dir, next.slot)
	if expected == {} {
		if state != .Missing || next.phase != .Idle || next.generation != 0 {return {}, false}
	} else if state != .Valid || before != expected || next.lifetime != before.lifetime {
		return {}, false
	} else if next.phase == .Idle {
		if before.phase == .Idle || next.generation != before.generation {return {}, false}
	} else if before.phase == .Idle {
		if before.generation == max(u64) || next.generation != before.generation + 1 || next.phase != .Intent {
			return {}, false
		}
	} else {
		same := after
		same.phase, same.checksum = before.phase, before.checksum
		if same != before ||
		   !(before.phase == .Intent && (next.phase == .Prepared || next.phase == .Acknowledged) ||
		     before.phase == .Prepared && next.phase == .Confirmed) {return {}, false}
	}
	name_buf, tmp: [40]u8
	name := desktop_slot_name(next.slot, "record", &name_buf)
	// A unique temporary name avoids removing a predecessor's partial write.
	rnd: [12]u8
	random_bytes(rnd[:])
	copy(tmp[:], ".desktop-")
	hex_into(tmp[9:33], rnd[:])
	tmp_name := cstring(&tmp[0])
	fd := posix.openat(posix.FD(dir), tmp_name, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return {}, false}
	raw := (cast(^[size_of(Desktop_Slot_Record)]u8)&after)[:]
	wrote := write_all(i32(fd), raw)
	_, pinned := desktop_file_at(dir, tmp_name, i32(fd))
	if observer != nil {observer(ctx, next.slot, next.phase, .Before_File_Sync)}
	synced := c_fsync(i32(fd)) == 0
	if observer != nil {observer(ctx, next.slot, next.phase, .After_File_Sync)}
	_, still_pinned := desktop_file_at(dir, tmp_name, i32(fd))
	closed := posix.close(fd) == .OK
	if !wrote || !pinned || !synced || !still_pinned || !closed {return {}, false}
	rechecked, status := desktop_slot_read(dir, next.slot)
	if status != state || rechecked != before {return {}, false}
	if state == .Missing {
		if c_renameatx(dir, tmp_name, dir, name, RENAME_EXCL) != 0 {return {}, false}
	} else if desktop_rename(dir, tmp_name, dir, name) != 0 {return {}, false}
	if observer != nil {observer(ctx, next.slot, next.phase, .Before_Directory_Sync)}
	synced = c_fsync(dir) == 0
	if observer != nil {observer(ctx, next.slot, next.phase, .After_Directory_Sync)}
	return after, synced
}

desktop_slot_open :: proc(dir: i32, slot: u8, create: bool) -> (fd: i32, made: bool) {
	buf: [40]u8
	name := desktop_slot_name(slot, "lock", &buf)
	parent := posix.FD(dir)
	f := posix.FD(-1)
	if create {
		f = posix.openat(parent, name, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {.IRUSR, .IWUSR})
		made = f >= 0
		if !made && posix.errno() != .EEXIST {return -1, false}
	}
	if f < 0 {f = posix.openat(parent, name, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})}
	if f < 0 {return -1, false}
	if _, matches := desktop_file_at(dir, name, i32(f)); !matches {
		_ = posix.close(f)
		return -1, false
	}
	return i32(f), made
}
