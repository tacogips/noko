#+build darwin
package runhost

import st "../runstore"
import rs "../runstate"
import fr "../flowrun"
import "core:sys/posix"

@(private)
publish_receipt :: proc(s: ^Session) -> st.Reason {
	if s == nil || s.head == nil {return .Invalid}
	data := Receipt_Data{binding = s.binding_bytes, revision = s.stamp.revision,
		chain = s.stamp.digest, run_id = s.head.header.identity.run_id, terminal = s.head.terminal}
	encoded, ok := encode_receipt(data)
	if !ok {return .Invalid}
	return publish_receipt_bytes(s, encoded[:])
}

// Publish pre-encoded receipt bytes while the session owns the store lock.
// Staging names are exclusive and never replace another writer's debris.
@(private)
publish_receipt_bytes :: proc(s: ^Session, data: []u8) -> st.Reason {
	if s == nil || !s.owner_live || len(data) == 0 || len(data) > 1024 {
		return .Invalid
	}
	if !getpath_equals(s.root_fd, s.req.root) || !recheck_binding(s) {
		return .Policy
	}
	for attempt in 0 ..< 256 {
		name: [18]u8
		copy(name[:2], "t-")
		digits := "0123456789abcdef"
		v := (u64(posix.getpid()) << 32) | u64(attempt)
		for i in 0 ..< 16 {
			name[17-i] = digits[int(v & 15)]
			v >>= 4
		}
		n := string(name[:])
        nbuf, ok := name_buffer(n)
        if !ok {return .Invalid}
        fd := i32(posix.openat(posix.FD(s.host_fd), cname_of(&nbuf), {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
        if fd < 0 {
            if rh_errno()^ == EEXIST {continue}
            return .IO
        }
        defer posix.close(posix.FD(fd))
        defer {
            _, inode, _, _, _, _, valid_fd := fd_meta(fd)
            _, named_inode, _, _, _, _, valid_name, found := named_meta(s.host_fd, cname_of(&nbuf))
            if valid_fd && valid_name && found && inode == named_inode {
                posix.unlinkat(posix.FD(s.host_fd), cname_of(&nbuf), {})
            }
        }
        if !file_binding_ok(s.host_fd, n, fd, s.device) {return .Policy}
        if !write_all_fd(fd, data) {return .IO}
        if sync_file_and_dir(fd, s.host_fd) != .None {return .IO}
        _, inode, _, size, _, _, valid_fd := fd_meta(fd)
        _, named_inode, _, named_size, _, _, valid_name, found := named_meta(s.host_fd, cname_of(&nbuf))
        if !valid_fd || !valid_name || !found || inode != named_inode || size != u64(len(data)) || named_size != size || !file_binding_ok(s.host_fd, n, fd, s.device) {return .Policy}
        if posix.lseek(posix.FD(fd), 0, .SET) < 0 {return .IO}
        readback: [1024]u8
        count, read_ok := read_exact_fd(fd, readback[:len(data)])
        if !read_ok || count != len(data) {return .IO}
        for b, i in data {if readback[i] != b {return .Policy}}
        dev, ino, _, _, uid, mode, root_ok := fd_meta(s.root_fd)
        if !root_ok || ino == 0 || !dir_meta_ok(mode, uid, dev, s.device) || !getpath_equals(s.root_fd, s.req.root) || !fd_acl_private(s.root_fd) || !recheck_binding(s) {return .Policy}
        if !file_binding_size_ok(s.host_fd, n, fd, s.device, u64(len(data))) {return .Policy}
        if posix.renameat(posix.FD(s.host_fd), cname_of(&nbuf), posix.FD(s.host_fd), "receipt") != .OK {return .IO}
		if posix.fsync(posix.FD(s.host_fd)) != .OK {return .IO}
		return .None
	}
	return .Stale
}

@(private)
receipt_get_le :: proc "contextless" (src: []u8) -> (v: u64) {
 for b, i in src {v |= u64(b) << uint(8*i)}
 return
}

receipt_write_identity :: proc "contextless" (dst: []u8, v: rs.Identity) {
	put_le(dst[:8], v.run_id)
	for b, i in v.definition {dst[8+i] = b}
	for b, i in v.policy {dst[40+i] = b}
}

@(private)
receipt_read_identity :: proc "contextless" (src: []u8) -> (v: rs.Identity) {
	v.run_id = receipt_get_le(src[:8])
	copy(v.definition[:], src[8:40])
	copy(v.policy[:], src[40:72])
	return
}

@(private)
receipt_write_ticket :: proc "contextless" (dst: []u8, v: fr.Ticket) {
	put_le(dst[:8], v.run_id)
	put_le(dst[8:12], u64(v.serial))
	put_le(dst[12:16], u64(v.step))
	put_le(dst[16:20], u64(v.wave))
	put_le(dst[20:24], u64(v.item))
}

@(private)
receipt_read_ticket :: proc "contextless" (src: []u8) -> fr.Ticket {
	return {run_id = receipt_get_le(src[:8]), serial = u32(receipt_get_le(src[8:12])),
		step = u32(receipt_get_le(src[12:16])), wave = u32(receipt_get_le(src[16:20])),
		item = u32(receipt_get_le(src[20:24]))}
}

@(private)
receipt_write_key :: proc "contextless" (dst: []u8, v: rs.Key) {
	receipt_write_identity(dst[:72], v.identity)
	receipt_write_ticket(dst[72:96], v.ticket)
	put_le(dst[96:104], v.attempt)
}

@(private)
receipt_read_key :: proc "contextless" (src: []u8) -> rs.Key {
	return {identity = receipt_read_identity(src[:72]), ticket = receipt_read_ticket(src[72:96]),
		attempt = receipt_get_le(src[96:104])}
}

@(private)
receipt_write_ref :: proc "contextless" (dst: []u8, v: rs.Ref) {
	put_le(dst[:4], u64(v.size))
	for b, i in v.hash {dst[4+i] = b}
}

@(private)
receipt_read_ref :: proc "contextless" (src: []u8) -> (v: rs.Ref) {
	v.size = u32(receipt_get_le(src[:4]))
	copy(v.hash[:], src[4:36])
	return
}


receipt_write_terminal :: proc "contextless" (dst: []u8, v: rs.Terminal) {
	receipt_write_identity(dst[:72], v.identity)
	put_le(dst[72:80], v.revision)
	dst[80] = u8(v.cause)
	receipt_write_key(dst[81:185], v.decisive)
	put_le(dst[185:189], u64(v.used))
	put_le(dst[189:197], v.highest_attempt)
	receipt_write_ref(dst[197:233], v.sink)
	receipt_write_key(dst[233:337], v.uncertain[0])
	receipt_write_key(dst[337:441], v.uncertain[1])
	put_le(dst[441:445], u64(v.uncertain_count))
}

@(private)
receipt_read_terminal :: proc "contextless" (src: []u8) -> (v: rs.Terminal, ok: bool) {
	if len(src) != 445 || src[80] > u8(rs.Cause.Out_Of_Memory) || receipt_get_le(src[441:445]) > 2 {return {}, false}
	v.identity = receipt_read_identity(src[:72])
	v.revision = receipt_get_le(src[72:80])
	v.cause = rs.Cause(src[80])
	v.decisive = receipt_read_key(src[81:185])
	v.used = u32(receipt_get_le(src[185:189]))
	v.highest_attempt = receipt_get_le(src[189:197])
	v.sink = receipt_read_ref(src[197:233])
	v.uncertain[0] = receipt_read_key(src[233:337])
	v.uncertain[1] = receipt_read_key(src[337:441])
	v.uncertain_count = u32(receipt_get_le(src[441:445]))
	return v, true
}


// The fixed-size v1 envelope includes a digest for corruption detection. The
// terminal is all zero for a nonterminal head; otherwise it identifies this
// binding and revision. Decoded values remain subject to journal comparison.
Receipt_Data :: struct {
 binding: [BINDING_BYTES]u8,
 revision: u64,
 chain: [32]u8,
 run_id: u64,
 terminal: rs.Terminal,
}
RECEIPT_BYTES :: 8 + BINDING_BYTES + 8 + 32 + 8 + 445 + 32

encode_receipt :: proc(v: Receipt_Data) -> (out: [RECEIPT_BYTES]u8, ok: bool) {
 binding := v.binding
 chain := v.chain
 h, _, _, valid := decode_binding(binding[:])
 if !valid || v.run_id == 0 || v.run_id != h.identity.run_id || v.revision > rs.MAX_REVISION {return {}, false}
 t := v.terminal
 if t.cause == .None {
  if t != (rs.Terminal{}) {return {}, false}
 } else {
  if u8(t.cause) > u8(rs.Cause.Out_Of_Memory) || t.identity != h.identity || t.revision != v.revision || t.uncertain_count > u32(len(t.uncertain)) {return {}, false}
  for i in int(t.uncertain_count)..<len(t.uncertain) {if t.uncertain[i] != (rs.Key{}) {return {}, false}}
 }
 copy(out[:8], "NKORCP01")
 copy(out[8:240], binding[:])
 put_le(out[240:248], v.revision)
 copy(out[248:280], chain[:])
 put_le(out[280:288], v.run_id)
 receipt_write_terminal(out[288:733], t)
 digest := sha256(out[:733]); copy(out[733:], digest[:])
 return out, true
}

decode_receipt :: proc(data: []u8) -> (v: Receipt_Data, ok: bool) {
 if len(data) != RECEIPT_BYTES || string(data[:8]) != "NKORCP01" {return {}, false}
 digest := sha256(data[:733])
 for b, i in digest {if data[733+i] != b {return {}, false}}
 copy(v.binding[:], data[8:240])
 v.revision = receipt_get_le(data[240:248])
 copy(v.chain[:], data[248:280])
 v.run_id = receipt_get_le(data[280:288])
 valid: bool
 v.terminal, valid = receipt_read_terminal(data[288:733])
 if !valid {return {}, false}
 canonical: [RECEIPT_BYTES]u8
 canonical, valid = encode_receipt(v)
 if !valid {return {}, false}
 for b, i in canonical {if b != data[i] {return {}, false}}
 return v, true
}
