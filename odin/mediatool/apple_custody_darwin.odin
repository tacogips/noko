#+build darwin
package mediatool

import "core:c"
import "core:time"
import px "core:sys/posix"

foreign import apple_custody_libc "system:c"

@(default_calling_convention = "c")
foreign apple_custody_libc {
	@(private, link_name = "flock")
	apple_flock :: proc(fd: c.int, op: c.int) -> c.int ---
	@(private, link_name = "arc4random_buf")
	apple_random :: proc(dst: rawptr, size: uint) ---
}

@(private)
Apple_Phase :: enum u8 {Invalid, Reserved, Possibly_Live, Stopped}

@(private)
Apple_Custody_Id :: struct {device, inode: u64}

@(private)
Apple_Manifest :: struct {
	nonce: [16]u8,
	phase: Apple_Phase,
	ids: [7]Apple_Custody_Id, // attempt, manifest, kernel, init, root, mount directory, input
}

@(private)
Apple_Attempt :: struct {
	parent, dir, lock: px.FD,
	name: [33]u8,
	record: Apple_Manifest,
}

@(private)
APPLE_MANIFEST_LEN :: 133

@(private)
apple_nonce_name :: proc(nonce: [16]u8) -> [33]u8 {
	digits := "0123456789abcdef"
	bytes: [33]u8
	for byte, i in nonce {
		bytes[2 * i] = digits[byte >> 4]
		bytes[2 * i + 1] = digits[byte & 15]
	}
	return bytes
}

@(private)
apple_sync :: proc(fd: px.FD) -> bool {
	for _ in 0 ..< 16 {
		if px.fsync(fd) == .OK {return true}
		if px.errno() != .EINTR {return false}
	}
	return false
}

@(private)
apple_id :: proc(stamp: Apple_Stat) -> Apple_Custody_Id {
	return {stamp.identity.device, stamp.identity.inode}
}

@(private)
apple_owned :: proc(fd: px.FD, mode: u32) -> (Apple_Custody_Id, bool) {
	got, ok := apple_stat(fd)
	file := got.identity
	return apple_id(got), ok && file.uid == u32(px.geteuid()) && file.mode == mode &&
	       (mode & 0o170000 == 0o040000 || got.links == 1) && apple_no_acl(fd)
}

@(private)
apple_owner_root :: proc(path: string, budget: Apple_Budget) -> px.FD {
	if !apple_live(budget) || len(path) < 2 || len(path) >= 1024 || path[0] != '/' {return -1}
	cur := px.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if cur < 0 {return -1}
	defer if cur >= 0 {_ = px.close(cur)}
	start := 1
	for time.tick_diff(time.tick_now(), budget.deadline) > 0 {
		end := start
		for end < len(path) && path[end] != '/' {end += 1}
		leaf := path[start:end]
		if len(leaf) == 0 || len(leaf) > 255 || leaf == "." || leaf == ".." {return -1}
		for byte in transmute([]u8)leaf {if byte == 0 {return -1}}
		name: [256]u8
		copy(name[:], leaf)
		next := px.openat(cur, cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		closed := apple_close(&cur)
		cur = next
		if cur < 0 || !closed || !apple_exact_path(cur, path[:end]) {return -1}
		metadata, checked := apple_stat(cur)
		id := metadata.identity
		if !checked || id.uid != 0 && id.uid != u32(px.geteuid()) ||
		   id.mode & 0o7022 != 0 || !apple_no_acl(cur, true) {return -1}
		if end == len(path) {
			_, owned := apple_owned(cur, 0o040700)
			if !owned {return -1}
			fd := cur
			cur = -1
			return fd
		}
		start = end + 1
	}
	return -1
}

@(private)
apple_dup_owned :: proc(fd: px.FD) -> px.FD {
	if fd < 0 {return -1}
	next := px.FD(px.fcntl(fd, .DUPFD_CLOEXEC, c.int(6)))
	if px.close(fd) != .OK {
		if next >= 0 {_ = px.close(next)}
		return -1
	}
	return next
}

@(private)
apple_manifest_bytes :: proc(record: ^Apple_Manifest) -> [APPLE_MANIFEST_LEN]u8 {
	out: [APPLE_MANIFEST_LEN]u8
	copy(out[:4], "NMC1")
	out[4] = u8(record.phase)
	copy(out[5:21], record.nonce[:])
	for id, i in record.ids {
		apple_wire_number(out[21 + i * 16:][:8], id.device)
		apple_wire_number(out[29 + i * 16:][:8], id.inode)
	}
	return out
}

@(private)
apple_manifest_save :: proc(attempt: ^Apple_Attempt, budget: Apple_Budget) -> bool {
	bytes := apple_manifest_bytes(&attempt.record)
	n := 0
	for n < len(bytes) && apple_live(budget) {
		wrote := px.pwrite(attempt.lock, raw_data(bytes[n:]), uint(len(bytes) - n), px.off_t(n))
		if wrote > 0 && wrote <= len(bytes) - n {n += int(wrote); continue}
		if wrote != -1 || px.errno() != .EINTR {return false}
	}
	return n == len(bytes) && apple_sync(attempt.lock)
}

@(private)
apple_manifest_read :: proc(attempt: ^Apple_Attempt, budget: Apple_Budget) -> bool {
	stamp, known := apple_stat(attempt.lock)
	if !known || stamp.identity.size != APPLE_MANIFEST_LEN {return false}
	bytes: [APPLE_MANIFEST_LEN]u8
	n := 0
	for n < len(bytes) && apple_live(budget) {
		got := px.pread(attempt.lock, raw_data(bytes[n:]), uint(len(bytes) - n), px.off_t(n))
		if got > 0 && got <= len(bytes) - n {n += int(got); continue}
		if got != -1 || px.errno() != .EINTR {return false}
	}
	if n != len(bytes) || string(bytes[:4]) != "NMC1" {return false}
	switch bytes[4] {
	case u8(Apple_Phase.Reserved): attempt.record.phase = .Reserved
	case u8(Apple_Phase.Stopped): attempt.record.phase = .Stopped
	case: return false
	}
	copy(attempt.record.nonce[:], bytes[5:21])
	if attempt.record.nonce == {} || apple_nonce_name(attempt.record.nonce) != attempt.name {return false}
	for &id, i in attempt.record.ids {
		id = {apple_wire_read(bytes[21 + i * 16:][:8]), apple_wire_read(bytes[29 + i * 16:][:8])}
		if (id.device == 0) != (id.inode == 0) {return false}
	}
	dir, valid := apple_owned(attempt.dir, 0o040700)
	return valid && dir == attempt.record.ids[0] && apple_id(stamp) == attempt.record.ids[1]
}

@(private)
apple_remove_named :: proc(parent: px.FD, name: cstring, expected: Apple_Custody_Id, mode: u32) -> bool {
	directory := mode & 0o170000 == 0o040000
	flags := px.O_Flags{.CLOEXEC, .NONBLOCK, .NOFOLLOW}
	if directory {flags += {.DIRECTORY}}
	fd := px.openat(parent, name, flags)
	if fd < 0 {return px.errno() == .ENOENT}
	found, owned := apple_owned(fd, mode)
	closed := px.close(fd) == .OK
	if !owned || !closed || found != expected {return false}
	return px.unlinkat(parent, name, {.REMOVEDIR} if directory else {}) == .OK
}

@(private)
apple_known_entries :: proc(parent: px.FD, allowed: []string) -> bool {
	scan := px.openat(parent, ".", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if scan < 0 {return false}
	dir := px.fdopendir(scan)
	if dir == nil {_ = px.close(scan); return false}
	ok := false
	for _ in 0 ..< len(allowed) + 3 {
		px.set_errno({})
		entry := px.readdir(dir)
		if entry == nil {ok = px.get_errno() == {}; break}
		name := string(cstring(&entry.d_name[0]))
		if name == "." || name == ".." {continue}
		known := false
		for value in allowed {known |= name == value}
		if !known {break}
	}
	closed := px.closedir(dir) == .OK
	return ok && closed
}

@(private)
apple_clean_attempt :: proc(attempt: ^Apple_Attempt) -> bool {
	rec := &attempt.record
	if rec.phase != .Reserved && rec.phase != .Stopped {return false}
	dir := attempt.dir
	if !apple_known_entries(dir, {"manifest", "kernel", "init.ext4", "root.ext4", "input"}) {return false}
	for name, i in ([3]cstring{"kernel", "init.ext4", "root.ext4"}) {
		if !apple_remove_named(dir, name, rec.ids[2 + i], 0o100400) {return false}
	}
	input := px.openat(dir, "input", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if input >= 0 {
		id, owned := apple_owned(input, 0o040555)
		if !owned {id, owned = apple_owned(input, 0o040700)}
		valid := owned && id == rec.ids[5] && apple_known_entries(input, {"input"}) &&
		         px.fchmod(input, transmute(px.mode_t)u16(0o700)) == .OK &&
		         apple_remove_named(input, "input", rec.ids[6], 0o100444)
		if px.close(input) != .OK || !valid {return false}
		if px.unlinkat(dir, "input", {.REMOVEDIR}) != .OK {return false}
	} else if px.errno() != .ENOENT {return false}
	// Remove the manifest last. Unexpected entries leave the attempt name
	// as a recovery refusal, even if removing the directory itself fails.
	return apple_remove_named(dir, "manifest", rec.ids[1], 0o100600) &&
	       apple_remove_named(attempt.parent, cstring(&attempt.name[0]), rec.ids[0], 0o040700) &&
	       apple_sync(attempt.parent)
}

@(private)
apple_close_attempt :: proc(attempt: ^Apple_Attempt) -> bool {
	lock := apple_close(&attempt.lock)
	dir := apple_close(&attempt.dir)
	parent := apple_close(&attempt.parent)
	return lock && dir && parent
}

@(private)
apple_recover_one :: proc(parent: px.FD, name: [33]u8, budget: Apple_Budget) -> bool {
	attempt := Apple_Attempt{parent = parent, name = name, dir = -1, lock = -1}
	attempt.dir = px.openat(parent, cstring(&attempt.name[0]), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if attempt.dir < 0 {return px.errno() == .ENOENT}
	defer {_ = apple_close(&attempt.dir); _ = apple_close(&attempt.lock)}
	_, owned := apple_owned(attempt.dir, 0o040700)
	if !owned {return false}
	attempt.lock = px.openat(attempt.dir, "manifest", {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	_, private_lock := apple_owned(attempt.lock, 0o100600)
	if !private_lock {
		if attempt.lock >= 0 || px.errno() != .ENOENT {return false}
		var_exists: px.stat_t
		return px.fstatat(parent, cstring(&attempt.name[0]), &var_exists, {.SYMLINK_NOFOLLOW}) != .OK &&
		       px.errno() == .ENOENT
	}
	if apple_flock(c.int(attempt.lock), 2 | 4) != 0 {return px.errno() == .EWOULDBLOCK}
	return apple_manifest_read(&attempt, budget) && apple_clean_attempt(&attempt)
}

@(private)
apple_recover :: proc(parent: px.FD, budget: Apple_Budget) -> bool {
	scan := px.openat(parent, ".", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if scan < 0 {return false}
	dir := px.fdopendir(scan)
	if dir == nil {_ = px.close(scan); return false}
	ok := true
	for apple_live(budget) {
		px.set_errno({})
		entry := px.readdir(dir)
		if entry == nil {ok = px.get_errno() == {}; break}
		name := string(cstring(&entry.d_name[0]))
		if name == "." || name == ".." || name == ".lock" {continue}
		if len(name) != 32 {ok = false; break}
		exact: [33]u8
		copy(exact[:], name)
		if !apple_recover_one(parent, exact, budget) {ok = false; break}
	}
	closed := px.closedir(dir) == .OK
	return ok && closed && apple_live(budget)
}

@(private)
apple_reserve :: proc(root: string, attempt: ^Apple_Attempt, budget: Apple_Budget) -> bool {
	attempt^ = {parent = -1, dir = -1, lock = -1}
	store := apple_owner_root(root, budget)
	if store < 0 {return false}
	defer _ = px.close(store)
	if px.mkdirat(store, "media-apple", transmute(px.mode_t)u16(0o700)) != .OK &&
	   px.errno() != .EEXIST {return false}
	attempt.parent = px.openat(store, "media-apple", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	_, owned := apple_owned(attempt.parent, 0o040700)
	if !owned || !apple_sync(store) {return false}
	guard := px.openat(attempt.parent, ".lock", {.RDWR, .CREAT, .NOFOLLOW, .NONBLOCK, .CLOEXEC},
	                   transmute(px.mode_t)u16(0o600))
	if guard < 0 {return false}
	defer _ = px.close(guard)
	_, private_guard := apple_owned(guard, 0o100600)
	if !private_guard || apple_flock(c.int(guard), 2 | 4) != 0 || !apple_recover(attempt.parent, budget) {return false}
	rec := &attempt.record
	apple_random(&rec.nonce, uint(len(rec.nonce)))
	if rec.nonce == {} {return false}
	attempt.name = apple_nonce_name(rec.nonce)
	name := cstring(&attempt.name[0])
	if px.mkdirat(attempt.parent, name, transmute(px.mode_t)u16(0o700)) != .OK {return false}
	attempt.dir = apple_dup_owned(px.openat(attempt.parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	attempt_id, private_dir := apple_owned(attempt.dir, 0o040700)
	if !private_dir {return false}
	attempt.lock = apple_dup_owned(px.openat(attempt.dir, "manifest", {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
	                                        transmute(px.mode_t)u16(0o600)))
	lock_id, private_lock := apple_owned(attempt.lock, 0o100600)
	if !private_lock || apple_flock(c.int(attempt.lock), 2 | 4) != 0 {return false}
	rec.phase, rec.ids[0], rec.ids[1] = .Reserved, attempt_id, lock_id
	return apple_manifest_save(attempt, budget) && apple_sync(attempt.dir) && apple_sync(attempt.parent)
}

@(private)
apple_stage_file :: proc(attempt: ^Apple_Attempt, binding: ^Apple_Local_Binding, kind: Apple_File,
                         name: cstring, index: int, budget: Apple_Budget) -> bool {
	target := px.openat(attempt.dir, name, {.WRONLY, .EXCL, .CREAT, .CLOEXEC, .NOFOLLOW},
	                   transmute(px.mode_t)u16(0o400))
	if target < 0 {return false}
	id, owned := apple_owned(target, 0o100400)
	if owned {attempt.record.ids[index] = id}
	copied := owned && apple_measure_bound(binding, kind, budget, target) && apple_sync(target)
	closed := px.close(target) == .OK
	if !copied || !closed {return false}
	input := px.openat(attempt.dir, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if input < 0 {return false}
	stamp, bounded := apple_stat(input)
	measured := bounded && apple_id(stamp) == id && stamp.identity.size == binding.stamps[kind].stat.identity.size &&
	            apple_measure_file(input, stamp, binding.pins[kind], budget)
	return px.close(input) == .OK && measured
}

@(private)
apple_stage_input :: proc(attempt: ^Apple_Attempt, input: []u8, digest: [32]u8, budget: Apple_Budget) -> bool {
	if px.mkdirat(attempt.dir, "input", transmute(px.mode_t)u16(0o700)) != .OK {return false}
	dir := px.openat(attempt.dir, "input", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return false}
	defer if dir >= 0 {_ = px.close(dir)}
	dir_id, dir_ok := apple_owned(dir, 0o040700)
	if !dir_ok {return false}
	attempt.record.ids[5] = dir_id
	fd := px.openat(dir, "input", {.WRONLY, .EXCL, .CREAT, .CLOEXEC, .NOFOLLOW}, transmute(px.mode_t)u16(0o444))
	if fd < 0 {return false}
	// The guest reads the file under its own uid. The private attempt
	// directory confines the share. A caller's umask may have removed
	// the guest read bits, so establish and verify them on the fresh fd.
	if px.fchmod(fd, transmute(px.mode_t)u16(0o444)) != .OK {
		_ = px.close(fd)
		return false
	}
	file_id, file_ok := apple_owned(fd, 0o100444)
	if file_ok {attempt.record.ids[6] = file_id}
	ok := file_ok && apple_write_bytes(fd, input, budget) && apple_sync(fd)
	if px.close(fd) != .OK || !ok {return false}
	rd := px.openat(dir, "input", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if rd < 0 {return false}
	stamp, ready := apple_stat(rd)
	ok = ready && apple_id(stamp) == file_id && stamp.identity.size == u64(len(input)) &&
	     apple_measure_file(rd, stamp, digest, budget)
	if px.close(rd) != .OK || !ok || px.fchmod(dir, transmute(px.mode_t)u16(0o555)) != .OK || !apple_sync(dir) {
		return false
	}
	return apple_close(&dir)
}
