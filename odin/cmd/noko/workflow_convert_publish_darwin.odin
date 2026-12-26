#+build darwin
package main

// The effects of `noko workflow convert --dir`. The destination is walked from
// "/" without following links and kept open, so what was checked is what is
// written to. Every name, refusal slot and report byte is prepared before the
// first effect; after it nothing is allocated. See
// docs/migration/noko-workflow-convert.md.
//
// Files are written only into a directory that the caller alone can change
// (custody). A rename goes by name, so checking a name cannot be atomic with it:
// processes of the same user are assumed to leave the stage file alone. Its
// identity is compared before rename and removal as a second precaution.

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import pdfcli "../../pdfcli"
import publisher "../../workflowcopy/local"
import wc "../../workflowconvert"

@(private)
CONVERT_STAGE_PREFIX :: ".noko-convert-"
// A stage name is the prefix, 16 hex digits of a random number and a NUL.
@(private)
Convert_Stage_Name :: [len(CONVERT_STAGE_PREFIX) + 17]u8
@(private)
CONVERT_STAGE_TRIES :: 4
@(private = "file")
INTERRUPTS :: 64
@(private = "file")
RENAME_EXCL :: 0x4

@(private)
Identity :: struct {
	device, inode: u64,
}

// What became of a mkdir.
@(private)
Convert_Made :: enum u8 {
	Failed,
	Created,
	Existing, // somebody else made the name first
}

// The system calls of a publication, replaceable in package tests.
@(private)
Convert_Io :: struct {
	ctx:      rawptr,
	// dir < 0 opens the absolute name. Directories only, links refused.
	open_dir: proc(ctx: rawptr, dir: i32, name: cstring) -> (i32, posix.Errno),
	identify: proc(ctx: rawptr, fd: i32) -> (Identity, bool),
	// The identity of what a name holds now, links not followed.
	entry:    proc(ctx: rawptr, dir: i32, name: cstring) -> (Identity, bool),
	// Whether only the caller can change the names in the directory.
	custody:  proc(ctx: rawptr, fd: i32) -> bool,
	make_dir: proc(ctx: rawptr, dir: i32, name: cstring) -> Convert_Made,
	close:    proc(ctx: rawptr, fd: i32) -> bool,
	// Closes a handle of discovery or the root the sources were read from.
	release:  proc(ctx: rawptr, fd: i32) -> bool,
	nonce:    proc(ctx: rawptr, dst: []u8),
	// Exclusive create for writing, private, links refused.
	create:   proc(ctx: rawptr, dir: i32, name: cstring) -> (i32, posix.Errno),
	write:    proc(ctx: rawptr, fd: i32, data: []u8) -> (int, posix.Errno),
	sync:     proc(ctx: rawptr, fd: i32) -> posix.Errno,
	// Never replaces an existing name.
	rename:   proc(ctx: rawptr, dir: i32, from, to: cstring) -> posix.Errno,
	unlink:   proc(ctx: rawptr, dir: i32, name: cstring),
	out:      proc(ctx: rawptr, data: string) -> bool,
}

@(private = "file")
host_open_dir :: proc(ctx: rawptr, dir: i32, name: cstring) -> (i32, posix.Errno) {
	flags := posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC}
	fd := posix.open(name, flags, {}) if dir < 0 else posix.openat(posix.FD(dir), name, flags, {})
	if fd < 0 {
		return -1, posix.errno()
	}
	return i32(fd), .NONE
}

@(private = "file")
host_identify :: proc(ctx: rawptr, fd: i32) -> (Identity, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {
		return {}, false
	}
	return Identity{u64(st.st_dev), u64(st.st_ino)}, true
}

@(private = "file")
host_entry :: proc(ctx: rawptr, dir: i32, name: cstring) -> (Identity, bool) {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return {}, false
	}
	return Identity{u64(st.st_dev), u64(st.st_ino)}, true
}

@(private = "file")
host_custody :: proc(ctx: rawptr, fd: i32) -> bool {
	return publisher.held_by_caller(fd)
}

@(private = "file")
host_make_dir :: proc(ctx: rawptr, dir: i32, name: cstring) -> Convert_Made {
	if posix.mkdirat(posix.FD(dir), name, {.IRUSR, .IWUSR, .IXUSR}) == .OK {
		return .Created
	}
	return .Existing if posix.errno() == .EEXIST else .Failed
}

@(private = "file")
host_close :: proc(ctx: rawptr, fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

@(private = "file")
host_nonce :: proc(ctx: rawptr, dst: []u8) {
	crypto.rand_bytes(dst)
}

@(private = "file")
host_create :: proc(ctx: rawptr, dir: i32, name: cstring) -> (i32, posix.Errno) {
	fd := posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return -1, posix.errno()
	}
	return i32(fd), .NONE
}

@(private = "file")
host_write :: proc(ctx: rawptr, fd: i32, data: []u8) -> (int, posix.Errno) {
	n := posix.write(posix.FD(fd), raw_data(data), uint(len(data)))
	if n < 0 {
		return -1, posix.errno()
	}
	return int(n), .NONE
}

@(private = "file")
host_sync :: proc(ctx: rawptr, fd: i32) -> posix.Errno {
	if posix.fsync(posix.FD(fd)) != .OK {
		return posix.errno()
	}
	return .NONE
}

@(private = "file")
host_rename :: proc(ctx: rawptr, dir: i32, from, to: cstring) -> posix.Errno {
	if dc_renameatx(dir, from, dir, to, RENAME_EXCL) != 0 {
		return posix.errno()
	}
	return .NONE
}

@(private = "file")
host_unlink :: proc(ctx: rawptr, dir: i32, name: cstring) {
	_ = posix.unlinkat(posix.FD(dir), name, {})
}

@(private = "file")
host_out :: proc(ctx: rawptr, data: string) -> bool {
	return pdfcli.write_all(.Out, data)
}

@(private)
convert_host_io :: proc() -> Convert_Io {
	return Convert_Io{
		open_dir = host_open_dir, identify = host_identify, entry = host_entry, custody = host_custody, make_dir = host_make_dir, close = host_close,
		release = host_close,
		nonce = host_nonce, create = host_create, write = host_write, sync = host_sync,
		rename = host_rename, unlink = host_unlink, out = host_out,
	}
}

// An output directory: its parent is held, and the directory itself once it
// exists. -1 marks what is not open.
@(private)
Destination :: struct {
	parent, dir: i32,
	leaf:        cstring,
}

@(private)
Destination_Status :: enum u8 {
	Ok,
	Inside, // a source folder or below one
	Failed, // could not be verified, so nothing may be written
	Untrusted, // others can change its names
	Unconfirmed, // made, but its parent could not be synced
}

@(private = "file")
verify_outside :: proc(io: Convert_Io, fd: i32, trees: []Identity) -> Destination_Status {
	identity, known := io.identify(io.ctx, fd)
	if !known {
		return .Failed
	}
	for tree in trees {
		if tree == identity {
			return .Inside
		}
	}
	return .Ok
}

// Walks path from "/", comparing every directory held with every source folder,
// so another spelling of a folder is still found. Only a missing last component
// is accepted. Nothing is created. Close the result with destination_close.
@(private)
destination_open :: proc(io: Convert_Io, path: string, trees: []Identity, a: mem.Allocator) -> (d: Destination, status: Destination_Status) {
	d = {parent = -1, dir = -1}
	slash := strings.last_index_byte(path, '/')
	if slash < 0 || slash == len(path) - 1 {
		return d, .Failed
	}
	leaf, leaf_error := strings.clone_to_cstring(path[slash + 1:], a)
	if leaf_error != nil {
		return d, .Failed
	}
	fd, _ := io.open_dir(io.ctx, -1, "/")
	if fd < 0 {
		return d, .Failed
	}
	verified := verify_outside(io, fd, trees)
	rest := path[:slash]
	for verified == .Ok {
		part, more := strings.split_iterator(&rest, "/")
		if !more {
			break
		}
		if part == "" {
			continue
		}
		name, name_error := strings.clone_to_cstring(part, a)
		if name_error != nil {
			verified = .Failed
			break
		}
		next, _ := io.open_dir(io.ctx, fd, name)
		released := io.close(io.ctx, fd)
		fd = next
		if !released {
			// The walk ends here; a successor that was opened is closed once.
			if fd >= 0 {
				_ = io.close(io.ctx, fd)
			}
			return d, .Failed
		}
		if fd < 0 {
			return d, .Failed
		}
		verified = verify_outside(io, fd, trees)
	}
	if verified != .Ok {
		_ = io.close(io.ctx, fd)
		return d, verified
	}
	dir, err := io.open_dir(io.ctx, fd, leaf)
	if dir < 0 && err != .ENOENT {
		verified = .Failed
	} else if dir >= 0 {
		verified = verify_outside(io, dir, trees)
	}
	if verified != .Ok {
		if dir >= 0 {
			_ = io.close(io.ctx, dir)
		}
		_ = io.close(io.ctx, fd)
		return d, verified
	}
	return {parent = fd, dir = dir, leaf = leaf}, .Ok
}

// Creates a missing destination below the held parent. A directory this call
// made is confirmed by syncing that parent before anything is put into it. What
// is opened is checked again, also when somebody else created it first. Ok only
// with custody of the held directory, whoever made it.
@(private = "file")
destination_create :: proc(io: Convert_Io, d: ^Destination, trees: []Identity) -> Destination_Status {
	if d.dir >= 0 {
		return .Ok if io.custody(io.ctx, d.dir) else .Untrusted
	}
	switch io.make_dir(io.ctx, d.parent, d.leaf) {
	case .Failed:
		return .Failed
	case .Created:
		if io.sync(io.ctx, d.parent) != .NONE {
			return .Unconfirmed
		}
	case .Existing:
	}
	dir, _ := io.open_dir(io.ctx, d.parent, d.leaf)
	if dir < 0 {
		return .Failed
	}
	status := verify_outside(io, dir, trees)
	if status != .Ok {
		_ = io.close(io.ctx, dir)
		return status
	}
	d.dir = dir
	return .Ok if io.custody(io.ctx, dir) else .Untrusted
}

// Closes the directory and then its parent, each once. released is false when
// either close failed; both are attempted either way.
@(private)
destination_close :: proc(io: Convert_Io, d: ^Destination) -> (released: bool) {
	released = true
	if d.dir >= 0 {
		released = io.close(io.ctx, d.dir)
	}
	if d.parent >= 0 {
		parent_released := io.close(io.ctx, d.parent)
		released = released && parent_released
	}
	d.parent, d.dir = -1, -1
	return
}

// Whether the name still holds the file this call created. A name that cannot
// be read counts as changed.
@(private = "file")
still_staged :: proc(io: Convert_Io, dir: i32, name: cstring, acquired: Identity) -> bool {
	current, known := io.entry(io.ctx, dir, name)
	return known && current == acquired
}

// Writes and syncs bytes to a new stage file below dir, leaves its name in name
// and returns the identity of the file. Only the file this call created is ever
// removed, and nothing is removed when its identity cannot be told.
@(private = "file")
stage_write :: proc(io: Convert_Io, dir: i32, bytes: []u8, name: ^Convert_Stage_Name) -> (acquired: Identity, ok: bool) {
	hex := "0123456789abcdef"
	for _ in 0 ..< CONVERT_STAGE_TRIES {
		nonce: [8]u8
		io.nonce(io.ctx, nonce[:])
		copy(name[:], CONVERT_STAGE_PREFIX)
		for value, i in nonce {
			at := len(CONVERT_STAGE_PREFIX) + 2 * i
			name[at], name[at + 1] = hex[value >> 4], hex[value & 15]
		}
		name[len(name) - 1] = 0
		stage := cstring(&name[0])
		fd, err := io.create(io.ctx, dir, stage)
		if fd < 0 {
			if err == .EEXIST || err == .EINTR {
				continue
			}
			return {}, false
		}
		identity, known := io.identify(io.ctx, fd)
		written := known
		interrupts := 0
		rest := bytes
		for written && len(rest) > 0 {
			n, write_error := io.write(io.ctx, fd, rest)
			if n > 0 {
				rest = rest[n:]
				continue
			}
			if n < 0 && write_error == .EINTR && interrupts < INTERRUPTS {
				interrupts += 1
				continue
			}
			written = false
		}
		for written {
			sync_error := io.sync(io.ctx, fd)
			if sync_error == .NONE {
				break
			}
			if sync_error != .EINTR || interrupts >= INTERRUPTS {
				written = false
			}
			interrupts += 1
		}
		if !io.close(io.ctx, fd) {
			written = false
		}
		if !written && known && still_staged(io, dir, stage, identity) {
			io.unlink(io.ctx, dir, stage)
		}
		return identity, written
	}
	return {}, false
}

// One exclusive rename of a synced staged file. None on success.
@(private = "file")
publish :: proc(io: Convert_Io, dir: i32, leaf: cstring, bytes: []u8) -> wc.Code {
	name: Convert_Stage_Name
	acquired, staged := stage_write(io, dir, bytes, &name)
	if !staged {
		return .Write_Failed
	}
	stage := cstring(&name[0])
	// What another writer put under the name is neither published nor removed.
	if !still_staged(io, dir, stage, acquired) {
		return .Write_Failed
	}
	err := io.rename(io.ctx, dir, stage, leaf)
	if err == .NONE {
		return .None
	}
	if still_staged(io, dir, stage, acquired) {
		io.unlink(io.ctx, dir, stage)
	}
	return .Output_Exists if err == .EEXIST else .Write_Failed
}

@(private = "file")
Planned :: struct {
	name, file: []string,
	leaf:       []cstring,
}

// The names of every converted result and room for its refusal, so that
// recording a failed publication cannot fail.
@(private = "file")
plan_results :: proc(results: []wc.Result, output: string, a: mem.Allocator) -> (p: Planned, ok: bool) {
	name_error, file_error, leaf_error: mem.Allocator_Error
	p.name, name_error = make([]string, len(results), a)
	p.file, file_error = make([]string, len(results), a)
	p.leaf, leaf_error = make([]cstring, len(results), a)
	if name_error != nil || file_error != nil || leaf_error != nil {
		return p, false
	}
	for &result, i in results {
		if len(result.refusals) > 0 {
			continue
		}
		p.name[i], name_error = strings.concatenate({result.id, ".json"}, a)
		if name_error != nil {
			return p, false
		}
		p.file[i], file_error = strings.concatenate({output, "/", p.name[i]}, a)
		p.leaf[i], leaf_error = strings.clone_to_cstring(p.name[i], a)
		if file_error != nil || leaf_error != nil || reserve(&result.refusals, 1) != nil {
			return p, false
		}
	}
	return p, true
}

@(private)
CONVERT_OUTSIDE :: "workflow convert: --dir must be outside every source folder"
@(private)
CONVERT_SHARED :: "workflow convert: --dir must be owned by you, not writable by group or others, and have no ACL"

// Publishes the converted results into dest, when output is not "", writes the
// report and closes dest: a close that fails after the effects fails the call and
// keeps every committed file. diagnostic is "" or what the caller says on
// stderr. It borrows a.
@(private)
convert_finish :: proc(
	io: Convert_Io, sources: []wc.Source, results: []wc.Result, dest: ^Destination,
	output: string, trees: []Identity, json: bool, a: mem.Allocator,
) -> (status: int, diagnostic: string) {
	written := output != ""
	planned: Planned
	cannot_create, cannot_confirm, cannot_keep, cannot_close: string
	if written {
		ok: bool
		planned, ok = plan_results(results, output, a)
		create_error, confirm_error, keep_error, close_error: mem.Allocator_Error
		cannot_create, create_error = strings.concatenate({"cannot create directory '", output, "'"}, a)
		cannot_confirm, confirm_error = strings.concatenate({"cannot confirm the files in ", output}, a)
		cannot_keep, keep_error = strings.concatenate({"cannot confirm the new directory ", output}, a)
		cannot_close, close_error = strings.concatenate({"cannot close the destination ", output}, a)
		if !ok || create_error != nil || confirm_error != nil || keep_error != nil || close_error != nil {
			return 1, "not enough memory"
		}
	}
	capacity, fits := wc.report_capacity(sources, results, planned.file if written else nil, planned.name, json)
	if !fits {
		return 1, "workflow convert: the report would exceed 16 MiB"
	}
	buffer, buffer_error := make([]u8, capacity, a)
	if buffer_error != nil {
		return 1, "not enough memory"
	}

	// Effects start here. Nothing below allocates.
	synced, recorded := true, true
	if written {
		switch destination_create(io, dest, trees) {
		case .Inside:
			return 2, CONVERT_OUTSIDE
		case .Failed:
			return 1, cannot_create
		case .Untrusted:
			return 1, CONVERT_SHARED
		case .Unconfirmed:
			return 1, cannot_keep
		case .Ok:
		}
		published := false
		for &result, i in results {
			if len(result.refusals) > 0 {
				continue
			}
			code := publish(io, dest.dir, planned.leaf[i], result.bytes)
			if code != .None {
				recorded = wc.refuse_result(&result, code, planned.name[i]) && recorded
				continue
			}
			result.file = planned.file[i]
			published = true
		}
		if published {
			synced = io.sync(io.ctx, dest.dir) == .NONE
		}
	}

	report, formatted := wc.write_report(buffer, sources, results, json, written)
	for result in results {
		if len(result.refusals) > 0 {
			status = 1
		}
	}
	if !formatted || !recorded || !io.out(io.ctx, report) {
		status = 1
	}
	released := destination_close(io, dest)
	if !synced {
		return 1, cannot_confirm
	}
	if !released {
		return 1, cannot_close
	}
	return status, ""
}
