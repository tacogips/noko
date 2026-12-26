#+build darwin
// The private staging directory of one archive command: held by descriptor,
// its entries remembered by identity, its programs started relative to the
// held directory and nothing removed that this process did not create.
//
// Trust boundary: the stage is made inside a workspace directory that exists,
// belongs to this user, gives group and others nothing and is neither the input
// nor the output directory. Only this user's processes can change names in it,
// and they are trusted not to change one between its exclusive creation and the
// first look at it. Every later step is checked against that first identity.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "../../packaging"

foreign import libsystem "system:c"

@(default_calling_convention = "c")
foreign libsystem {
	@(private = "file", link_name = "renameatx_np")
	c_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

// Refuse to replace an existing name.
@(private = "file")
RENAME_EXCL :: 0x4

@(private = "file")
PROBE_NAME :: ".probe"

// What tests do at fixed points of one archive command. All are optional.
Capture_Hook :: struct {
	data:        rawptr,
	// Every input is captured.
	call:        proc(data: rawptr),
	// The stage exists and its identity is recorded, but it is not yet open.
	acquired:    proc(data: rawptr, stage: string),
	// A staged file exists and its content is about to be written.
	writing:     proc(data: rawptr, stage, name: string),
	// Every member is staged and nothing has been started.
	staged:      proc(data: rawptr, stage: string),
	// A version run has started and has not been waited for.
	launched:    proc(data: rawptr, stage: string),
	// The started program has been waited for.
	reaped:      proc(data: rawptr),
	// Reports the close of one descriptor as failed, after it was closed.
	close_fails: proc(data: rawptr, site: Close_Site) -> bool,
	// A staged write fails after this many bytes. 0 refuses none.
	write_limit: int,
}

// The closes whose failure refuses the archive.
Close_Site :: enum u8 {
	Compare, // a staged member read back
	Output, // the captured standard output
	Null, // the parent's /dev/null
}

// Closes fd exactly once. A failed close is never retried.
@(private = "file")
close_once :: proc(fd: posix.FD, site: Close_Site, hooks: Capture_Hook) -> bool {
	closed := posix.close(fd) == .OK
	if hooks.close_fails != nil && hooks.close_fails(hooks.data, site) {closed = false}
	return closed
}

@(private)
Identity :: struct {
	device, inode: u64,
}

@(private = "file")
Staged :: struct {
	name: cstring,
	id:   Identity,
	data: []u8, // the captured bytes, nil for the probe output
}

// lifetime: every string and slice lives in the allocator of stage_open, and
// the content borrows from the captured members. One owner calls stage_close.
Stage :: struct {
	parent, fd: posix.FD,
	leaf:       cstring,
	path:       string, // for messages and hooks, never used to reach a file
	id:         Identity,
	entries:    [dynamic]Staged,
}

@(private)
identity_of :: proc(s: posix.stat_t) -> Identity {
	return {u64(u32(s.st_dev)), u64(s.st_ino)}
}

// Whether name below dir, not following a link, is the object id.
@(private)
is_at :: proc(dir: posix.FD, name: cstring, id: Identity) -> bool {
	s: posix.stat_t
	return posix.fstatat(dir, name, &s, {.SYMLINK_NOFOLLOW}) == .OK && identity_of(s) == id
}

// A new file of the stage, remembered before anything is written to it.
@(private = "file")
create_entry :: proc(s: ^Stage, name: string, mode: posix.mode_t, data: []u8, allocator: mem.Allocator) -> (posix.FD, Fault) {
	cname, name_err := strings.clone_to_cstring(name, allocator)
	// Room for the record exists before the file does.
	if name_err != nil || reserve(&s.entries, len(s.entries) + 1) != nil {return -1, .Out_Of_Memory}
	fd := posix.openat(s.fd, cname, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC}, mode)
	if fd < 0 {return -1, .Write}
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK {
		posix.close(fd)
		return -1, .Write
	}
	append(&s.entries, Staged{cname, identity_of(info), data}) // safety: reserved above
	return fd, .None
}

@(private = "file")
write_all :: proc(fd: posix.FD, data: []u8, limit: int) -> bool {
	end := min(len(data), limit) if limit > 0 else len(data)
	for at := 0; at < end; {
		n := posix.write(fd, raw_data(data[at:end]), uint(end - at))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		at += int(n)
	}
	return end == len(data) && posix.fsync(fd) == .OK
}

// What group and others may have on a workspace: nothing.
@(private = "file")
NOT_OWNER :: posix.mode_t{.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}

// The held workspace, refused before anything is written to it. Every guarded
// directory has to exist and be another directory.
@(private = "file")
open_workspace :: proc(path: string, guarded: []string, allocator: mem.Allocator) -> (posix.FD, Fault) {
	if path == "" {return -1, .Workspace}
	cpath, path_err := strings.clone_to_cstring(path, allocator)
	if path_err != nil {return -1, .Out_Of_Memory}
	fd := posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return -1, .Workspace}
	info: posix.stat_t
	fault := Fault.None
	if posix.fstat(fd, &info) != .OK || info.st_uid != posix.geteuid() || info.st_mode & NOT_OWNER != {} {
		fault = .Workspace
	}
	for dir in guarded {
		if fault != .None {break}
		cdir, dir_err := strings.clone_to_cstring(dir, allocator)
		other: posix.stat_t
		switch {
		case dir_err != nil: fault = .Out_Of_Memory
		case posix.stat(cdir, &other) != .OK: fault = .Write
		case identity_of(other) == identity_of(info): fault = .Workspace
		}
	}
	if fault != .None {
		posix.close(fd)
		return -1, fault
	}
	return fd, .None
}

// Says where a stage or staging directory that could not be removed or held is,
// as far as is known.
@(private)
report_left :: proc(what: string, parent: posix.FD, leaf: cstring, id: Identity, path: string) {
	if is_at(parent, leaf, id) {
		fmt.eprintf("noko-release: warning: %s retained: %s\n", what, path)
	} else {
		fmt.eprintf("noko-release: warning: %s moved or changed, location unknown: %s\n", what, path)
	}
}

// Writes the captured programs and companions side by side into a new private
// directory of the workspace, executable as they were captured, so a program
// finds its companions beside itself. A directory that exists is not ours and is
// left alone, and so is one that is no longer the one created. A failure removes
// what was created.
stage_open :: proc(workspace: string, guarded: []string, members: []packaging.Member, allocator: mem.Allocator, hooks := Capture_Hook{}) -> (s: Stage, fault: Fault) {
	digits: [32]u8
	// A trailing slash would follow a link given as the workspace.
	root := strings.trim_right(workspace, "/")
	leaf, leaf_fault := join_path({".stage.", fmt.bprintf(digits[:], "%d", os.get_pid())}, allocator)
	path, path_fault := join_path({root, "/", leaf}, allocator)
	cleaf, cleaf_err := strings.clone_to_cstring(leaf, allocator)
	if leaf_fault != .None || path_fault != .None || cleaf_err != nil {return {}, .Out_Of_Memory}
	entries, entries_err := make([dynamic]Staged, 0, len(members) + 1, allocator)
	if entries_err != nil {return {}, .Out_Of_Memory}
	parent, opened := open_workspace(root, guarded, allocator)
	if opened != .None {return {}, opened}
	private := posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
	if posix.mkdirat(parent, cleaf, private) != .OK {
		posix.close(parent)
		return {}, .Write
	}
	// The identity of what was created. A later occupant of the name is never adopted.
	made: posix.stat_t
	if posix.fstatat(parent, cleaf, &made, {.SYMLINK_NOFOLLOW}) != .OK || !posix.S_ISDIR(made.st_mode) || made.st_uid != posix.geteuid() {
		posix.close(parent)
		fmt.eprintf("noko-release: warning: stage moved or changed, location unknown: %s\n", path)
		return {}, .Changed
	}
	id := identity_of(made)
	if hooks.acquired != nil {hooks.acquired(hooks.data, path)}
	held := posix.openat(parent, cleaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	info: posix.stat_t
	if held < 0 || posix.fstat(held, &info) != .OK || identity_of(info) != id || !is_at(parent, cleaf, id) {
		report_left("stage", parent, cleaf, id, path)
		if held >= 0 {posix.close(held)}
		posix.close(parent)
		return {}, .Changed
	}
	s = Stage{parent, held, cleaf, path, id, entries}
	for member in members {
		fd, created := create_entry(&s, member.name, private, member.data, allocator)
		if created != .None {
			fault = created
			break
		}
		if hooks.writing != nil {hooks.writing(hooks.data, path, member.name)}
		written := posix.fchmod(fd, private) == .OK && write_all(fd, member.data, hooks.write_limit)
		if posix.close(fd) != .OK || !written {
			fault = .Write
			break
		}
	}
	if fault != .None {
		stage_close(&s)
		return {}, fault
	}
	return s, .None
}

// .None while the stage name still is the held directory and every member still
// is the file that was created, with the captured content. .Changed otherwise,
// and .Close when only closing a member failed.
stage_intact :: proc(s: ^Stage, hooks := Capture_Hook{}) -> Fault {
	if !is_at(s.parent, s.leaf, s.id) {return .Changed}
	for entry in s.entries {
		if entry.data == nil {continue}
		fd := posix.openat(s.fd, entry.name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if fd < 0 {return .Changed}
		info: posix.stat_t
		same := posix.fstat(fd, &info) == .OK && identity_of(info) == entry.id && int(info.st_size) == len(entry.data) &&
			same_content(fd, entry.data)
		closed := close_once(fd, .Compare, hooks)
		if !same {return .Changed}
		if !closed {return .Close}
	}
	return .None
}

// What a test does while one owned name is removed. Both are optional.
Remove_Hook :: struct {
	data:    rawptr,
	// Between the look at the name and its capture.
	before:  proc(data: rawptr, dir: posix.FD, name: cstring),
	// Before a captured object that is not ours goes back to its name.
	restore: proc(data: rawptr, dir: posix.FD, name: cstring),
}

// Moves name to the unused aside name, checks that the captured object is id and
// removes it. Another object goes back to its name, or stays aside: the rename
// back is exclusive, so a new occupant is never replaced.
@(private)
remove_owned :: proc(dir: posix.FD, name, aside: cstring, id: Identity, flags: posix.AT_Flags, hook := Remove_Hook{}) -> bool {
	if !is_at(dir, name, id) {return false}
	if hook.before != nil {hook.before(hook.data, dir, name)}
	if c_renameatx(i32(dir), name, i32(dir), aside, RENAME_EXCL) != 0 {return false}
	if is_at(dir, aside, id) && posix.unlinkat(dir, aside, flags) == .OK {return true}
	if hook.restore != nil {hook.restore(hook.data, dir, name)}
	_ = c_renameatx(i32(dir), aside, i32(dir), name, RENAME_EXCL)
	return false
}

// Removes the entries this process created and then the directory, only while
// each name still holds that object. Anything else is retained and reported.
// Closes both handles and leaves s empty. False means something remains or its
// whereabouts are unknown.
stage_close :: proc(s: ^Stage) -> (clean: bool) {
	if s.path == "" {return true}
	whole := true
	for entry in s.entries {
		buffer: [64]u8
		aside := fmt.bprintf(buffer[:len(buffer) - 1], ".gone.%d", entry.id.inode)
		buffer[len(aside)] = 0
		whole = remove_owned(s.fd, entry.name, cstring(raw_data(buffer[:])), entry.id, {}) && whole
	}
	aside: [64]u8
	name := fmt.bprintf(aside[:len(aside) - 1], ".stage.gone.%d", s.id.inode)
	aside[len(name)] = 0
	// Removing a directory fails while it holds anything.
	whole = remove_owned(s.parent, s.leaf, cstring(raw_data(aside[:])), s.id, {.REMOVEDIR}) && whole
	if !whole {report_left("stage", s.parent, s.leaf, s.id, s.path)}
	if posix.close(s.fd) != .OK {whole = false}
	if posix.close(s.parent) != .OK {whole = false}
	s^ = {}
	return whole
}

// Starts program with the held stage as working directory and stdout in out.
// Returns -1 when no process was made.
@(private = "file")
launch :: proc(dir, out, null: posix.FD, program, command: cstring) -> posix.pid_t {
	argv := [3]cstring{program, command, nil}
	// A nil environment would inherit ours, so it is given in full.
	environment := [2]cstring{"LC_ALL=C", nil}
	pid := posix.fork()
	if pid == 0 {
		// safety: only async-signal-safe calls between fork and execve.
		if posix.fchdir(dir) == .OK && posix.dup2(null, posix.STDIN_FILENO) >= 0 &&
		   posix.dup2(out, posix.STDOUT_FILENO) >= 0 && posix.dup2(null, posix.STDERR_FILENO) >= 0 {
			posix.execve(program, raw_data(argv[:]), raw_data(environment[:]))
		}
		posix._exit(126)
	}
	return pid
}

// Starts `program command` from the held stage with only LC_ALL=C and requires a
// normal exit 0 and exactly `expected` on standard output within
// VERSION_TIMEOUT. The stage is checked before the start and after the wait.
run_version :: proc(s: ^Stage, program, command, expected: string, allocator: mem.Allocator, hooks := Capture_Hook{}) -> Fault {
	cprogram, program_err := strings.clone_to_cstring(program, allocator)
	ccommand, command_err := strings.clone_to_cstring(command, allocator)
	if program_err != nil || command_err != nil {return .Out_Of_Memory}
	if before := stage_intact(s, hooks); before != .None {return before}
	output, created := create_entry(s, PROBE_NAME, {.IRUSR, .IWUSR}, nil, allocator)
	if created != .None {return created}
	fault := probe(s, output, cprogram, ccommand, expected, hooks)
	if !close_once(output, .Output, hooks) && fault == .None {fault = .Close}
	// The probe file goes now, so the next program gets a new one.
	entry := pop(&s.entries)
	if !remove_owned(s.fd, entry.name, ".probe.gone", entry.id, {}) && fault == .None {fault = .Changed}
	return fault
}

@(private = "file")
probe :: proc(s: ^Stage, output: posix.FD, program, command: cstring, expected: string, hooks: Capture_Hook) -> Fault {
	null := posix.open("/dev/null", {.RDWR, .CLOEXEC})
	if null < 0 {return .Version_Run}
	pid := launch(s.fd, output, null, program, command)
	closed := close_once(null, .Null, hooks)
	if pid < 0 {return .Version_Run}
	if hooks.launched != nil {hooks.launched(hooks.data, s.path)}
	// A started program is waited for whatever failed, and the close came first.
	fault := judge(s, output, pid, expected, hooks)
	return .Close if !closed else fault
}

// Reaps the started program and judges what it wrote.
@(private = "file")
judge :: proc(s: ^Stage, output: posix.FD, pid: posix.pid_t, expected: string, hooks: Capture_Hook) -> Fault {
	process, _ := os.process_open(int(pid))
	state, wait_err := os.process_wait(process, VERSION_TIMEOUT)
	if wait_err != nil {
		// Kill, then wait again to reap. The second wait is bounded too.
		_ = posix.kill(pid, .SIGKILL)
		_, reap_err := os.process_wait(process, VERSION_TIMEOUT)
		if reap_err == nil && hooks.reaped != nil {hooks.reaped(hooks.data)}
		return .Version_Run
	}
	if hooks.reaped != nil {hooks.reaped(hooks.data)}
	if after := stage_intact(s, hooks); after != .None {return after}
	if !state.exited || !state.success {return .Version_Run}
	buffer: [MAX_VERSION_OUTPUT + 1]u8
	got := 0
	for got < len(buffer) {
		n := posix.pread(output, raw_data(buffer[got:]), uint(len(buffer) - got), posix.off_t(got))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n < 0 {return .Version_Run}
		if n == 0 {break}
		got += int(n)
	}
	if got > MAX_VERSION_OUTPUT {return .Version_Run}
	return .None if string(buffer[:got]) == expected else .Version_Run
}
