#+build darwin
package mediacustody

import px "core:sys/posix"
import "core:mem"

PRODUCTS :: cstring("media-products")
MAX_PRODUCTS :: 128
MAX_PRODUCT_SIZE :: 25_000_000

Product_Role :: enum u8 {Invalid, Frame, Segment, Speech}

Product :: struct {
	id, digest: [32]u8,
	role: Product_Role,
	size, start_ms, end_ms: u32,
}

@(private)
product_id :: proc(producer: [32]u8, index: int, p: Product) -> [32]u8 {
	// Key, role, ordinal, digest, size and timing. The producer key is already
	// bound to run identity, ticket and attempt by the host.
	buf: [len("noko-media-product-1") + 32 + 2 + 32 + 24]u8
	at := copy(buf[:], "noko-media-product-1")
	producer := producer
	at += copy(buf[at:], producer[:])
	buf[at], buf[at + 1] = u8(p.role), u8(index)
	at += 2
	d := p.digest
	at += copy(buf[at:], d[:])
	put_u64(buf[at:at + 8], u64(p.size))
	put_u64(buf[at + 8:at + 16], u64(p.start_ms))
	put_u64(buf[at + 16:at + 24], u64(p.end_ms))
	return digest(buf[:])
}

@(private)
product_name :: proc(id: [32]u8, dest: ^[65]u8) -> cstring {
	digits := "0123456789abcdef"
	for b, i in id {
		dest[i * 2] = digits[b >> 4]
		dest[i * 2 + 1] = digits[b & 15]
	}
	dest[64] = 0
	return cstring(&dest[0])
}

@(private)
open_products :: proc(host: px.FD, device: u64, create: bool) -> (px.FD, px.stat_t, Status) {
	if _, valid := private_directory(host, device); !valid {return -1, {}, .Refused}
	if create {
		if px.mkdirat(host, PRODUCTS, px.S_IRWXU) == .OK {
			if !sync_file(host) {return -1, {}, .Io}
		} else if px.errno() != .EEXIST {return -1, {}, .Io}
	}
	fd := px.openat(host, PRODUCTS, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return -1, {}, .Refused}
	held, valid := private_directory(fd, device)
	if !valid || !directory_named(host, PRODUCTS, held) {return -1, {}, close(fd, .Changed)}
	return fd, held, .Ok
}

@(private)
valid_product :: proc(p: Product, index: int, producer: [32]u8) -> bool {
	if index < 0 || index >= MAX_PRODUCTS || p.digest == {} || producer == {} ||
	   p.size == 0 || p.size > MAX_PRODUCT_SIZE || p.end_ms < p.start_ms {return false}
	switch p.role {
	case .Invalid: return false
	case .Frame: return p.start_ms == p.end_ms && p.size <= 10_000_000
	case .Segment: return p.start_ms < p.end_ms
	case .Speech: return index == 0 && p.start_ms == 0 && p.end_ms == 0
	}
	return false
}

// The run owns this directory exclusively. Include orphaned products in
// the bound, so interrupted batches cannot spend the allowance again.
@(private)
product_space :: proc(dir: px.FD, device: u64, needed: int) -> bool {
	fd := px.openat(dir, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	stream := px.fdopendir(fd)
	if stream == nil {
		_ = close(fd, .Io)
		return false
	}
	left := MAX_TOTAL_SIZE - needed
	count := 0
	ok := true
	for {
		custody_errno()^ = 0
		entry := px.readdir(stream)
		if entry == nil {
			ok = custody_errno()^ == 0
			break
		}
		name := cstring(&entry.d_name[0])
		if string(name) == "." || string(name) == ".." {continue}
		count += 1
		info: px.stat_t
		if count > MAX_PRODUCTS * 128 || len(string(name)) != 64 ||
		   px.fstatat(dir, name, &info, {.SYMLINK_NOFOLLOW}) != .OK ||
		   media_device(info.st_dev) != device || info.st_uid != px.geteuid() ||
		   transmute(u16)info.st_mode != 0o100600 || info.st_nlink != 1 ||
		   info.st_size < 0 || info.st_size > px.off_t(left) {
			ok = false
			break
		}
		left -= int(info.st_size)
	}
	closed := px.closedir(stream) == .OK
	return ok && closed
}

// Publication is immutable and exclusive. The result is only a reference
// candidate. A runhost receipt must commit it before any consumer can use it.
publish_product :: proc(host: px.FD, device: u64, producer: [32]u8, index: int, role: Product_Role,
                        start_ms, end_ms: u32, data: []u8) -> (Product, Status) {
	if len(data) == 0 || len(data) > MAX_PRODUCT_SIZE {return {}, .Refused}
	p := Product{digest = digest(data), role = role, size = u32(len(data)), start_ms = start_ms, end_ms = end_ms}
	if !valid_product(p, index, producer) {return {}, .Refused}
	p.id = product_id(producer, index, p)
	dir, held, opened := open_products(host, device, true)
	if opened != .Ok {return {}, opened}
	if !product_space(dir, device, len(data)) {return {}, close(dir, .Refused)}
	buffer: [65]u8
	name := product_name(p.id, &buffer)
	fd := create_file(dir, name)
	if fd < 0 {return {}, close(dir, .Io)}
	before, belongs := file_snapshot(dir, name, fd, device)
	if !belongs || before.st_size != 0 {
		closed := close(fd, .Changed)
		return {}, close(dir, closed)
	}
	written := write_all(fd, data) && sync_file(fd)
	after, bound := file_snapshot(dir, name, fd, device)
	still := written && bound && after.st_ino == before.st_ino && after.st_size == px.off_t(p.size)
	closed := close(fd, .Ok if still else .Io)
	if closed != .Ok {return {}, close(dir, closed)}
	kept := sync_file(dir) && directory_named(host, PRODUCTS, held)
	status := close(dir, .Ok if kept else .Changed)
	if status != .Ok {return {}, status}
	return p, .Ok
}

// Reopens a product selected from a verified success. The caller owns the
// returned bytes with a. Identity and content are rechecked within the call.
product_bytes :: proc(host: px.FD, device: u64, producer: [32]u8, index: int, p: Product, a: mem.Allocator) -> ([]u8, Status) {
	if !valid_product(p, index, producer) || p.id != product_id(producer, index, p) {return nil, .Refused}
	dir, held, opened := open_products(host, device, false)
	if opened != .Ok {return nil, opened}
	bytes, err := make([]u8, int(p.size), a)
	if err != nil {return nil, close(dir, .Memory)}
	buffer: [65]u8
	name := product_name(p.id, &buffer)
	status := transfer(dir, name, device, {size = p.size, digest = p.digest}, snapshot = bytes)
	if status == .Ok && !directory_named(host, PRODUCTS, held) {status = .Changed}
	status = close(dir, status)
	if status != .Ok {
		mem.zero_slice(bytes)
		delete(bytes, a)
		return nil, status
	}
	return bytes, .Ok
}
