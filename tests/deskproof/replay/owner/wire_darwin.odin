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
File_Status :: enum {Missing, Present, Invalid}

@(private)
read_image :: proc(dir: posix.FD, name: cstring) -> (Image, File_Status) {
	if dir < 0 {return {}, .Missing}
	fd := posix.openat(dir, name, {.CLOEXEC, .NONBLOCK, .NOFOLLOW})
	if fd < 0 {return {}, .Missing if posix.errno() == .ENOENT else .Invalid}
	st: posix.stat_t
	ok := posix.fstat(fd, &st) == .OK && u32(transmute(posix._mode_t)st.st_mode) == 0o100600 &&
	      st.st_uid == posix.geteuid() && st.st_nlink == 1 && st.st_size == len(Image)
	image: Image
	n := 0
	for _ in 0 ..< len(image) + 32 {
		if !ok || n == len(image) {break}
		got := posix.read(fd, raw_data(image[n:]), uint(len(image) - n))
		if got > 0 {n += int(got)}
		else if got == 0 || posix.errno() != .EINTR {break}
	}
	closed := posix.close(fd) == .OK
	if !ok || !closed || n != len(image) {return {}, .Invalid}
	return image, .Present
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
write_open :: proc(dir: posix.FD, image: Image) -> bool {
	packet := image
	fd := posix.openat(dir, "app.open", {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW},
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
	synced := posix.fsync(fd) == .OK
	closed := posix.close(fd) == .OK
	return ok && synced && closed && n == len(packet) && posix.fsync(dir) == .OK
}
