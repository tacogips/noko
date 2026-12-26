#+build darwin
// Private file admission and atomic replacement. Directories are walked from
// "/" without following links. Reads never create anything.
package configtoml

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

foreign import configtoml_libc "system:c"

@(default_calling_convention = "c")
foreign configtoml_libc {
	@(private, link_name = "__error")
	ct_errno :: proc() -> ^i32 ---
	@(private, link_name = "renameatx_np")
	ct_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
	@(private, link_name = "flock")
	ct_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
ENOMEM :: 12
@(private)
EEXIST :: 17
@(private)
EWOULDBLOCK :: 35
@(private)
LOCK_EXCLUSIVE :: 2
@(private)
LOCK_NONBLOCK :: 4
@(private)
ENOTDIR :: 20
@(private)
RENAME_EXCL :: 4
@(private)
TEMP_ATTEMPTS :: 8
// How long a writer waits for the guard, and the longest wait between attempts.
@(private)
LOCK_LIMIT :: 10 * time.Second
@(private)
LOCK_PAUSE_MAX :: 50 * time.Millisecond
// Interrupted reads or writes accepted in a row. Progress starts the count anew.
// The guard deadline does not cover them.
@(private)
TRANSFER_RETRIES :: 16
// Fresh opens of one admission while other writers replace the file.
@(private)
ADMIT_ATTEMPTS :: 4

// Root owned system links that Darwin places in front of temporary trees.
@(private)
SYSTEM_LINKS := [2]string{"/var", "/tmp"}

@(private)
Meta :: struct {
	links:      u64,
	size:       i64,
	uid, mode:  u32,
}

@(private)
TYPE_MASK :: 0o170000
@(private)
TYPE_REGULAR :: 0o100000
@(private)
TYPE_DIRECTORY :: 0o040000
@(private)
TYPE_LINK :: 0o120000

@(private)
meta_of :: proc(s: posix.stat_t) -> Meta {
	return {u64(s.st_nlink), i64(s.st_size), u32(s.st_uid), u32(transmute(posix._mode_t)s.st_mode)}
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
lstat_path :: proc(path: string, allocator: mem.Allocator) -> (m: Meta, err: i32) {
	c, clone_err := strings.clone_to_cstring(path, allocator)
	if clone_err != nil || c == nil {return {}, ENOMEM}
	s: posix.stat_t
	if posix.lstat(c, &s) != .OK {return {}, ct_errno()^}
	return meta_of(s), 0
}

// What one look at a name answered. A link is Present, also a dangling one.
Probe :: enum u8 {
	Unreadable, // the name could not be inspected, so nothing is claimed
	Out_Of_Memory,
	Absent,
	Present,
}

// The answer for the errno of an lstat, 0 meaning it succeeded.
probe_of :: proc(err: i32) -> Probe {
	switch err {
	case 0: return .Present
	case ENOENT, ENOTDIR: return .Absent
	case ENOMEM: return .Out_Of_Memory
	}
	return .Unreadable
}

// Does anything, of any type, have this name?
path_exists :: proc(path: string, allocator: mem.Allocator) -> Probe {
	_, err := lstat_path(path, allocator)
	return probe_of(err)
}

@(private)
Walk_Error :: enum u8 {
	None,
	Symlink,
	Unsafe,
	Io,
}

@(private)
DIR_FLAGS :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}

@(private)
trusted_link :: proc(parent: i32, prefix: string, link: Meta) -> bool {
	listed := false
	for s in SYSTEM_LINKS {
		if s == prefix {listed = true}
	}
	if !listed || link.uid != 0 {return false}
	ps: posix.stat_t
	if posix.fstat(posix.FD(parent), &ps) != .OK {return false}
	pm := meta_of(ps)
	return pm.uid == 0 && pm.mode & 0o022 == 0
}

// Open the directory that holds path's last component.
@(private)
open_parent :: proc(path: string, create: bool, allocator: mem.Allocator) -> (fd: i32, leaf: cstring, err: Walk_Error) {
	slash := strings.last_index_byte(path, '/')
	if slash < 0 || slash == len(path) - 1 {return -1, nil, .Unsafe}
	leaf_c, leaf_err := strings.clone_to_cstring(path[slash + 1:], allocator)
	if leaf_err != nil || leaf_c == nil {return -1, nil, .Io}
	leaf = leaf_c
	cur := i32(posix.open("/", DIR_FLAGS))
	if cur < 0 {return -1, nil, .Io}
	keep := false
	defer if !keep {close_fd(cur)}
	start := 1
	for start < slash {
		end := start
		for end < slash && path[end] != '/' {end += 1}
		part := path[start:end]
		start = end + 1
		if part == "" || part == "." {continue}
		name, name_err := strings.clone_to_cstring(part, allocator)
		if name_err != nil || name == nil {return -1, nil, .Io}
		created := false
		next := i32(posix.openat(posix.FD(cur), name, DIR_FLAGS))
		if next < 0 && ct_errno()^ == ENOENT && create {
			if posix.mkdirat(posix.FD(cur), name, transmute(posix.mode_t)u16(0o700)) == .OK {
				created = true
			} else if ct_errno()^ != EEXIST {
				return -1, nil, .Io
			}
			next = i32(posix.openat(posix.FD(cur), name, DIR_FLAGS))
		}
		if next < 0 {
			s: posix.stat_t
			if posix.fstatat(posix.FD(cur), name, &s, {.SYMLINK_NOFOLLOW}) != .OK {return -1, nil, .Io}
			m := meta_of(s)
			if m.mode & TYPE_MASK != TYPE_LINK {return -1, nil, m.mode & TYPE_MASK == TYPE_DIRECTORY ? .Io : .Unsafe}
			if !trusted_link(cur, path[:end], m) {return -1, nil, .Symlink}
			next = i32(posix.openat(posix.FD(cur), name, {.DIRECTORY, .CLOEXEC, .NONBLOCK}))
			if next < 0 {return -1, nil, .Io}
		}
		if created && posix.fchmod(posix.FD(next), transmute(posix.mode_t)u16(0o700)) != .OK {
			close_fd(next)
			return -1, nil, .Io
		}
		close_fd(cur)
		cur = next
	}
	keep = true
	return cur, leaf, .None
}

@(private)
read_bounded :: proc(fd: i32, limit: int, allocator: mem.Allocator, hook := Write_Hook{}) -> (data: []u8, ok: bool) {
	out := make([dynamic]u8, allocator)
	complete := false
	defer if !complete {delete(out)}
	chunk: [16 * 1024]u8
	interruptions := 0
	for len(out) <= limit {
		n: int
		err: i32
		if hook.read != nil {
			n, err = hook.read(hook.data, fd, chunk[:])
		} else {
			n = int(posix.read(posix.FD(fd), raw_data(chunk[:]), len(chunk)))
			if n < 0 {err = ct_errno()^}
		}
		if n < 0 && err == EINTR && interruptions < TRANSFER_RETRIES {
			interruptions += 1
			continue
		}
		if n < 0 || n > len(chunk) {return nil, false}
		if n == 0 {break}
		interruptions = 0
		// A short append would leave a prefix that can parse as a whole file.
		added, append_err := append(&out, ..chunk[:n])
		if append_err != nil || added != n {return nil, false}
	}
	complete = true
	return out[:], true
}

// Filesystem invariants of resolved locations.
@(private)
check_resolved_paths :: proc(p: Runtime_Paths, allocator: mem.Allocator) -> Admission_Error {
	if path_depth(p.database) < 2 {
		return {.Invalid_Path, "paths.database must have a non-root parent directory and filename"}
	}
	database, database_err := lstat_path(p.database, allocator)
	if database_err == ENOMEM {return {.Unreadable, OUT_OF_MEMORY}}
	if database_err == 0 && database.mode & TYPE_MASK == TYPE_DIRECTORY {
		return {.Invalid_Path, "paths.database must not point to a directory"}
	}
	if path_depth(p.artifact_root) == 0 || path_depth(p.event_root) == 0 || path_depth(p.web_auth_root) == 0 {
		return {.Invalid_Path, "a root path must not be /"}
	}
	for dir in ([]string{p.artifact_root, p.event_root}) {
		m, err := lstat_path(dir, allocator)
		if err == ENOMEM {return {.Unreadable, OUT_OF_MEMORY}}
		if err == 0 && m.mode & TYPE_MASK == TYPE_REGULAR {
			return {.Invalid_Path, "paths.artifact_root and paths.event_root must not point to an existing file"}
		}
	}
	return {}
}

// Parse text and validate every managed invariant.
parse_and_validate_toml :: proc(text, home: string, allocator: mem.Allocator) -> (config: Runtime_Config, root: ^Table, error: Admission_Error) {
	parsed, ok := parse_toml(text, allocator)
	if !ok {return {}, nil, {.Toml_Syntax, "invalid TOML syntax, duplicate key or redefined table"}}
	config, error = validate_document(parsed, home, allocator)
	if error.kind == .None {error = check_resolved_paths(config.paths, allocator)}
	if error.kind != .None {return {}, nil, error}
	return config, parsed, {}
}

@(private)
refused_admission :: proc(kind: Admission_Kind, message: string) -> Admission {
	return {state = .Invalid, error = {kind, message}, present = true}
}

@(private)
absent_admission :: proc(home: string, allocator: mem.Allocator) -> Admission {
	if !is_valid_abs_path(home) {
		return {state = .Invalid, error = {.Invalid_Path, "missing or invalid home directory"}}
	}
	paths, joined := default_runtime_paths(home, allocator)
	if !joined {return refused_admission(.Unreadable, OUT_OF_MEMORY)}
	return {state = .Absent_Defaults, config = {paths = paths}}
}

// Stage B admission of the located file. Nothing is created.
admit_config :: proc(location: Location, home: string, allocator: mem.Allocator) -> Admission {
	return admit_config_hooked(location, home, {}, allocator)
}

@(private)
admit_config_hooked :: proc(location: Location, home: string, hook: Write_Hook, allocator: mem.Allocator) -> Admission {
	refuse := refused_admission
	named, lerr := lstat_path(location.path, allocator)
	if lerr == ENOENT || lerr == ENOTDIR {return absent_admission(home, allocator)}
	if lerr != 0 {
		return {state = .Invalid, error = {.Unreadable, "configuration path cannot be inspected"}}
	}
	if named.mode & TYPE_MASK == TYPE_LINK {
		return refuse(.Symlink_Or_Hardlink, "configuration path must not be a symbolic link")
	}
	dir, leaf, werr := open_parent(location.path, false, allocator)
	if werr == .Symlink {return refuse(.Symlink_Or_Hardlink, "a parent directory is a symbolic link")}
	if werr != .None {return refuse(.Unreadable, "parent directory cannot be opened")}
	defer close_fd(dir)
	return admit_leaf(dir, leaf, home, hook, allocator)
}

@(private)
same_file :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

// The entry under name, without following a link, when it is still the staged
// file.
@(private)
staged_entry :: proc(dir: i32, name: cstring, staged: posix.stat_t) -> (m: Meta, same: bool) {
	named: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &named, {.SYMLINK_NOFOLLOW}) != .OK || !same_file(staged, named) {
		return {}, false
	}
	return meta_of(named), true
}

// The staged file may take the target's name only while it is still what was
// written: private, singly linked and exactly size bytes long.
@(private)
stage_intact :: proc(dir: i32, name: cstring, staged: posix.stat_t, size: int) -> bool {
	m, same := staged_entry(dir, name, staged)
	return same && m.mode == TYPE_REGULAR | 0o600 && m.uid == u32(posix.geteuid()) && m.links == 1 && m.size == i64(size)
}

// Admit the file named leaf below an already opened parent directory. A writer
// that renames a file over the name, or moves the file aside, between the open
// and the inspection leaves the opened one behind: when the name then holds
// another regular file, the name is opened again, a bounded number of times.
@(private)
admit_leaf :: proc(dir: i32, leaf: cstring, home: string, hook: Write_Hook, allocator: mem.Allocator) -> Admission {
	for _ in 0 ..< ADMIT_ATTEMPTS {
		fd := i32(posix.openat(posix.FD(dir), leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC}))
		if fd < 0 {return refused_admission(.Unreadable, "configuration file cannot be opened")}
		reach(hook, .Opened)
		admission, replaced := admit_opened(dir, leaf, fd, home, hook, allocator)
		close_fd(fd)
		if !replaced {return admission}
	}
	return refused_admission(.Unreadable, "configuration file is being replaced by another writer; try again")
}

// Inspect and read the opened file. replaced asks for a fresh open.
@(private)
admit_opened :: proc(dir: i32, leaf: cstring, fd: i32, home: string, hook: Write_Hook, allocator: mem.Allocator) -> (admission: Admission, replaced: bool) {
	refuse := refused_admission
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return refuse(.Unreadable, "configuration file cannot be inspected"), false}
	m := meta_of(s)
	// The opened file is read only while the name still holds it: one link
	// alone does not say that this is the link at the name.
	named: posix.stat_t
	if posix.fstatat(posix.FD(dir), leaf, &named, {.SYMLINK_NOFOLLOW}) != .OK {
		return refuse(.Unreadable, "configuration file was removed while it was read"), false
	}
	if meta_of(named).mode & TYPE_MASK == TYPE_LINK {
		return refuse(.Symlink_Or_Hardlink, "configuration path must not be a symbolic link"), false
	}
	if !same_file(s, named) && m.mode & TYPE_MASK == TYPE_REGULAR && meta_of(named).mode & TYPE_MASK == TYPE_REGULAR {
		return {}, true
	}
	if !same_file(s, named) || m.mode & TYPE_MASK != TYPE_REGULAR || m.links != 1 {
		return refuse(.Symlink_Or_Hardlink, "configuration must be a single-link regular file"), false
	}
	if m.uid != u32(posix.geteuid()) || m.mode & 0o7777 != 0o600 {
		return refuse(.Insecure_Permissions, "configuration must be owned by the current user with mode 0600"), false
	}
	if m.size > MAX_CONFIG_BYTES {return refuse(.Unreadable, "configuration file is larger than 1 MiB"), false}
	data, rok := read_bounded(fd, MAX_CONFIG_BYTES, allocator, hook)
	if !rok || len(data) > MAX_CONFIG_BYTES {return refuse(.Unreadable, "configuration file cannot be read within 1 MiB"), false}
	text := string(data)
	if !utf8.valid_string(text) {return refuse(.Invalid_Utf8, "configuration file is not valid UTF-8"), false}
	config, root, error := parse_and_validate_toml(text, home, allocator)
	if error.kind != .None {return refuse(error.kind, error.message), false}
	return {state = .Valid, config = config, text = text, root = root, present = true}, false
}

@(private)
write_all_fd :: proc(fd: i32, data: []u8, hook := Write_Hook{}) -> bool {
	done, interruptions := 0, 0
	for done < len(data) {
		rest := data[done:]
		n: int
		err: i32
		if hook.write != nil {
			n, err = hook.write(hook.data, fd, rest)
		} else {
			n = int(posix.write(posix.FD(fd), raw_data(rest), uint(len(rest))))
			if n < 0 {err = ct_errno()^}
		}
		if n < 0 && err == EINTR && interruptions < TRANSFER_RETRIES {
			interruptions += 1
			continue
		}
		if n <= 0 || n > len(rest) {return false}
		done += n
		interruptions = 0
	}
	return true
}

// Replace the file through a private sibling and rename. Links, special files,
// hard links, foreign owners and unsafe parents are refused even with force.
write_config_atomic :: proc(location: Location, content: string, force: bool, allocator: mem.Allocator) -> Write_Error {
	return write_config_atomic_hooked(location, content, force, {}, allocator)
}

@(private)
write_config_atomic_hooked :: proc(location: Location, content: string, force: bool, hook: Write_Hook, allocator: mem.Allocator) -> Write_Error {
	dir, leaf, error := open_guarded_parent(location.path, hook, allocator)
	if error != .None {return error}
	reach(hook, .Locked)
	result := publish_guarded(dir, leaf, content, force, hook, allocator)
	// Closing releases the guard. A refusal keeps its own error.
	if !close_handle(hook, dir, .Guard) && result == .None {return .Unconfirmed}
	return result
}

// Open, creating as needed, the private parent directory and hold its exclusive
// guard. Every writer takes it, so admission through parent sync cannot
// interleave between cooperating writers. Closing dir releases the guard. The
// guard is on the directory because the file itself is replaced by a rename.
// The wait for another writer ends after LOCK_LIMIT.
@(private)
open_guarded_parent :: proc(path: string, hook: Write_Hook, allocator: mem.Allocator) -> (dir: i32, leaf: cstring, error: Write_Error) {
	fd, name, werr := open_parent(path, true, allocator)
	if werr != .None {return -1, nil, .Inadmissible_Target}
	keep := false
	defer if !keep {_ = close_handle(hook, fd, .Guard)}
	ds: posix.stat_t
	if posix.fstat(posix.FD(fd), &ds) != .OK {return -1, nil, .Inadmissible_Target}
	dm := meta_of(ds)
	if dm.uid != u32(posix.geteuid()) || dm.mode & 0o777 != 0o700 {return -1, nil, .Inadmissible_Target}
	if taken := take_guard(fd, hook); taken != .None {return -1, nil, taken}
	keep = true
	return fd, name, .None
}

// Only nonblocking attempts, with a doubling pause between them. One monotonic
// deadline covers pauses, interrupted calls and the successful call itself: a
// guard obtained at or after it is Busy, and closing fd releases it.
@(private)
take_guard :: proc(fd: i32, hook: Write_Hook) -> Write_Error {
	start := time.tick_now()
	pause := time.Millisecond
	contended := false
	for {
		if guard_waited(hook, start) >= LOCK_LIMIT {return .Busy}
		err := try_lock(hook, fd, LOCK_EXCLUSIVE | LOCK_NONBLOCK)
		if err == 0 {return .Busy if guard_waited(hook, start) >= LOCK_LIMIT else .None}
		if err != EWOULDBLOCK && err != EINTR {return .Io}
		if err == EWOULDBLOCK && !contended {
			contended = true
			reach(hook, .Contended)
		}
		remaining := LOCK_LIMIT - guard_waited(hook, start)
		if remaining <= 0 {return .Busy}
		duration := min(pause, remaining)
		if hook.pause != nil {
			hook.pause(hook.data, duration)
		} else {
			time.sleep(duration)
		}
		pause = min(pause * 2, LOCK_PAUSE_MAX)
	}
}

@(private)
guard_waited :: proc(hook: Write_Hook, start: time.Tick) -> time.Duration {
	if hook.elapsed != nil {return hook.elapsed(hook.data)}
	return time.tick_since(start)
}

// The errno of one flock call, 0 when it succeeded.
@(private)
try_lock :: proc(hook: Write_Hook, fd, operation: i32) -> i32 {
	if hook.lock != nil {return hook.lock(hook.data, fd, operation)}
	return 0 if ct_flock(fd, operation) == 0 else ct_errno()^
}

@(private)
sync_handle :: proc(hook: Write_Hook, fd: i32, handle: Write_Handle) -> bool {
	if hook.sync != nil {return hook.sync(hook.data, fd, handle)}
	return posix.fsync(posix.FD(fd)) == .OK
}

// One close. It is never retried: the descriptor is gone either way.
@(private)
close_handle :: proc(hook: Write_Hook, fd: i32, handle: Write_Handle) -> bool {
	if hook.close != nil {return hook.close(hook.data, fd, handle)}
	return posix.close(posix.FD(fd)) == .OK
}

// The caller holds the guard of dir.
@(private)
publish_guarded :: proc(dir: i32, leaf: cstring, content: string, force: bool, hook: Write_Hook, allocator: mem.Allocator) -> Write_Error {
	exists := false
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), leaf, &s, {.SYMLINK_NOFOLLOW}) == .OK {
		m := meta_of(s)
		if m.mode & TYPE_MASK != TYPE_REGULAR || m.links != 1 || m.uid != u32(posix.geteuid()) {
			return .Inadmissible_Target
		}
		if !force {return .Already_Exists}
		exists = true
	} else if ct_errno()^ != ENOENT {
		return .Inadmissible_Target
	}

	temp: cstring
	fd: i32 = -1
	for attempt in 0 ..< TEMP_ATTEMPTS {
		pid_buf, seq_buf: [32]u8
		pid := strconv.write_int(pid_buf[:], i64(posix.getpid()), 10)
		seq := strconv.write_int(seq_buf[:], i64(attempt), 10)
		PREFIX :: ".noko-config."
		name, name_err := strings.concatenate({PREFIX, pid, ".", seq}, allocator)
		if name_err != nil || len(name) != len(PREFIX) + len(pid) + 1 + len(seq) {return .Io}
		copied, copy_err := strings.clone_to_cstring(name, allocator)
		if copy_err != nil || copied == nil {return .Io}
		temp = copied
		reach(hook, .Staging)
		fd = i32(posix.openat(posix.FD(dir), temp, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 || ct_errno()^ != EEXIST {break}
	}
	if fd < 0 {return .Io}
	// Which file the name must still hold before it is renamed or removed.
	staged: posix.stat_t
	identified := posix.fstat(posix.FD(fd), &staged) == .OK
	open := true
	published := false
	defer {
		if open {close_fd(fd)}
		// An occupant that is not this stage is left alone, and so is a stage
		// that has been given a second name.
		if !published && identified {
			if m, same := staged_entry(dir, temp, staged); same && m.links == 1 {_ = posix.unlinkat(posix.FD(dir), temp, {})}
		}
	}
	if !identified {return .Io}
	reach(hook, .Staged)
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {return .Io}
	if !write_all_fd(fd, transmute([]u8)content, hook) || !sync_handle(hook, fd, .Stage) {return .Io}
	// A close that reports an error may have lost bytes, so it stops the rename.
	open = false
	if !close_handle(hook, fd, .Stage) {return .Io}
	// A check covers changes visible when it runs.
	if !stage_intact(dir, temp, staged, len(content)) {return .Io}
	if !exists {
		// A file that appeared since the check is never replaced.
		if ct_renameatx(dir, temp, dir, leaf, RENAME_EXCL) != 0 {
			return ct_errno()^ == EEXIST ? .Already_Exists : .Io
		}
	} else if posix.renameat(posix.FD(dir), temp, posix.FD(dir), leaf) != .OK {
		return .Io
	}
	published = true
	reach(hook, .Renamed)
	// The new bytes are visible from here on.
	if !sync_handle(hook, dir, .Guard) {return .Unconfirmed}
	return .None
}

// Points where a test can hold one reader or writer while another acts.
@(private)
Write_Stage :: enum u8 {
	Opened, // a reader holds the file open, nothing about it is inspected yet
	Admitted, // the edit passed preflight, nothing is locked or created
	Contended, // another writer holds the parent guard
	Locked, // the guard is held, the target is not yet replaced
	Staging, // a stage name is about to be opened
	Staged, // a stage file was opened
	Renamed, // the target is replaced, the parent is not yet synced
}

// The two descriptors a write releases.
@(private)
Write_Handle :: enum u8 {
	Stage,
	Guard, // the parent directory
}

@(private)
Write_Hook :: struct {
	data:    rawptr, // lifetime: owned by the caller of the hooked write, which outlives the call
	call:    proc(data: rawptr, stage: Write_Stage),
	// Each replaces one system call in a test. A nil procedure is the real call.
	lock:    proc(data: rawptr, fd, operation: i32) -> i32, // errno, 0 on success
	elapsed: proc(data: rawptr) -> time.Duration, // since the first attempt
	pause:   proc(data: rawptr, duration: time.Duration),
	sync:    proc(data: rawptr, fd: i32, handle: Write_Handle) -> bool,
	close:   proc(data: rawptr, fd: i32, handle: Write_Handle) -> bool,
	read:    proc(data: rawptr, fd: i32, bytes: []u8) -> (n: int, err: i32),
	write:   proc(data: rawptr, fd: i32, bytes: []u8) -> (n: int, err: i32),
}

@(private)
reach :: proc(hook: Write_Hook, stage: Write_Stage) {
	if hook.call != nil {hook.call(hook.data, stage)}
}

// Set one allowlisted key. The edited document is validated before any write.
set_config_key :: proc(location: Location, home, key, value: string, allocator: mem.Allocator) -> Set_Result {
	return set_config_key_hooked(location, home, key, value, {}, allocator)
}

@(private)
set_config_key_hooked :: proc(location: Location, home, key, value: string, hook: Write_Hook, allocator: mem.Allocator) -> Set_Result {
	found_key, known := find_set_key(key)
	if !known {return {status = .Usage, message = allowed_keys_message(allocator)}}
	if !is_valid_abs_path(home) {return {status = .Usage, message = "missing or invalid home directory"}}
	// Preflight: a refused request creates nothing.
	_, preflight := render_edit(admit_config(location, home, allocator), location, home, found_key, value, allocator)
	if preflight.status != .Updated {return preflight}
	reach(hook, .Admitted)

	dir, leaf, error := open_guarded_parent(location.path, hook, allocator)
	if error != .None {return {status = .Write_Failed, message = write_error_message(error)}}
	result := set_guarded(dir, leaf, location, home, found_key, value, hook, allocator)
	// Closing releases the guard. A refusal keeps its own message.
	if !close_handle(hook, dir, .Guard) && result.status == .Updated {
		return {status = .Write_Unconfirmed, message = write_error_message(.Unconfirmed)}
	}
	return result
}

// Read, edit and publish while the caller holds the guard of dir.
@(private)
set_guarded :: proc(dir: i32, leaf: cstring, location: Location, home: string, found_key: Set_Key, value: string, hook: Write_Hook, allocator: mem.Allocator) -> Set_Result {
	// Another writer may have published since the preflight: edit what is there now.
	current: Admission
	named: posix.stat_t
	if posix.fstatat(posix.FD(dir), leaf, &named, {.SYMLINK_NOFOLLOW}) == .OK {
		if meta_of(named).mode & TYPE_MASK == TYPE_LINK {
			current = refused_admission(.Symlink_Or_Hardlink, "configuration path must not be a symbolic link")
		} else {
			current = admit_leaf(dir, leaf, home, hook, allocator)
		}
	} else if ct_errno()^ == ENOENT {
		current = absent_admission(home, allocator)
	} else {
		current = refused_admission(.Unreadable, "configuration path cannot be inspected")
	}
	rendered, result := render_edit(current, location, home, found_key, value, allocator)
	if result.status != .Updated {return result}
	reach(hook, .Locked)
	if e := publish_guarded(dir, leaf, rendered, true, hook, allocator); e != .None {
		status := Set_Status.Write_Unconfirmed if e == .Unconfirmed else Set_Status.Write_Failed
		return {status = status, message = write_error_message(e)}
	}
	return result
}

@(private)
out_of_memory_result :: proc() -> Set_Result {
	return {status = .Write_Failed, message = "out of memory while editing the configuration"}
}

// Apply one edit to an admitted document and validate the outcome. Nothing is
// written. The status is Updated when rendered may be published.
@(private)
render_edit :: proc(admission: Admission, location: Location, home: string, found_key: Set_Key, value: string, allocator: mem.Allocator) -> (rendered: string, result: Set_Result) {
	if admission.state == .Invalid {
		return "", {status = .Corrupt_Existing, message = strings.concatenate({
			"refusing to mutate invalid configuration (invalid configuration at ", location.path, ": ", admission.error.message,
			"); run `noko config validate` or `noko config init --force`",
		}, allocator)}
	}
	root := admission.state == .Valid ? admission.root : table_new(.Header, allocator)
	if root == nil {return "", out_of_memory_result()}
	clear := value == ""
	if clear && !key_clearable(found_key.rule) {
		return "", {status = .Usage, message = strings.concatenate({"'", found_key.name, "' requires a valid absolute path and cannot be cleared with an empty value"}, allocator)}
	}
	is_path := found_key.rule == .Required_Path || found_key.rule == .Optional_Path
	if !utf8.valid_string(value) || (!clear && is_path && !is_valid_abs_path(value)) {
		return "", {status = .Usage, message = strings.concatenate({"invalid value for '", found_key.name, "'"}, allocator)}
	}
	edit: Maybe(string)
	if !clear {edit = value}
	switch apply_dotted_key(root, found_key.name, edit, allocator) {
	case .Out_Of_Memory: return "", out_of_memory_result()
	case .Not_A_Table: return "", {status = .Usage, message = "a parent of the key is not a TOML table"}
	case .Applied:
	}
	complete: bool
	rendered, complete = render_toml(root, allocator)
	if !complete {return "", out_of_memory_result()}
	if len(rendered) > MAX_CONFIG_BYTES {return "", {status = .Usage, message = "configuration would exceed 1 MiB"}}
	config, _, error := parse_and_validate_toml(rendered, home, allocator)
	if error.kind != .None {return "", {status = .Usage, message = error.message}}
	return rendered, {status = .Updated, config = config}
}
