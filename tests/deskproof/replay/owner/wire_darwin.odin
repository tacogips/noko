#+build darwin
package owner

import "core:encoding/endian"
import "core:sys/posix"
import app "../../../../odin/appservice"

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
	fd := posix.openat(dir, name, {.CLOEXEC, .NONBLOCK, .NOFOLLOW})
	if fd < 0 {
		if posix.errno() == .ENOENT {return {status = .Missing}}
		if posix.errno() == .ELOOP {return {status = .Unsafe}}
		return {status = .IO}
	}
	status := File_Status.Present
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		status = .IO
	} else if !private_record_meta(&st) {
		status = .Unsafe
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
	if status != .Present {return {status = status}}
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
