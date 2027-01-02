#+build darwin
package connector_notion

import "core:c"
import "core:mem"
import "core:sys/posix"

foreign import checkpoint_lib "system:c"

when ODIN_ARCH == .amd64 {
	CHECKPOINT_INODE_SUFFIX :: "$INODE64"
} else {
	CHECKPOINT_INODE_SUFFIX :: ""
}

// Darwin's 64-bit-inode struct statfs from sys/mount.h.
@(private)
Checkpoint_Filesystem :: struct {
	block_size: u32,
	io_size: i32,
	blocks, free, available, files, free_files: u64,
	fs_id: [2]i32,
	owner, kind, flags, subtype: u32,
	name: [16]u8,
	mount, source: [1024]u8,
	extended_flags: u32,
	reserved: [7]u32,
}

#assert(size_of(Checkpoint_Filesystem) == 2168)

@(default_calling_convention = "c")
foreign checkpoint_lib {
	@(private, link_name = "fstatfs" + CHECKPOINT_INODE_SUFFIX)
	checkpoint_statfs :: proc(fd: i32, out: ^Checkpoint_Filesystem) -> i32 ---
	@(private, link_name = "flock")
	checkpoint_flock :: proc(fd, operation: i32) -> i32 ---
	@(private, link_name = "acl_get_fd_np")
	checkpoint_acl :: proc(fd, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	checkpoint_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private)
CHECKPOINT_DIRECTORY :: "notion-publish"

@(private)
Checkpoint_Identity :: struct {
	dev, ino: u64be,
}

@(private)
Checkpoint_Store :: struct {
	folder, file: posix.FD,
	folder_open, file_open, locked: bool,
	name: [65]u8,
	identities: [4]Checkpoint_Identity, // app, credentials, directory, journal
	image: []u8, // owned, bounded; space reserved before the first request
	length, sequence: int,
	head: Checkpoint_Digest,
	test: Checkpoint_Test_IO,
}

when ODIN_TEST {
	@(private)
	Checkpoint_Test_IO :: struct {
		io_size, writes: int,
		fail_sync, fail_close: bool,
	}
} else {
	@(private)
	Checkpoint_Test_IO :: struct {}
}

@(private)
Checkpoint_Tag :: enum u8 {Invalid, Header, Issue, Ack}

@(private)
Checkpoint_Frame :: struct #packed {
	magic: [4]u8,
	tag: Checkpoint_Tag,
	sequence, length: u32be,
}

@(private)
Checkpoint_Header :: struct #packed {
	identities: [4]Checkpoint_Identity,
	key, authority, plan: Checkpoint_Digest,
	target: u128be,
	chunks: u32be,
}

@(private)
Checkpoint_Baseline_Row :: struct #packed {
	id: u128be,
	body: Checkpoint_Digest,
}

// Even a full baseline plus every possible receipt and framing overhead fits.
#assert(size_of(Checkpoint_Header) + CHECKPOINT_CHILDREN * (size_of(Checkpoint_Baseline_Row) + size_of(u128be)) +
	(1 + CHECKPOINT_CHUNKS * 2) * (size_of(Checkpoint_Frame) + size_of(Checkpoint_Digest) + size_of(u32be)) <= CHECKPOINT_BYTES)

@(private)
checkpoint_no_acl :: proc(fd: posix.FD) -> bool {
	acl := checkpoint_acl(i32(fd), 0x100)
	if acl == nil {return posix.errno() == .ENOENT}
	checkpoint_acl_free(acl)
	return false
}

@(private)
checkpoint_facts :: proc(fd: posix.FD, mode: u32) -> (Checkpoint_Identity, int, bool) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || u32(transmute(posix._mode_t)st.st_mode) != mode ||
	   st.st_uid != posix.geteuid() || !checkpoint_no_acl(fd) {return {}, 0, false}
	if mode == 0o100600 && (st.st_nlink != 1 || st.st_size < 0 || st.st_size > CHECKPOINT_BYTES) {
		return {}, 0, false
	}
	return {u64be(u32(st.st_dev)), u64be(st.st_ino)}, int(st.st_size), true
}

@(private)
checkpoint_named :: proc(parent: posix.FD, name: cstring, identity: Checkpoint_Identity) -> bool {
	st: posix.stat_t
	return posix.fstatat(parent, name, &st, {.SYMLINK_NOFOLLOW}) == .OK &&
		u64be(u32(st.st_dev)) == identity.dev && u64be(st.st_ino) == identity.ino
}

@(private)
checkpoint_local_fs :: proc(fd: posix.FD) -> bool {
	info: Checkpoint_Filesystem
	if checkpoint_statfs(i32(fd), &info) != 0 || info.flags & 0x1000 == 0 {return false} // MNT_LOCAL
	return string(info.name[:5]) == "apfs\x00" || string(info.name[:4]) == "hfs\x00"
}

@(private)
checkpoint_roots :: proc(env: ^Env) -> (Checkpoint_Identity, Checkpoint_Identity, bool) {
	root := &env.checkpoint_root
	if !root.present || root.revalidate == nil || env.store == nil || !env.store.open ||
	   !root.revalidate(root.ctx, root.fd) {return {}, {}, false}
	app, _, app_ok := checkpoint_facts(posix.FD(root.fd), 0o040700)
	credentials, _, cred_ok := checkpoint_facts(posix.FD(env.store.dir), 0o040700)
	return app, credentials, app_ok && cred_ok && checkpoint_named(posix.FD(root.fd), "credentials", credentials)
}

@(private)
checkpoint_open :: proc(env: ^Env, c: ^Checkpoint, resume: bool) -> Fault {
	j := &c.journal
	app, credentials, roots_ok := checkpoint_roots(env)
	if !roots_ok || !checkpoint_local_fs(posix.FD(env.checkpoint_root.fd)) {return fault_of(.Checkpoint_Store)}
	j.identities[0], j.identities[1] = app, credentials
	image, err := make([]u8, CHECKPOINT_BYTES)
	if err != nil {return fault_of(.Memory)}
	j.image = image
	root := posix.FD(env.checkpoint_root.fd)
	if !resume {
		if posix.mkdirat(root, CHECKPOINT_DIRECTORY, {.IRUSR, .IWUSR, .IXUSR}) != .OK &&
		   posix.errno() != .EEXIST {return fault_of(.Checkpoint_Store)}
	}
	j.folder = posix.openat(root, CHECKPOINT_DIRECTORY, {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if j.folder < 0 {return fault_of(.Checkpoint_Store)}
	j.folder_open = true
	folder, _, folder_ok := checkpoint_facts(j.folder, 0o040700)
	if !folder_ok || folder.dev != app.dev || !checkpoint_named(root, CHECKPOINT_DIRECTORY, folder) {return fault_of(.Checkpoint_Store)}
	j.identities[2] = folder
	// A concurrent starter could have created the directory and not yet
	// synced its parent, so every starter syncs the parent.
	if !resume && posix.fsync(root) != .OK {return fault_of(.Checkpoint_Store)}

	for byte, i in c.key {
		j.name[2*i], j.name[2*i+1] = HEX_LOWER[byte >> 4], HEX_LOWER[byte & 15]
	}
	flags := posix.O_Flags{.RDWR, .APPEND, .NOFOLLOW, .NONBLOCK, .CLOEXEC}
	if !resume {flags += {.CREAT, .EXCL}}
	j.file = posix.openat(j.folder, cstring(&j.name[0]), flags, {.IRUSR, .IWUSR})
	if j.file < 0 {
		if !resume && posix.errno() == .EEXIST {
			f := bad_argument("requestId")
			f.detail = "a local checkpoint already exists, use resume:true"
			return f
		}
		return fault_of(.Checkpoint_Store)
	}
	j.file_open = true
	if checkpoint_flock(i32(j.file), 2 | 4) != 0 {return fault_of(.Checkpoint_Store)} // LOCK_EX | LOCK_NB
	j.locked = true
	file, length, file_ok := checkpoint_facts(j.file, 0o100600)
	if !file_ok || file.dev != folder.dev || !checkpoint_named(j.folder, cstring(&j.name[0]), file) {return fault_of(.Checkpoint_Store)}
	j.identities[3] = file
	if resume {
		if length == 0 || !checkpoint_read(j, j.image[:length], 0) {return fault_of(.Checkpoint_Store)}
		j.length = length
	} else if length != 0 || posix.fsync(j.folder) != .OK {
		return fault_of(.Checkpoint_Store)
	}
	if !checkpoint_current(env, j) {return fault_of(.Checkpoint_Store)}
	return fault_of(.Ok)
}

@(private)
checkpoint_close :: proc(j: ^Checkpoint_Store) -> bool {
	ok := true
	if j.locked && checkpoint_flock(i32(j.file), 8) != 0 {ok = false} // LOCK_UN
	if j.file_open && posix.close(j.file) != .OK {ok = false}
	if j.folder_open && posix.close(j.folder) != .OK {ok = false}
	when ODIN_TEST {
		if j.test.fail_close {ok = false}
	}
	delete(j.image)
	j^ = {}
	return ok
}

@(private)
checkpoint_read :: proc(j: ^Checkpoint_Store, out: []u8, offset: int) -> bool {
	at, interruptions := 0, 0
	for at < len(out) {
		want := len(out) - at
		when ODIN_TEST {
			if j.test.io_size > 0 {want = min(want, j.test.io_size)}
		}
		n := posix.pread(j.file, raw_data(out[at:]), uint(want), posix.off_t(offset+at))
		if n < 0 && posix.errno() == .EINTR && interruptions < 8 {
			interruptions += 1
			continue
		}
		if n <= 0 {return false}
		at += int(n)
	}
	return true
}

@(private)
checkpoint_write :: proc(j: ^Checkpoint_Store, data: []u8) -> bool {
	at, interruptions := 0, 0
	for at < len(data) {
		want := len(data) - at
		when ODIN_TEST {
			if j.test.io_size > 0 {want = min(want, j.test.io_size)}
			j.test.writes += 1
		}
		n := posix.write(j.file, raw_data(data[at:]), uint(want))
		if n < 0 && posix.errno() == .EINTR && interruptions < 8 {
			interruptions += 1
			continue
		}
		if n <= 0 {return false}
		at += int(n)
	}
	return true
}

@(private)
checkpoint_current :: proc(env: ^Env, j: ^Checkpoint_Store) -> bool {
	if !j.locked {return false}
	app, credentials, ok := checkpoint_roots(env)
	if !ok || app != j.identities[0] || credentials != j.identities[1] {return false}
	folder, _, folder_ok := checkpoint_facts(j.folder, 0o040700)
	file, length, file_ok := checkpoint_facts(j.file, 0o100600)
	if !folder_ok || !file_ok || folder != j.identities[2] || file != j.identities[3] || length != j.length ||
	   !checkpoint_named(posix.FD(env.checkpoint_root.fd), CHECKPOINT_DIRECTORY, folder) ||
	   !checkpoint_named(j.folder, cstring(&j.name[0]), file) {return false}
	piece: [4096]u8
	for at := 0; at < length; at += len(piece) {
		n := min(len(piece), length - at)
		if !checkpoint_read(j, piece[:n], at) ||
		   string(piece[:n]) != string(j.image[at:at+n]) {return false}
	}
	return true
}

@(private)
checkpoint_sync :: proc(env: ^Env, j: ^Checkpoint_Store) -> bool {
	when ODIN_TEST {
		if j.test.fail_sync {return false}
	}
	return posix.fsync(posix.FD(env.checkpoint_root.fd)) == .OK &&
		posix.fsync(j.folder) == .OK &&
		posix.fcntl(j.file, transmute(posix.FCNTL_Cmd)i32(51), c.int(0)) == 0 // F_FULLFSYNC
}

@(private)
checkpoint_header :: proc(c: ^Checkpoint) -> Checkpoint_Header {
	return {c.journal.identities, c.key, c.authority, c.plan, u128be(c.target), u32be(c.state.chunks)}
}

@(private)
checkpoint_append :: proc(env: ^Env, c: ^Checkpoint, tag: Checkpoint_Tag, rows: []Checkpoint_Row) -> bool {
	j := &c.journal
	if !checkpoint_current(env, j) || stopped(env) {return false}
	size := size_of(u32be)
	if tag == .Header {
		size = size_of(Checkpoint_Header) + len(rows) * size_of(Checkpoint_Baseline_Row)
	} else if tag == .Ack {
		size += len(rows) * size_of(u128be)
	}
	total := size_of(Checkpoint_Frame) + size + len(j.head)
	if total > len(j.image) - j.length {return false}
	frame := j.image[j.length:j.length+total]
	header := Checkpoint_Frame{{'N','P','J','1'}, tag, u32be(j.sequence), u32be(size)}
	copy(frame, mem.byte_slice(&header, size_of(header)))
	payload := frame[size_of(header):size_of(header)+size]
	if tag == .Header {
		h := checkpoint_header(c)
		copy(payload, mem.byte_slice(&h, size_of(h)))
		at := size_of(h)
		for row in rows {
			baseline := Checkpoint_Baseline_Row{u128be(row.id), row.body}
			at += copy(payload[at:], mem.byte_slice(&baseline, size_of(baseline)))
		}
	} else {
		ordinal := u32be(c.state.ordinal)
		at := copy(payload, mem.byte_slice(&ordinal, size_of(ordinal)))
		for row in rows {
			id := u128be(row.id)
			at += copy(payload[at:], mem.byte_slice(&id, size_of(id)))
		}
	}
	digest := checkpoint_hash("noko.notion.frame/1", string(j.head[:]), string(frame[:total-len(j.head)]))
	copy(frame[total-len(j.head):], digest[:])
	if !checkpoint_write(j, frame) || !checkpoint_sync(env, j) {return false}
	j.length += total
	j.sequence += 1
	j.head = digest
	return checkpoint_current(env, j)
}

// An exact history parser. Nothing in a torn tail is treated as a prior ready
// state. Only regenerated body digests are used for acknowledged children.
@(private)
checkpoint_load :: proc(env: ^Env, c: ^Checkpoint) -> bool {
	j := &c.journal
	at := 0
	for at < j.length {
		remaining := j.image[at:j.length]
		frame: Checkpoint_Frame
		overhead := size_of(frame) + len(j.head)
		if len(remaining) < overhead {return false}
		copy(mem.byte_slice(&frame, size_of(frame)), remaining)
		length := int(frame.length)
		if frame.magic != ([4]u8{'N','P','J','1'}) || int(frame.sequence) != j.sequence ||
		   length > len(remaining) - overhead {return false}
		payload_end := size_of(frame) + length
		digest := checkpoint_hash("noko.notion.frame/1", string(j.head[:]), string(remaining[:payload_end]))
		if string(digest[:]) != string(remaining[payload_end:overhead+length]) {return false}
		payload := remaining[size_of(frame):payload_end]
		if !checkpoint_decode(c, frame.tag, payload) {return false}
		at += overhead + length
		j.sequence += 1
		j.head = digest
	}
	return j.sequence > 0 && checkpoint_sync(env, j) && checkpoint_current(env, j)
}

@(private)
checkpoint_decode :: proc(c: ^Checkpoint, tag: Checkpoint_Tag, payload: []u8) -> bool {
	if c.journal.sequence == 0 {
		h := checkpoint_header(c)
		row_size := size_of(Checkpoint_Baseline_Row)
		if tag != .Header || len(payload) < size_of(h) || (len(payload)-size_of(h)) % row_size != 0 ||
		   string(payload[:size_of(h)]) != string(mem.byte_slice(&h, size_of(h))) {return false}
		count := (len(payload)-size_of(h)) / row_size
		if count > len(c.rows) - len(c.blocks) {return false}
		for i in 0 ..< count {
			at := size_of(h) + i*row_size
			row: Checkpoint_Baseline_Row
			copy(mem.byte_slice(&row, row_size), payload[at:at+row_size])
			id := u128(row.id)
			if bind_checkpoint(&c.bound, id) != .Ok {return false}
			c.rows[i] = {id, row.body}
		}
		c.initial, c.receipts = count, count
		return true
	}
	ordinal: u32be
	if len(payload) < size_of(ordinal) {return false}
	copy(mem.byte_slice(&ordinal, size_of(ordinal)), payload)
	i := c.state.ordinal
	if int(ordinal) != i || i >= c.state.chunks {return false}
	if tag == .Issue {
		if len(payload) != size_of(ordinal) || c.state.phase != .Ready {return false}
		c.state.phase = .Issued
		c.state.issues += 1
		return true
	}
	if tag != .Ack || c.state.phase != .Issued {return false}
	start := i == 0 ? 0 : c.cuts[i-1].end
	end := c.cuts[i].end
	if len(payload) != size_of(ordinal) + (end-start)*size_of(u128be) {return false}
	for index in start ..< end {
		bytes: u128be
		at := size_of(ordinal) + (index-start)*size_of(bytes)
		copy(mem.byte_slice(&bytes, size_of(bytes)), payload[at:at+size_of(bytes)])
		id := u128(bytes)
		if bind_checkpoint(&c.bound, id) != .Ok {return false}
		c.rows[c.initial+index] = {id, c.bodies[index]}
	}
	c.receipts = c.initial + end
	c.state.ordinal += 1
	c.state.sends = c.state.ordinal
	c.state.phase = c.state.ordinal == c.state.chunks ? .Done : .Ready
	return true
}
