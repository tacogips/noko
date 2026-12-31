#+build darwin
package owner

import "core:encoding/endian"
import "core:sys/posix"
import app "../../../../odin/appservice"
import link "../../transport/link"

@(private)
Native_Record :: type_of(app.Desktop_Owner{}.ready)

@(private)
Image :: [250]u8

@(private)
File_Status :: enum {Missing, Present, Unsafe, Short, Oversized, IO, Changed}

@(private)
read_image :: proc(dir: posix.FD, name: cstring) -> (Image, File_Status) {
	file := read_snapshot(dir, name)
	return file.image, file.status
}

@(private)
read_snapshot :: proc(dir: posix.FD, name: cstring) -> Snapshot {
	if dir < 0 {return {status = .IO}}
	initial: posix.stat_t
	if posix.fstatat(dir, name, &initial, {.SYMLINK_NOFOLLOW}) != .OK {
		return {status = .Missing if posix.errno() == .ENOENT else .IO}
	}
	pin := app.Desktop_Pin{u64(initial.st_dev), u64(initial.st_ino)}
	if !private_record_meta(&initial) {return {status = .Unsafe, pin = pin}}
	fd := posix.openat(dir, name, {.CLOEXEC, .NONBLOCK, .NOFOLLOW})
	if fd < 0 {
		err := posix.errno()
		return {status = .Changed if err == .ENOENT || err == .ELOOP else .IO}
	}
	status := File_Status.Present
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		status = .IO
	} else if !private_record_meta(&st) || st.st_dev != initial.st_dev || st.st_ino != initial.st_ino ||
	   st.st_size != initial.st_size || st.st_ctim != initial.st_ctim || st.st_mtim != initial.st_mtim {
		status = .Changed
	} else if st.st_size < len(Image) {
		status = .Short
	} else if st.st_size > len(Image) {
		status = .Oversized
	}
	image: Image
	n := 0
	for _ in 0 ..< len(image) + 32 {
		if status != .Present || n == len(image) {break}
		got := posix.read(fd, raw_data(image[n:]), uint(len(image) - n))
		if got > 0 {n += int(got)}
		else if got == 0 {status = .Short}
		else if posix.errno() != .EINTR {status = .IO}
	}
	if status == .Present {
		after, named: posix.stat_t
		if n != len(image) || posix.fstat(fd, &after) != .OK {
			status = .IO
		} else if posix.fstatat(dir, name, &named, {.SYMLINK_NOFOLLOW}) != .OK ||
		   !private_record_meta(&after) || !private_record_meta(&named) ||
		   st.st_dev != after.st_dev || st.st_ino != after.st_ino ||
		   st.st_dev != named.st_dev || st.st_ino != named.st_ino ||
		   st.st_size != after.st_size || st.st_ctim != after.st_ctim || st.st_mtim != after.st_mtim ||
		   after.st_size != named.st_size || after.st_ctim != named.st_ctim || after.st_mtim != named.st_mtim {
			status = .Changed
		}
	}
	if posix.close(fd) != .OK {return {status = .IO}}
	if status != .Present {return {status = status, pin = pin}}
	return {image, .Present, {u64(st.st_dev), u64(st.st_ino)}}
}

@(private)
private_record_meta :: proc(st: ^posix.stat_t) -> bool {
	return u32(transmute(posix._mode_t)st.st_mode) == 0o100600 &&
	       st.st_uid == posix.geteuid() && st.st_nlink == 1
}

@(private)
matches_kind :: proc(image: ^Image, kind: byte) -> bool {
	return string(image[:7]) == "NOKOAP\x01" && image[7] == kind
}

// Encode the client's packet using the byte layout of the READY it actually read.
// Only the client-controlled fields are edited here.
@(private)
open_image :: proc(ready: Image, fault: int, deadline: i64) -> Image {
	packet := ready
	packet[7] = 2
	packet[104] = 1
	if fault == 1 {packet[217] ~= 1} // lock identity
	if fault == 2 {packet[249] ~= 1} // materialized profile marker
	expiry := i64(1) if fault == 3 else deadline
	endian.unchecked_put_u64le(packet[176:184], u64(expiry))
	return packet
}

@(private)
packet_record :: proc(image: Image) -> Native_Record {
	wire := image
	r: Native_Record
	copy(r.incarnation[:], wire[8:40])
	copy(r.stamp.owner[:], wire[40:72])
	copy(r.challenge[:], wire[72:104])
	copy(r.nonce[:], wire[104:136])
	r.stamp.root = {endian.unchecked_get_u64le(wire[136:144]), endian.unchecked_get_u64le(wire[144:152])}
	r.stamp.catalog_revision = i64(endian.unchecked_get_u64le(wire[152:160]))
	r.stamp.member_generation = endian.unchecked_get_u64le(wire[160:168])
	r.stamp.selection_generation = endian.unchecked_get_u64le(wire[168:176])
	r.expiry = i64(endian.unchecked_get_u64le(wire[176:184]))
	r.stamp.profile_n = wire[184]
	copy(r.stamp.profile[:], wire[185:217])
	r.lock = {endian.unchecked_get_u64le(wire[217:225]), endian.unchecked_get_u64le(wire[225:233])}
	r.profiles = {endian.unchecked_get_u64le(wire[233:241]), endian.unchecked_get_u64le(wire[241:249])}
	r.materialized = wire[249] == 1
	return r
}

@(private)
write_image :: proc(dir: posix.FD, name: cstring, image: Image) -> bool {
	packet := image
	fd := posix.openat(dir, name, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW},
		transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	ok := posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK
	n := 0
	for _ in 0 ..< len(packet) + 32 {
		if !ok || n == len(packet) {break}
		written := posix.write(fd, raw_data(packet[n:]), uint(len(packet) - n))
		if written > 0 {n += int(written)}
		else if written == 0 || posix.errno() != .EINTR {break}
	}
	synced := sync_file(fd)
	closed := posix.close(fd) == .OK
	return ok && synced && closed && n == len(packet) && sync_file(dir)
}

@(private)
Snapshot :: struct {image: Image, status: File_Status, pin: app.Desktop_Pin}

@(private)
snapshot_names :: proc(s: Site, dir: posix.FD) -> (files: [4]Snapshot, success: bool) {
	kinds := [4]byte{1, 2, 3, 2}
	for name, i in ([4]cstring{"app.ready", "app.processing", "app.reply", "app.open"}) {
		file := read_snapshot(dir, name)
		image, status := file.image, file.status
		kind := kinds[i]
		if status != .Missing && status != .Present {
			return {}, fail(s, string(name), "missing or stable private record", status)
		}
		if status == .Present && !valid_record(image, kind) {
			return {}, fail(s, string(name), "valid record", "malformed record")
		}
		files[i] = file
	}
	return files, true
}

@(private)
valid_record :: proc(image: Image, kind: byte) -> bool {
	image := image
	if !matches_kind(&image, kind) || image[249] > 1 {return false}
	r := packet_record(image)
	if !app.desktop_stamp_valid(r.stamp) || r.incarnation == {} ||
	   r.challenge == {} || r.lock.inode == 0 {return false}
	if kind == 1 {return r.nonce == {} && r.expiry == 0}
	return r.nonce != {} && r.expiry > 0
}

@(private)
sync_file :: proc(fd: posix.FD) -> bool {
	for _ in 0 ..< 32 {
		if posix.fsync(fd) == .OK {return true}
		if posix.errno() != .EINTR {break}
	}
	return false
}

// Native observation codes are independent of Odin enum or struct layout.
@(private)
Native_File :: enum u8 {Unsafe = 1, Missing, Private}
@(private)
Native_Value :: enum {Flag, Number, Record}
@(private)
Native_Site :: struct {entry, done: u32}
@(private)
Native_Call :: struct {
	site: Native_Site,
	operand, err: i64,
	has_error, flag: bool,
	number: i64,
	status: Native_File,
	record: Native_Record,
}
@(private)
Native_Order :: struct {
	limit: u32,
	used: [160]bool,
}
@(private)
Native_Operand :: struct {dir: i64, name: [42]u8}
@(private)
Native_Metadata :: struct {
	pin: app.Desktop_Pin,
	mode, uid, links: u32,
	size, ctime, ctime_ns, mtime, mtime_ns: i64,
}

@(private)
native_metadata :: proc(c: ^link.Cursor) -> (m: Native_Metadata) {
	m.pin = native_pin(c)
	m.mode, m.uid, m.links = link.get_be(c, u32), link.get_be(c, u32), link.get_be(c, u32)
	m.size = link.get_i64(c)
	m.ctime, m.ctime_ns, m.mtime, m.mtime_ns = link.get_i64(c), link.get_i64(c), link.get_i64(c), link.get_i64(c)
	if m.size < 0 || m.ctime_ns < 0 || m.ctime_ns >= 1_000_000_000 ||
	   m.mtime_ns < 0 || m.mtime_ns >= 1_000_000_000 {c.bad = true}
	return
}

@(private)
private_metadata :: proc(m: Native_Metadata) -> bool {
	return m.pin.inode != 0 && m.mode == 0o100600 && m.uid == u32(posix.geteuid()) && m.links == 1
}

@(private)
Native_Read :: struct {
	site: Native_Site,
	arg: Native_Operand,
	kind: u8,
	length, fd, open_error, total, attempts: i64,
	checked, size_ok, post_checked, stable, close, decode: Native_Call,
	pin: app.Desktop_Pin,
	image: Image,
	raw, result: Native_File,
	value: Native_Record,
}
@(private)
Native_Removal :: struct {
	site: Native_Site,
	arg: Native_Operand,
	found, unlink, sync: Native_Call,
	pin: app.Desktop_Pin,
	mode, uid, links: u32,
	size: i64,
	attempts: u32,
	result: bool,
}
@(private)
Native_Write :: struct {
	site: Native_Site,
	arg, from, to: Native_Operand,
	temp: [42]u8,
	kind: u8,
	fd, total, attempts: i64,
	image: Image,
	value: Native_Record,
	mode, checked, file_sync, close, destination, moved, dir_sync: Native_Call,
	file_attempts, dir_attempts: u32,
	cleanup: Native_Removal,
	result: bool,
}
@(private)
Native_Close :: struct {
	site: Native_Site,
	fault, freed, result: bool,
	fds: [3]Native_Call,
}
@(private)
Native_Service :: struct {
	stamp: app.Desktop_Stamp,
	cache, pending, accepted: Native_Record,
	attached, stopping, fault: bool,
}

@(private)
native_index :: proc(c: ^link.Cursor, order: ^Native_Order, index: u32) {
	if index == 0 {return}
	if index > order.limit || index >= len(order.used) || order.used[index] {c.bad = true; return}
	order.used[index] = true
}

@(private)
native_complete :: proc(order: ^Native_Order) -> bool {
	if order.limit >= len(order.used) {return false}
	for i in 1 ..= order.limit {
		if !order.used[i] {return false}
	}
	return true
}

@(private)
native_site :: proc(c: ^link.Cursor, order: ^Native_Order, code: u16) -> (site: Native_Site) {
	if link.get_be(c, u16) != code {c.bad = true; return}
	site = {link.get_be(c, u32), link.get_be(c, u32)}
	if (site.entry == 0) != (site.done == 0) || (site.entry != 0 && site.entry >= site.done) {
		c.bad = true
		return
	}
	native_index(c, order, site.entry)
	native_index(c, order, site.done)
	return
}

@(private)
native_file :: proc(c: ^link.Cursor) -> Native_File {
	value := link.get_be(c, u8)
	if value < 1 || value > 3 {c.bad = true}
	return Native_File(value)
}

@(private)
native_image :: proc(c: ^link.Cursor) -> (image: Image) {
	copy(image[:], link.take(c, len(image)))
	return
}

@(private)
native_record :: proc(c: ^link.Cursor, kind: u8) -> Native_Record {
	image := native_image(c)
	if image == {} {return {}}
	if !matches_kind(&image, kind) || image[249] > 1 {c.bad = true; return {}}
	return packet_record(image)
}

@(private)
native_call :: proc(c: ^link.Cursor, order: ^Native_Order, code: u16, payload: Native_Value) -> (r: Native_Call) {
	r.site = native_site(c, order, code)
	if r.site.entry == 0 {return}
	r.operand = link.get_i64(c)
	r.has_error = link.get_bool(c)
	if r.has_error {
		r.err = link.get_i64(c)
		if r.err <= 0 {c.bad = true}
	}
	switch payload {
	case .Flag: r.flag = link.get_bool(c)
	case .Number: r.number = link.get_i64(c)
	case .Record:
		r.status = native_file(c)
		r.record = native_record(c, 0)
	}
	return
}

@(private)
native_pin :: proc(c: ^link.Cursor) -> app.Desktop_Pin {
	return {link.get_be(c, u64), link.get_be(c, u64)}
}

@(private)
native_operand :: proc(c: ^link.Cursor) -> (r: Native_Operand) {
	r.dir = link.get_i64(c)
	copy(r.name[:], link.take(c, len(r.name)))
	if r.dir < 0 || r.dir > i64(max(i32)) || r.name[len(r.name)-1] != 0 {c.bad = true}
	return
}

@(private)
operand_named :: proc(operand: Native_Operand, name: string) -> bool {
	expected: [42]u8
	if len(name) >= len(expected) {return false}
	copy(expected[:], name)
	return operand.name == expected
}

@(private)
native_within :: proc(owner, child: Native_Site) -> bool {
	return child.entry == 0 || (owner.entry < child.entry && child.done < owner.done)
}

@(private)
native_chain :: proc(owner: Native_Site, calls: []Native_Call) -> bool {
	previous := owner.entry
	for call in calls {
		if call.site.entry == 0 {continue}
		if call.site.entry <= previous || !native_within(owner, call.site) {return false}
		previous = call.site.done
	}
	return true
}

@(private)
native_removal :: proc(c: ^link.Cursor, order: ^Native_Order, code: u16, name: string) -> (r: Native_Removal) {
	r.site = native_site(c, order, code)
	if r.site.entry == 0 {return}
	r.arg = native_operand(c)
	r.found = native_call(c, order, code+1, .Number)
	r.pin = native_pin(c)
	r.mode = link.get_be(c, u32)
	r.uid = link.get_be(c, u32)
	r.links = link.get_be(c, u32)
	r.size = link.get_i64(c)
	r.unlink = native_call(c, order, code+2, .Flag)
	r.sync = native_call(c, order, code+3, .Flag)
	r.attempts = link.get_be(c, u32)
	r.result = link.get_bool(c)
	calls := [?]Native_Call{r.found, r.unlink, r.sync}
	if !operand_named(r.arg, name) || !native_chain(r.site, calls[:]) || r.found.site.entry == 0 ||
	   r.found.operand != 0 || r.unlink.operand != 0 || r.found.number < 0 || r.found.number > 2 {
		c.bad = true
		return
	}
	switch Native_File(r.found.number+1) {
	case .Missing:
		if !r.found.has_error || r.found.err != i64(posix.Errno.ENOENT) || !r.result ||
		   r.pin != {} || r.mode != 0 || r.uid != 0 || r.links != 0 || r.size != 0 ||
		   r.unlink.site != {} || r.sync.site != {} || r.attempts != 0 {c.bad = true}
	case .Unsafe:
		if r.result || r.pin != {} || r.unlink.site != {} || r.sync.site != {} || r.attempts != 0 {c.bad = true}
	case .Private:
		if r.found.has_error || r.pin.inode == 0 || r.mode != 0o100600 ||
		   r.uid != u32(posix.geteuid()) || r.links != 1 || r.size < 0 || r.unlink.site == {} ||
		   r.unlink.has_error == r.unlink.flag {c.bad = true}
		if r.unlink.flag {
			if r.sync.site == {} || r.sync.operand != r.arg.dir || r.attempts < 1 ||
			   r.attempts > 32 || r.sync.flag != r.result {c.bad = true}
		} else if r.sync.site != {} || r.attempts != 0 || r.result {c.bad = true}
	}
	return
}

@(private)
native_read :: proc(c: ^link.Cursor, order: ^Native_Order, code: u16, name: string, kind: u8) -> (r: Native_Read) {
	r.site = native_site(c, order, code)
	if r.site.entry == 0 {return}
	r.arg = native_operand(c)
	r.kind = link.get_be(c, u8)
	r.length = link.get_i64(c)
	r.fd = link.get_i64(c)
	r.open_error = link.get_i64(c)
	r.checked = native_call(c, order, code+1, .Flag)
	before := native_metadata(c)
	r.pin = before.pin
	r.size_ok = native_call(c, order, code+2, .Flag)
	r.total = link.get_i64(c)
	r.attempts = link.get_i64(c)
	if r.total < 0 || r.total > len(Image) {c.bad = true; return}
	copy(r.image[:], link.take(c, int(r.total)))
	r.post_checked = native_call(c, order, code+3, .Flag)
	after := native_metadata(c)
	r.stable = native_call(c, order, code+4, .Flag)
	r.close = native_call(c, order, code+5, .Flag)
	r.raw = native_file(c)
	r.decode = native_call(c, order, code+6, .Flag)
	r.result = native_file(c)
	r.value = native_record(c, 0)
	calls := [?]Native_Call{r.checked, r.size_ok, r.post_checked, r.stable, r.close, r.decode}
	if !native_chain(r.site, calls[:]) || !operand_named(r.arg, name) || r.kind != kind ||
	   r.length != len(Image) || r.attempts < 0 || r.attempts > r.length+32 ||
	   (r.total > 0 && r.attempts == 0) || r.fd > i64(max(i32)) {c.bad = true; return}
	if r.fd < 0 {
		expected := Native_File.Missing if r.open_error == i64(posix.Errno.ENOENT) else .Unsafe
		if r.raw != expected || r.result != expected || r.open_error <= 0 || r.total != 0 ||
		   r.attempts != 0 || r.checked.site != {} || r.size_ok.site != {} ||
		   r.post_checked.site != {} || r.stable.site != {} || r.close.site != {} ||
		   r.decode.site != {} || r.value != {} || before != {} || after != {} {c.bad = true}
		return
	}
	if r.open_error != 0 || r.checked.site == {} || r.close.site == {} ||
	   (r.size_ok.site != {}) != r.checked.flag ||
	   r.size_ok.flag != (r.checked.flag && before.size == r.length) ||
	   (r.checked.flag && !private_metadata(before)) || (!r.checked.flag && before != {}) ||
	   (r.post_checked.flag && !private_metadata(after)) || (!r.post_checked.flag && after != {}) ||
	   (!r.size_ok.flag && (r.total != 0 || r.attempts != 0)) ||
	   (r.post_checked.site != {}) != (r.size_ok.flag && r.total == r.length) ||
	   (r.stable.site != {}) != r.post_checked.flag ||
	   (r.post_checked.flag && r.stable.flag != (before == after)) {c.bad = true}
	private := r.size_ok.flag && r.stable.flag && r.close.flag
	if r.raw != (.Private if private else .Unsafe) || (r.decode.site != {}) != private {c.bad = true}
	parsed: Native_Record
	decoded := false
	if private {
		image := r.image
		if matches_kind(&image, kind) && image[249] <= 1 {
			candidate := packet_record(image)
			if app.desktop_stamp_valid(candidate.stamp) && candidate.incarnation != {} &&
			   candidate.challenge != {} && candidate.lock.inode != 0 {
				parsed = candidate
				decoded = valid_record(image, kind)
			}
		}
	}
	if decoded != r.decode.flag || r.result != (.Private if decoded else .Unsafe) ||
	   parsed != r.value {c.bad = true}
	return
}

@(private)
native_write :: proc(c: ^link.Cursor, order: ^Native_Order, code: u16, name: string, kind: u8) -> (w: Native_Write) {
	w.site = native_site(c, order, code)
	if w.site.entry == 0 {return}
	w.arg = native_operand(c)
	copy(w.temp[:], link.take(c, len(w.temp)))
	w.kind = link.get_be(c, u8)
	length := link.get_i64(c)
	w.image = native_image(c)
	w.value = native_record(c, 0)
	w.fd = link.get_i64(c)
	w.mode = native_call(c, order, code+1, .Flag)
	w.total = link.get_i64(c)
	w.attempts = link.get_i64(c)
	w.checked = native_call(c, order, code+2, .Flag)
	w.file_sync = native_call(c, order, code+3, .Flag)
	w.file_attempts = link.get_be(c, u32)
	w.close = native_call(c, order, code+4, .Flag)
	w.destination = native_call(c, order, code+5, .Number)
	w.moved = native_call(c, order, code+6, .Flag)
	if w.moved.site != {} {
		w.from, w.to = native_operand(c), native_operand(c)
		if w.from.dir != w.arg.dir || w.from.name != w.temp || w.to != w.arg {c.bad = true}
	}
	w.dir_sync = native_call(c, order, code+7, .Flag)
	w.dir_attempts = link.get_be(c, u32)
	w.cleanup = native_removal(c, order, code+8, string(w.temp[:41]))
	w.result = link.get_bool(c)
	if !operand_named(w.arg, name) || w.kind != kind || length != len(Image) ||
	   !valid_record(w.image, kind) || packet_record(w.image) != w.value ||
	   string(w.temp[:9]) != ".app.tmp." || w.temp[41] != 0 {
		c.bad = true
	}
	for byte in w.temp[9:41] {
		if !(byte >= '0' && byte <= '9' || byte >= 'a' && byte <= 'f') {c.bad = true}
	}
	calls := [?]Native_Call{w.mode, w.checked, w.file_sync, w.close, w.destination, w.moved, w.dir_sync}
	opened := w.fd >= 0
	prepared := w.file_sync.flag && w.close.flag
	if !native_chain(w.site, calls[:]) || w.total < 0 || w.total > length || w.fd > i64(max(i32)) ||
	   w.attempts < 0 || w.attempts > length+32 || (w.total > 0 && w.attempts == 0) ||
	   (w.mode.site != {}) != opened || (w.close.site != {}) != opened ||
	   (w.checked.site != {}) != (w.mode.flag && w.total == length) ||
	   (!w.mode.flag && (w.total != 0 || w.attempts != 0)) ||
	   (w.file_sync.site != {}) != w.checked.flag ||
	   (w.file_sync.site != {} && w.file_sync.operand != w.fd) ||
	   (w.destination.site != {}) != prepared || w.destination.number < 0 || w.destination.number > 2 ||
	   (w.moved.site != {}) != (prepared && w.destination.number != 0) ||
	   (w.dir_sync.site != {}) != w.moved.flag ||
	   (w.dir_sync.site != {} && w.dir_sync.operand != w.arg.dir) ||
	   w.result != (w.moved.flag && w.dir_sync.flag) ||
	   (w.cleanup.site != {}) != (opened && !w.moved.flag) ||
	   (w.cleanup.site != {} && (!native_within(w.site, w.cleanup.site) || w.cleanup.arg.dir != w.arg.dir ||
	     w.cleanup.site.entry <= max(w.close.site.done, w.destination.site.done, w.moved.site.done))) {
		c.bad = true
	}
	for count, i in ([2]u32{w.file_attempts, w.dir_attempts}) {
		sync := w.file_sync if i == 0 else w.dir_sync
		if (count != 0) != (sync.site != {}) || count > 32 {c.bad = true}
	}
	return
}

@(private)
native_close :: proc(c: ^link.Cursor, order: ^Native_Order, code: u16) -> (r: Native_Close) {
	r.site = native_site(c, order, code)
	if r.site.entry == 0 {return}
	r.fault = link.get_bool(c)
	ok := !r.fault
	for &fd, i in r.fds {
		fd = native_call(c, order, code+1+u16(i), .Flag)
		if fd.site != {} {
			ok = ok && fd.flag
			if fd.operand < 0 || fd.operand > i64(max(i32)) {c.bad = true}
			for j in 0 ..< i {
				if r.fds[j].site != {} && r.fds[j].operand == fd.operand {c.bad = true}
			}
		}
	}
	r.freed = link.get_bool(c)
	r.result = link.get_bool(c)
	if r.result != ok || !native_chain(r.site, r.fds[:]) {c.bad = true}
	return
}

@(private)
native_service :: proc(c: ^link.Cursor) -> (r: Native_Service) {
	r.stamp = native_record(c, 0).stamp
	r.cache = native_record(c, 1)
	r.pending = native_record(c, 2)
	r.accepted = native_record(c, 2)
	r.attached = link.get_bool(c)
	r.stopping = link.get_bool(c)
	r.fault = link.get_bool(c)
	return
}

@(private)
native_snapshot :: proc(c: ^link.Cursor) -> (r: Snapshot) {
	switch native_file(c) {
	case .Unsafe:
		r.status, r.pin = .Unsafe, native_pin(c)
	case .Missing:
		r.status = .Missing
	case .Private:
		r.status, r.pin, r.image = .Present, native_pin(c), native_image(c)
	}
	return
}

@(private)
Election_Site :: enum {
	Allocation, App_Open, App_Meta, Run_Open, Run_Meta, Lock_Open, Lock_Meta, First_Chain,
	Flock, Second_Chain, Prior, Root_Match, Lock_Match, Selection,
}
@(private)
Poll_Site :: enum {
	Chain, Stopping, Selection, Ready_Retire, Ready_Publish, Ready_Reread, Ack_Live,
	Ack_Stopping, Ack_Publish, Open_Stat, Process_Pre_Retire, Process_Rename, Process_Sync,
	Process_Read, Process_Retire, Claim_Live, Rotation_Publish, Rotation_Live, Exit_Chain,
}
@(private)
Client_Site :: enum {
	Deadline, Chain, App_Lock, Serial_Lock, Pin, Ready, Submit, Reply, Echo_Live,
	Confirm_Ready, Confirm_Chain, Confirm_Live,
}
@(private)
CLIENT_FIELD :: [Client_Site]string{
	.Deadline = "owner.client.deadline", .Chain = "owner.client.chain",
	.App_Lock = "owner.client.app_lock", .Serial_Lock = "owner.client.serial_lock",
	.Pin = "owner.client.pin", .Ready = "owner.client.ready", .Submit = "owner.client.submit",
	.Reply = "owner.client.reply", .Echo_Live = "owner.client.echo_live",
	.Confirm_Ready = "owner.client.confirm_ready", .Confirm_Chain = "owner.client.confirm_chain",
	.Confirm_Live = "owner.client.confirm_live",
}
@(private)
Native_Client :: struct {
	calls: [Client_Site]Native_Call,
	app_contended, serial_contended: bool,
	ready, reply, confirm: Native_Read,
	write: Native_Write,
}

@(private)
Native_Row :: struct {
	election_order, poll_order: Native_Order,
	root, run, lock, serial, profiles: app.Desktop_Pin,
	witness_fd, service_fd, client_fd: i64,
	lock_result, serial_result: Result,
	selected, captured: app.Desktop_Stamp,
	incarnation: [32]u8,
	generation: u64,
	materialized, stopped: bool,
	election: [Election_Site]Native_Call,
	busy: bool,
	attach_open, attach_close: Native_Call,
	attach_deadline: i64,
	attach_outcome: u8,
	attach_count: u32,
	root_pins, lock_pins: [2]app.Desktop_Pin,
	draw_owner, draw_incarnation, transferred: u32,
	drawn_owner, drawn_incarnation: [32]u8,
	election_close, drop: Native_Close,
	files: [4]Snapshot,
	prior: Native_Read,
	retirements: [3]Native_Removal,
	open_check: [2]Native_Call,
	open_operands: [2]Native_Operand,
	service: Native_Service,
	frozen, submission, submitted, claim, ack, decoded: Native_Record,
	stage: u8,
	decode: Native_File,
	submitted_at: u64,
	deadline, expired_at: i64,
	expired, exited, retired, last_fault: bool,
	poll: [Poll_Site]Native_Call,
	ready_remove, process_pre_remove, process_remove, exit_remove: Native_Removal,
	ready_read, process_read: Native_Read,
	ready_write, rotation_write, ack_write: Native_Write,
	rename_sync: Native_Call,
	rename_attempts: u32,
	from, to: Native_Operand,
	captured_attached, rotation_attached, rotation_stopping, exit_retired, exit_fault_before, exit_fault_after,
	poll_failed, loop_stopped, signal_before, signal_after: bool,
	captured_stamp, rotation_stamp: app.Desktop_Stamp,
	accepted_before, captured_ack, accepted_after, ready_before, ready_drawn, draining,
	rotation_before, rotation_drawn, pending_before, pending_after: Native_Record,
	failure_before, failure_after, exit_before, exit_after: Native_Service,
	delivery_calls: u32,
	delivery_return: bool,
	delivery_input: Native_Record,
	client: Native_Client,
	client_head, client_terminal: Result,
	client_retries: u32,
	fixture_submit: Native_Write,
}

@(private)
native_row :: proc(c: ^link.Cursor, n: ^Native_Row, input: Input, result: Result, physical: bool) -> string {
	e, p := &n.election_order, &n.poll_order
	if link.get_be(c, u16) != 1 {return "owner.witness.chain.group"}
	e.limit = link.get_be(c, u32)
	p.limit = link.get_be(c, u32)
	n.root, n.run = native_pin(c), native_pin(c)
	n.witness_fd, n.service_fd, n.client_fd = link.get_i64(c), link.get_i64(c), link.get_i64(c)
	n.lock_result, n.lock = get_result(c), native_pin(c)
	n.serial_result, n.serial = get_result(c), native_pin(c)
	n.selected, n.captured = native_record(c, 0).stamp, native_record(c, 0).stamp
	copy(n.incarnation[:], link.take(c, len(n.incarnation)))
	n.profiles, n.generation = native_pin(c), link.get_be(c, u64)
	n.materialized, n.stopped = link.get_bool(c), link.get_bool(c)
	for &call, site in n.election {
		payload := Native_Value.Flag
		switch site {
		case .App_Open, .Run_Open, .Lock_Open, .Flock: payload = .Number
		case .Prior: payload = .Record
		case .Allocation, .App_Meta, .Run_Meta, .Lock_Meta, .First_Chain, .Second_Chain,
		     .Root_Match, .Lock_Match, .Selection:
		}
		call = native_call(c, e, 101+u16(site), payload)
	}
	n.busy = link.get_bool(c)
	n.attach_open, n.attach_close = native_call(c, e, 128, .Number), native_call(c, e, 129, .Flag)
	n.attach_deadline, n.attach_outcome = link.get_i64(c), link.get_be(c, u8)
	for &pin in n.root_pins {pin = native_pin(c)}
	for &pin in n.lock_pins {pin = native_pin(c)}
	n.draw_owner, n.draw_incarnation, n.transferred = link.get_be(c, u32), link.get_be(c, u32), link.get_be(c, u32)
	native_index(c, e, n.draw_owner)
	native_index(c, e, n.draw_incarnation)
	native_index(c, e, n.transferred)
	copy(n.drawn_owner[:], link.take(c, len(n.drawn_owner)))
	copy(n.drawn_incarnation[:], link.take(c, len(n.drawn_incarnation)))
	n.election_close, n.drop = native_close(c, e, 120), native_close(c, p, 124)
	if c.bad {return "owner.witness.chain"}
	if link.get_be(c, u16) != 2 {return "owner.witness.election.group"}
	for &file in n.files {file = native_snapshot(c)}
	n.prior = native_read(c, e, 201, "app.ready", 1)
	for name, i in ([3]string{"app.ready", "app.processing", "app.reply"}) {
		n.retirements[i] = native_removal(c, e, 210+4*u16(i), name)
	}
	for &call, i in n.open_check {
		call = native_call(c, e, 222+u16(i), .Number)
		if call.site != {} {n.open_operands[i] = native_operand(c)}
	}
	if c.bad || !native_complete(e) {return "owner.election.retirement_attempts"}
	if link.get_be(c, u16) != 3 {return "owner.witness.poll.group"}
	n.service = native_service(c)
	n.frozen, n.submission, n.submitted = native_record(c, 1), native_record(c, 2), native_record(c, 2)
	n.claim, n.ack, n.decoded = native_record(c, 2), native_record(c, 2), native_record(c, 2)
	n.stage, n.decode = link.get_be(c, u8), native_file(c)
	n.submitted_at, n.deadline = link.get_be(c, u64), link.get_i64(c)
	n.expired_at = link.get_i64(c)
	n.expired, n.exited, n.retired, n.last_fault = link.get_bool(c), link.get_bool(c), link.get_bool(c), link.get_bool(c)
	for &call, site in n.poll {
		payload := Native_Value.Flag
		switch site {
		case .Ready_Reread, .Process_Read: payload = .Record
		case .Open_Stat, .Process_Rename: payload = .Number
		case .Chain, .Stopping, .Selection, .Ready_Retire, .Ready_Publish, .Ack_Live, .Ack_Stopping,
		     .Ack_Publish, .Process_Pre_Retire, .Process_Sync, .Process_Retire, .Claim_Live,
		     .Rotation_Publish, .Rotation_Live, .Exit_Chain:
		}
		call = native_call(c, p, 301+u16(site), payload)
	}
	n.ready_remove = native_removal(c, p, 320, "app.ready")
	n.process_pre_remove = native_removal(c, p, 324, "app.processing")
	n.process_remove = native_removal(c, p, 328, "app.processing")
	n.exit_remove = native_removal(c, p, 332, "app.ready")
	n.ready_read = native_read(c, p, 340, "app.ready", 1)
	n.process_read = native_read(c, p, 347, "app.processing", 2)
	n.ready_write = native_write(c, p, 354, "app.ready", 1)
	n.rotation_write = native_write(c, p, 366, "app.ready", 1)
	n.ack_write = native_write(c, p, 378, "app.reply", 3)
	n.rename_sync = native_call(c, p, 390, .Flag)
	n.rename_attempts = link.get_be(c, u32)
	if n.poll[.Process_Rename].site != {} {
		n.from, n.to = native_operand(c), native_operand(c)
	}
	for flag in ([?]^bool{&n.captured_attached, &n.rotation_attached, &n.rotation_stopping, &n.exit_retired,
		&n.exit_fault_before, &n.exit_fault_after, &n.poll_failed, &n.loop_stopped, &n.signal_before, &n.signal_after}) {
		flag^ = link.get_bool(c)
	}
	n.captured_stamp, n.rotation_stamp = native_record(c, 0).stamp, native_record(c, 0).stamp
	for record in ([?]^Native_Record{&n.accepted_before, &n.captured_ack, &n.accepted_after, &n.ready_before, &n.ready_drawn,
		&n.draining, &n.rotation_before, &n.rotation_drawn, &n.pending_before, &n.pending_after}) {
		record^ = native_record(c, 0)
	}
	n.failure_before, n.failure_after, n.exit_before, n.exit_after =
		native_service(c), native_service(c), native_service(c), native_service(c)
	if c.bad {return "owner.witness.poll"}
	if link.get_be(c, u16) != 4 {return "owner.witness.callback.group"}
	n.delivery_calls, n.delivery_return = link.get_be(c, u32), link.get_bool(c)
	n.delivery_input = native_record(c, 2)
	if c.bad || n.delivery_calls > 1 {return "owner.witness.callback"}
	if link.get_be(c, u16) != 5 {return "owner.witness.client.group"}
	if field := native_client_witness(c, n, p, input, result, physical); field != "" {return field}
	n.attach_count = link.get_be(c, u32)
	if n.attach_outcome < 1 || n.attach_outcome > 3 ||
	   (n.attach_open.site != {}) != n.busy || (n.attach_deadline > 0) != n.busy ||
	   (n.attach_close.site != {}) != (n.busy && n.attach_open.number >= 0) ||
	   (n.attach_count != 0) != (n.attach_close.site != {}) {
		return "owner.election.attach"
	}
	for _ in 0 ..< n.attach_count {
		if c.bad {return "owner.election.attach"}
		order := Native_Order{limit = link.get_be(c, u32)}
		trial := native_client(c, &order)
		if !native_complete(&order) || trial.calls[.Deadline].operand != n.attach_deadline {
			return "owner.election.attach"
		}
	}
	if !link.exact(c) || !native_complete(p) {return "owner.witness.client"}
	return ""
}

@(private)
native_client_witness :: proc(c: ^link.Cursor, n: ^Native_Row, p: ^Native_Order, input: Input, result: Result, physical: bool) -> string {
	if len(c.data) > link.MAX_BODY {return "owner.witness.client"}
	if input.op == .read && p.used != {} {return "owner.client.foreign_cut"}
	n.client_head = get_result(c)
	n.client = native_client(c, p)
	n.fixture_submit = native_write(c, p, 553, "app.open", 2)
	n.client_retries = link.get_be(c, u32)
	if n.client_retries != 0 && (input.op != .read || physical || n.client_head != .Waiting) {
		return "owner.client.retry_admission"
	}
	// Every retry needs its result, order limit and all 16 numbered slots,
	// including skipped sites. The remaining frame bounds the count.
	MIN_RETRY :: 2 + 4 + 16 * (2 + 4 + 4)
	if c.bad || u64(n.client_retries) > u64((len(c.data)-c.offset)/MIN_RETRY) {
		return "owner.witness.client"
	}
	n.client_terminal = n.client_head
	if input.op == .read {
		request := n.submission
		request.nonce[0] = u8(input.arg)
		if n.fixture_submit.site != {} {return "owner.client.submit"}
		if !native_complete(p) || !client_trial_agrees(&n.client, n, request, n.client_head, p.limit) {
			return "owner.client.head"
		}
		for _ in 0 ..< n.client_retries {
			if c.bad || n.client_terminal != .Waiting {return "owner.client.retry_order"}
			n.client_terminal = get_result(c)
			order := Native_Order{limit = link.get_be(c, u32)}
			trial := native_client(c, &order)
			if c.bad || !native_complete(&order) || !client_trial_agrees(&trial, n, request, n.client_terminal, order.limit) {
				return "owner.client.retry"
			}
		}
		if n.client_terminal != result || (!physical && result == .Waiting) {
			return "owner.client.decision"
		}
	} else if n.client_head != .None || n.client != {} {return "owner.client.skipped"}
	return ""
}

@(private)
native_client :: proc(c: ^link.Cursor, order: ^Native_Order) -> (trial: Native_Client) {
	for &call, site in trial.calls {
		payload := Native_Value.Flag
		switch site {
		case .App_Lock, .Serial_Lock: payload = .Number
		case .Ready, .Reply, .Confirm_Ready: payload = .Record
		case .Deadline, .Chain, .Pin, .Submit, .Echo_Live, .Confirm_Chain, .Confirm_Live:
		}
		call = native_call(c, order, 501+u16(site), payload)
	}
	trial.app_contended, trial.serial_contended = link.get_bool(c), link.get_bool(c)
	trial.ready = native_read(c, order, 520, "app.ready", 1)
	trial.reply = native_read(c, order, 527, "app.reply", 3)
	trial.confirm = native_read(c, order, 534, "app.ready", 1)
	trial.write = native_write(c, order, 541, "app.open", 2)
	return
}

@(private)
client_trial_agrees :: proc(trial: ^Native_Client, row: ^Native_Row, request: Native_Record, result: Result, limit: u32) -> bool {
	c := &trial.calls
	if !wire_read_call(c[.Ready], trial.ready, row.client_fd) ||
	   !wire_read_call(c[.Reply], trial.reply, row.client_fd) ||
	   !wire_read_call(c[.Confirm_Ready], trial.confirm, row.client_fd) ||
	   c[.Serial_Lock].site != {} || trial.serial_contended ||
	   c[.Submit].site != {} || trial.write.site != {} || request.nonce == {} || c[.Deadline].operand != request.expiry {
		return false
	}
	expected: [Client_Site]bool
	expected[.Deadline] = true
	expected[.Chain] = c[.Deadline].flag
	expected[.App_Lock] = expected[.Chain] && c[.Chain].flag
	expected[.Pin] = expected[.App_Lock] && c[.App_Lock].number != 0 && trial.app_contended
	expected[.Ready] = expected[.Pin] && c[.Pin].flag
	eligible := expected[.Ready] && trial.ready.result == .Private &&
		trial.ready.value.lock == request.lock && trial.ready.value.stamp.root == request.stamp.root
	matches := eligible && trial.ready.value.stamp == request.stamp && trial.ready.value.incarnation == request.incarnation
	expected[.Reply] = matches
	expected[.Echo_Live] = matches && trial.reply.result == .Private && trial.reply.value == request
	if expected[.Echo_Live] && c[.Echo_Live].operand != request.expiry {return false}
	expected[.Confirm_Ready] = expected[.Echo_Live] && c[.Echo_Live].flag
	expected[.Confirm_Chain] = expected[.Confirm_Ready] && trial.confirm.result == .Private &&
		trial.confirm.value.stamp == request.stamp && trial.confirm.value.incarnation == request.incarnation
	expected[.Confirm_Live] = expected[.Confirm_Chain] && c[.Confirm_Chain].flag
	if expected[.Confirm_Live] && c[.Confirm_Live].operand != request.expiry {return false}
	previous: u32
	for call, site in trial.calls {
		if (call.site != {}) != expected[site] {return false}
		if expected[site] {
			if call.site.entry != previous+1 {return false}
			previous = call.site.done
		}
	}
	if previous != limit {return false}
	if trial.app_contended && (!expected[.App_Lock] || c[.App_Lock].number == 0) {return false}
	for sample, i in ([3]Native_Read{trial.ready, trial.reply, trial.confirm}) {
		named := row.files[2 if i == 1 else 0]
		if sample.result == .Private && (sample.pin != named.pin || sample.image != named.image) {return false}
	}
	observed := Result.Refused
	if expected[.Confirm_Live] && c[.Confirm_Live].flag {observed = .Attached}
	else if expected[.Ready] && (!eligible || matches && !expected[.Confirm_Ready]) {observed = .Waiting}
	return result == observed
}

// Match a reached read to the independent stopped-row snapshot in both
// directions. The generic decoder still recognizes native failures.
@(private)
client_named_read :: proc(sample: Native_Read, named: Snapshot, kind: u8) -> bool {
	if sample.site == {} || sample.kind != kind {return false}
	switch named.status {
	case .Missing:
		return sample.result == .Missing && sample.pin == {} && sample.image == {} && sample.value == {}
	case .Present:
		return sample.result == .Private && sample.raw == .Private && sample.total == len(Image) &&
			sample.pin == named.pin && sample.image == named.image && sample.value == packet_record(named.image)
	case .Unsafe, .Short, .Oversized, .IO, .Changed:
		return false
	}
	return false
}
