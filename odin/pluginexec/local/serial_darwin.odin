#+build darwin
// The next catalog serial watermark: written into a private holder below the
// home store before any tree changes, renamed over the recorded one only after
// the index names the plugin. The stage is known by the identity read from its
// open descriptor. Nothing is moved out of or removed from the holder unless it
// still is that file, and neither capture replaces what holds its destination.
package pluginexec_local

import "core:strings"
import "core:sys/posix"
import "../../renameexcl"

@(private)
SERIAL_HOLDER :: "/.serial."
@(private)
SERIAL_HOLDER_RANDOM :: "XXXXXXXX"
@(private)
SERIAL_STAGE :: "stage" // where the stage is created
@(private)
SERIAL_COMMIT :: "commit" // captured for the transfer
@(private)
SERIAL_DROP :: "drop" // captured for removal

// One stage and its holder. The zero value owns nothing. The single owner is
// the install that staged it, which ends it with close_serial.
// lifetime: holder_path and holder_name live in the allocator of stage_serial,
// which outlives the install; holder_name points into holder_path's buffer.
@(private)
Staged_Serial :: struct {
	home, holder:         posix.FD,
	home_open, held_open: bool,
	holder_path:          string, // empty until the holder exists
	holder_name:          cstring, // its name below home
	holder_id, id:        Object_Id, // zero when an identity was never read
	leaf:                 cstring, // where the stage was last put; nil when none is left
}

// How far the transfer of a stage got.
@(private)
Serial_Commit :: enum u8 {
	Recorded, // replaced, confirmed and synced
	Refused, // not renamed: the recorded serial is unchanged
	Unsynced, // replaced and confirmed, a directory sync failed
	Unconfirmed, // which file is recorded could not be established
}

// The name in an open directory is exactly the file id, with one link.
@(private)
is_object :: proc(dir: posix.FD, name: cstring, id: Object_Id) -> bool {
	if id == {} {return false}
	s: posix.stat_t
	if posix.fstatat(dir, name, &s, {.SYMLINK_NOFOLLOW}) != .OK {return false}
	return object_id(s) == id && mode_of(s) & TYPE_MASK == TYPE_FILE && s.st_nlink == 1
}

// Write text to an exclusive 0600 file in a fresh private holder below
// home_root and close it. Nothing else is touched. After a failure staged still
// owns what was made and is ended with close_serial.
@(private)
stage_serial :: proc(staged: ^Staged_Serial, home_root: string, text: []u8, fault: ^Faults, allocator := context.allocator) -> bool {
	step := fault != nil ? fault.serial_stage : Create_Fault.None
	root, root_error := strings.clone_to_cstring(home_root, allocator)
	if root_error != nil || root == nil {return false}
	template, template_error := strings.concatenate({home_root, SERIAL_HOLDER, SERIAL_HOLDER_RANDOM, "\x00"}, allocator)
	if template_error != nil || len(template) != len(home_root) + len(SERIAL_HOLDER) + len(SERIAL_HOLDER_RANDOM) + 1 {return false}
	staged.home = posix.open(root, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if staged.home < 0 {return false}
	staged.home_open = true
	// safety: mkdtemp rewrites the random part of this owned, terminated buffer.
	buffer := transmute([]u8)template
	if posix.mkdtemp(raw_data(buffer)) == nil {return false}
	staged.holder_path = template[:len(template) - 1]
	staged.holder_name = cstring(raw_data(buffer[len(home_root) + 1:]))
	staged.holder = posix.openat(staged.home, staged.holder_name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if staged.holder < 0 {return false}
	staged.held_open = true
	s: posix.stat_t
	if posix.fstat(staged.holder, &s) != .OK {return false}
	if mode_of(s) & 0o777 != 0o700 || u32(s.st_uid) != u32(posix.geteuid()) {return false}
	staged.holder_id = object_id(s)

	if step == .Create {return false}
	fd := posix.openat(staged.holder, SERIAL_STAGE, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	staged.leaf = SERIAL_STAGE
	// The identity comes first: without it nothing is ever removed.
	ok := posix.fstat(fd, &s) == .OK
	if ok {staged.id = object_id(s)}
	reached(fault, .Serial_Opened)
	ok = ok && posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK
	if ok && step == .Write {
		// A short write, then the failure.
		_ = write_fd(fd, text[:len(text) / 2])
		ok = false
	}
	ok = ok && write_fd(fd, text) && full_sync(fd) && step != .Sync
	if posix.close(fd) != .OK || step == .Close {ok = false}
	return ok
}

// The stage still names the file that was written.
@(private)
serial_staged :: proc(staged: ^Staged_Serial) -> bool {
	return staged.held_open && staged.leaf != nil && is_object(staged.holder, staged.leaf, staged.id)
}

// Name the other writer's object that made a private capture fail.
@(private)
say_collision :: proc(s: ^Session, staged: ^Staged_Serial, leaf: string) {
	say(s, "plugin store recovery required; catalog serial capture collided with: ", staged.holder_path, "/", leaf)
}

// Capture the stage under a second private name, check that it is still the
// written file, rename it over the recorded serial and check what is recorded.
@(private)
commit_serial :: proc(s: ^Session, staged: ^Staged_Serial) -> Serial_Commit {
	fault := s.env.fault
	reached(fault, .Serial_Published)
	if !serial_staged(staged) {return .Unconfirmed}
	if !renameexcl.rename(staged.holder, staged.leaf, staged.holder, SERIAL_COMMIT) {
		// The stage keeps its name and is removed with the holder's other rules.
		if pxl_errno()^ == EEXIST {say_collision(s, staged, SERIAL_COMMIT)}
		return .Refused
	}
	staged.leaf = SERIAL_COMMIT
	// What was captured is what goes public, whatever took the first name since.
	if !is_object(staged.holder, SERIAL_COMMIT, staged.id) {return .Unconfirmed}
	if fault != nil && fault.serial_rename {return .Refused}
	if posix.renameat(staged.holder, SERIAL_COMMIT, staged.home, SERIALS_NAME) != .OK {return .Refused}
	// The stage is the watermark now and is never removed.
	staged.leaf = nil
	if !is_object(staged.home, SERIALS_NAME, staged.id) {return .Unconfirmed}
	synced := posix.fsync(staged.home) == .OK
	synced = posix.fsync(staged.holder) == .OK && synced
	if !synced || fault != nil && fault.serial_sync {return .Unsynced}
	return .Recorded
}

// Remove a stage that was not committed, only while it is the file made here,
// then the empty holder. Anything else stays where it is and is named.
@(private)
drop_serial :: proc(s: ^Session, staged: ^Staged_Serial) -> (reported: bool) {
	if staged.leaf == nil {return false}
	RETAINED :: "plugin store recovery required; catalog serial stage retained at: "
	UNKNOWN :: "plugin store recovery required; catalog serial stage unconfirmed, check: "
	info: posix.stat_t
	if posix.fstatat(staged.holder, staged.leaf, &info, {.SYMLINK_NOFOLLOW}) != .OK {
		if pxl_errno()^ == ENOENT {return false}
		say(s, UNKNOWN, staged.holder_path)
		return true
	}
	if !is_object(staged.holder, staged.leaf, staged.id) {
		say(s, RETAINED, staged.holder_path, "/", string(staged.leaf))
		return true
	}
	reached(s.env.fault, .Serial_Cleanup)
	if !renameexcl.rename(staged.holder, staged.leaf, staged.holder, SERIAL_DROP) {
		// Both names stay: the occupant of the destination and the stage.
		if pxl_errno()^ == EEXIST {say_collision(s, staged, SERIAL_DROP)}
		say(s, UNKNOWN, staged.holder_path, "/", string(staged.leaf))
		return true
	}
	// An object swapped in since the first look stays under the captured name.
	if !is_object(staged.holder, SERIAL_DROP, staged.id) || posix.unlinkat(staged.holder, SERIAL_DROP, {}) != .OK {
		say(s, RETAINED, staged.holder_path, "/", SERIAL_DROP)
		return true
	}
	return false
}

// End the ownership of a stage. Safe on a zero value; each handle closes once.
@(private)
close_serial :: proc(s: ^Session, staged: ^Staged_Serial) {
	if staged.holder_path != "" {
		reported := staged.held_open && drop_serial(s, staged)
		info: posix.stat_t
		// The holder is removed only while it is the folder made here, and only
		// when it is empty.
		ours := staged.holder_id != {} &&
			posix.fstatat(staged.home, staged.holder_name, &info, {.SYMLINK_NOFOLLOW}) == .OK &&
			object_id(info) == staged.holder_id
		removed := ours && posix.unlinkat(staged.home, staged.holder_name, {.REMOVEDIR}) == .OK
		if !removed && !reported {
			say(s, "plugin store recovery required; catalog serial holder remains at: ", staged.holder_path)
		}
	}
	if staged.held_open {_ = posix.close(staged.holder)}
	if staged.home_open {_ = posix.close(staged.home)}
	staged^ = {}
}
