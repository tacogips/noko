#+build darwin
// A download or a save goes to a part file in a private staging folder beside the
// target and is renamed into place only when complete. An existing target is
// replaced only on request. The folder (mode 0700, a fresh random name) is held
// by its own descriptor, and the file is published or removed only while its
// name still leads to the inode that was created, so an entry that somebody else
// put there is neither published nor removed. When an error strikes before what
// was created could be identified, it is left in place: an unidentified file,
// with its folder, or an empty folder that could not be opened or is not the one
// first seen. Another process of the same user can still change a name between
// two calls (mkdirat and the first look at the folder, or a check and the call
// that follows it), which no check here can close.
package connector_transport

import "core:crypto"
import "core:sys/posix"

foreign import partlib "system:c"

@(default_calling_convention = "c")
foreign partlib {
	@(private, link_name = "renameatx_np")
	part_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

@(private)
RENAME_EXCL :: 4
@(private)
PART_NAME_MAX :: 255

// The one file inside a staging folder.
@(private)
PART_BODY :: cstring("body")

// What a name must still lead to.
@(private)
Identity :: struct {
	dev: posix.dev_t,
	ino: posix.ino_t,
}

@(private)
Part :: struct {
	dir, stage, fd: i32, // the target folder, the staging folder, the part file
	leaf:           [PART_NAME_MAX + 1]u8,
	name:           [PART_NAME_MAX + 1]u8, // of the staging folder, in dir
	folder, file:   Identity,
	made:           bool, // the staging folder exists and is ours
	present:        bool, // the part file was created and not yet published
	replace:        bool, // an existing regular file may be renamed over
}

@(private)
identity_of :: proc(fd: i32) -> (Identity, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return {s.st_dev, s.st_ino}, true
}

// True while name in the folder dir leads to exactly this inode. A link never does.
@(private)
leads_to :: proc(dir: i32, name: cstring, want: Identity) -> bool {
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &s, {.SYMLINK_NOFOLLOW}) != .OK {return false}
	return s.st_dev == want.dev && s.st_ino == want.ino
}

@(private)
part_create :: proc(p: ^Part, path: string, replace := false, probe: Save_Probe = {}, admission: Save_Admission = {}) -> bool {
	p^ = {dir = -1, stage = -1, fd = -1, replace = replace}
	slash := -1
	for i in 0 ..< len(path) {
		if path[i] == 0 {return false}
		if path[i] == '/' {slash = i}
	}
	leaf := path[slash + 1:]
	if len(leaf) == 0 || len(leaf) > PART_NAME_MAX || leaf == "." || leaf == ".." {return false}
	parent := slash < 0 ? "." : slash == 0 ? "/" : path[:slash]
	parent_z: [1024]u8
	if len(parent) >= len(parent_z) {return false}
	copy(parent_z[:], parent)
	directory := i32(posix.open(cstring(&parent_z[0]), {.DIRECTORY, .CLOEXEC}))
	if directory < 0 {return false}
	return part_create_owned(p, directory, leaf, replace, probe, admission)
}

// Takes ownership of the opened parent descriptor, including on failure.
@(private)
part_create_owned :: proc(p: ^Part, directory: i32, leaf: string, replace: bool, probe: Save_Probe, admission: Save_Admission = {}) -> bool {
	p^ = {dir = directory, stage = -1, fd = -1, replace = replace}
	if len(leaf) == 0 || len(leaf) > PART_NAME_MAX || leaf == "." || leaf == ".." {
		part_abort(p)
		return false
	}
	for byte in transmute([]u8)leaf {
		if byte == 0 || byte == '/' {part_abort(p); return false}
	}
	// ".<stem>.<16 hex>.part" must fit one name. A long leaf is cut between
	// code points, because the file system refuses broken UTF-8.
	stem := leaf
	if len(stem) > PART_NAME_MAX - 23 {
		cut := PART_NAME_MAX - 23
		for cut > 0 && leaf[cut] & 0xc0 == 0x80 {cut -= 1}
		stem = leaf[:cut]
	}
	if admission.allowed != nil && !admission.allowed(admission.ctx, p.dir) {
		part_abort(p)
		return false
	}
	copy(p.leaf[:], leaf)
	s: posix.stat_t
	usable: bool
	if posix.fstatat(posix.FD(p.dir), cstring(&p.leaf[0]), &s, {.SYMLINK_NOFOLLOW}) == .OK {
		usable = replace && posix.S_ISREG(s.st_mode)
	} else {
		usable = posix.errno() == .ENOENT
	}
	if !usable {
		part_abort(p)
		return false
	}
	random: [8]u8
	crypto.rand_bytes(random[:])
	n := copy(p.name[:], ".")
	n += copy(p.name[n:], stem)
	n += copy(p.name[n:], ".")
	for b in random {
		hex := "0123456789abcdef"
		p.name[n], p.name[n + 1] = hex[b >> 4], hex[b & 15]
		n += 2
	}
	copy(p.name[n:], ".part")
	if !part_stage(p, probe) {
		part_abort(p)
		return false
	}
	p.fd = i32(posix.openat(posix.FD(p.stage), PART_BODY, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR}))
	if p.fd < 0 {
		part_abort(p)
		return false
	}
	file: Identity
	known := probe_passes(probe, .Identify)
	if known {file, known = identity_of(p.fd)}
	// Without an identity nothing shows later what the name leads to, so the
	// file is left.
	if !known {
		part_abort(p)
		return false
	}
	// From here on the abort removes the file, and only that file.
	p.file = file
	p.present = true
	if !probe_passes(probe, .Chmod) || posix.fchmod(posix.FD(p.fd), {.IRUSR, .IWUSR}) != .OK {
		part_abort(p)
		return false
	}
	return true
}

// Creates the staging folder and holds it. It must be ours and closed to others.
// It is looked at right after it was made, and the held descriptor is accepted
// only when it is that same folder, so one that was put there in between is
// neither used nor removed. Another process of the same user can still replace
// it between mkdirat and that first look, which these separate calls cannot
// rule out.
@(private)
part_stage :: proc(p: ^Part, probe: Save_Probe) -> bool {
	name := cstring(&p.name[0])
	if posix.mkdirat(posix.FD(p.dir), name, {.IRUSR, .IWUSR, .IXUSR}) != .OK {return false}
	seen: posix.stat_t
	if posix.fstatat(posix.FD(p.dir), name, &seen, {.SYMLINK_NOFOLLOW}) != .OK {return false}
	if !posix.S_ISDIR(seen.st_mode) || seen.st_uid != posix.geteuid() {return false}
	if probe_passes(probe, .Open_Folder) {
		p.stage = i32(posix.openat(posix.FD(p.dir), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	}
	// Whatever has the name now was never held, so it is left.
	if p.stage < 0 {return false}
	held: posix.stat_t
	if posix.fstat(posix.FD(p.stage), &held) != .OK {return false}
	if !posix.S_ISDIR(held.st_mode) || held.st_uid != posix.geteuid() {return false}
	if held.st_dev != seen.st_dev || held.st_ino != seen.st_ino {return false}
	p.folder = {held.st_dev, held.st_ino}
	p.made = true
	return posix.fchmod(posix.FD(p.stage), {.IRUSR, .IWUSR, .IXUSR}) == .OK
}

// True while the staging folder still has its name and the part file in it is
// the one that was created.
@(private)
part_owned :: proc(p: ^Part) -> bool {
	return p.made && p.present && leads_to(p.dir, cstring(&p.name[0]), p.folder) && leads_to(p.stage, PART_BODY, p.file)
}

// Removes the staging folder, only while the name still leads to it and it is empty.
@(private)
part_unstage :: proc(p: ^Part) {
	if p.made && leads_to(p.dir, cstring(&p.name[0]), p.folder) {
		posix.unlinkat(posix.FD(p.dir), cstring(&p.name[0]), {.REMOVEDIR})
	}
	p.made = false
}

@(private)
part_reset :: proc(fd: i32) -> bool {
	return posix.ftruncate(posix.FD(fd), 0) == .OK
}

// Syncs and closes the part file, so that a failure of either is seen before
// the file gets its name.
@(private)
part_seal :: proc(p: ^Part) -> bool {
	if !p.present || p.fd < 0 {return false}
	good := posix.fsync(posix.FD(p.fd)) == .OK
	if posix.close(posix.FD(p.fd)) != .OK {good = false}
	p.fd = -1
	return good
}

// Renames a sealed part onto its target and removes the staging folder. A part
// that is no longer the created file is refused (errno ESTALE). Without replace
// the rename fails with EEXIST when a target appeared in the meantime, and it
// fails as well on a file system that has no exclusive rename.
@(private)
part_publish :: proc(p: ^Part) -> bool {
	if !part_owned(p) {
		posix.errno(.ESTALE)
		return false
	}
	flags: u32 = p.replace ? 0 : RENAME_EXCL
	if part_renameatx(p.stage, PART_BODY, p.dir, cstring(&p.leaf[0]), flags) != 0 {return false}
	p.present = false
	part_unstage(p)
	return true
}

// Seals the part, gives it its name and syncs the folder. The result says how
// far it came: only .Unsynced and .Ok leave the new file at the target.
@(private)
part_commit :: proc(p: ^Part, probe: Save_Probe = {}, admission: Save_Admission = {}) -> Save_Result {
	if !probe_passes(probe, .Close) || !part_seal(p) {return .Failed}
	if !probe_passes(probe, .Publish) || admission.allowed != nil && !admission.allowed(admission.ctx, p.dir) {return .Failed}
	if !part_publish(p) {return .Exists if posix.errno() == .EEXIST else .Failed}
	if !probe_passes(probe, .Sync_Dir) || posix.fsync(posix.FD(p.dir)) != .OK {return .Unsynced}
	return .Ok
}

// Writes data to a private part file beside path (mode 0600) and gives it the
// name only when it is complete and closed. Without replace nothing that exists
// is touched. Cleanup removes only a part file and folder that it identified as
// its own, and never what has the final name.
save_exclusive :: proc(path: string, data: []u8, replace := false, probe: Save_Probe = {}) -> Save_Result {
	p: Part
	if !part_create(&p, path, replace, probe) {
		return .Exists if !replace && something_at(path) else .Failed
	}
	defer part_abort(&p)
	if !probe_passes(probe, .Write) || !write_all(p.fd, data) {return .Failed}
	return part_commit(&p, probe)
}

// A link counts, whatever it points to.
@(private)
something_at :: proc(path: string) -> bool {
	buffer: [1024]u8
	if len(path) >= len(buffer) {return false}
	copy(buffer[:], path)
	info: posix.stat_t
	return posix.lstat(cstring(&buffer[0]), &info) == .OK
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		rest := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(rest))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

// Fills buffer from fd and then requires the end of input, so that a file that
// shrank or grew after its size was read is never taken for the whole one.
read_exact :: proc(fd: i32, buffer: []u8, source: Source = {}) -> Exact {
	extra: [1]u8
	n := 0
	for {
		into := buffer[n:] if n < len(buffer) else extra[:]
		got: int
		if source.read != nil {
			got = source.read(source.data, fd, into)
		} else {
			got = int(posix.read(posix.FD(fd), raw_data(into), uint(len(into))))
		}
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return .Failed
		}
		if n == len(buffer) {return .Grown if got > 0 else .Ok}
		if got == 0 {return .Short}
		n += got
	}
}

// Removes an uncommitted part file that is still the created one, its empty
// staging folder, and closes the descriptors. Idempotent.
@(private)
part_abort :: proc(p: ^Part) -> bool {
	// The held descriptor reaches the folder even when its name was taken over.
	removed := true
	if p.present && leads_to(p.stage, PART_BODY, p.file) {
		removed = posix.unlinkat(posix.FD(p.stage), PART_BODY, {}) == .OK
	}
	p.present = false
	part_unstage(p)
	file_closed := p.fd < 0 || posix.close(posix.FD(p.fd)) == .OK
	stage_closed := p.stage < 0 || posix.close(posix.FD(p.stage)) == .OK
	dir_closed := p.dir < 0 || posix.close(posix.FD(p.dir)) == .OK
	p.fd, p.stage, p.dir = -1, -1, -1
	return removed && file_closed && stage_closed && dir_closed
}
