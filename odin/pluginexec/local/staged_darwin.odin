#+build darwin
// Staged replacement of one private file: the catalog serial watermark, the
// plugin index, a verified sidecar or receipt and a serial intent. Each is written into a private holder
// below the folder of the file it replaces and known by the identity read from
// its open descriptor. Nothing is moved out of or removed from the holder unless
// it still is that file, and neither capture replaces what holds its
// destination; an intent never replaces another one. The serial is staged before any tree changes and renamed only
// after the index names the plugin.
package pluginexec_local

import "core:strings"
import "core:sys/posix"
import "../../renameexcl"

@(private)
Staged_Kind :: enum u8 {Serial, Index, Sidecar, Intent}

@(private)
HOLDER_PREFIX := [Staged_Kind]string{.Serial = "/.serial.", .Index = "/.index.", .Sidecar = "/.sidecar.", .Intent = "/.intent."}
// How a diagnostic names the file.
@(private)
STAGED_NOUN := [Staged_Kind]string{.Serial = "catalog serial", .Index = "plugin index", .Sidecar = "verified release", .Intent = "serial intent"}
@(private)
HOLDER_RANDOM :: "XXXXXXXX"
@(private)
STAGE_LEAF :: "stage" // where the stage is created
@(private)
COMMIT_LEAF :: "commit" // captured for the transfer
@(private)
DROP_LEAF :: "drop" // captured for removal

// One stage and its holder. The zero value owns nothing. The single owner is
// the call that staged it, which ends it with close_staged.
// lifetime: holder_path, holder_name and target live in the allocator of
// stage_file, which outlives the owner; holder_name points into holder_path's
// buffer.
@(private)
Staged_File :: struct {
	kind:                 Staged_Kind,
	target:               cstring, // the name below home that the stage replaces
	home, holder:         posix.FD,
	home_open, held_open: bool,
	holder_path:          string, // empty until the holder exists
	holder_name:          cstring, // its name below home
	holder_id, id:        Object_Id, // zero when an identity was never read
	leaf:                 cstring, // where the stage was last put; nil when none is left
}

// How far the transfer of a stage got.
@(private)
Commit :: enum u8 {
	Recorded, // replaced, confirmed and synced
	Refused, // not renamed: the recorded file is unchanged
	Lost, // the stage is not the written file; nothing was renamed over the target
	Unsynced, // replaced and confirmed, a directory sync failed
	Unconfirmed, // which file is recorded could not be established
}

// Test only. The points and the failed step of one staged file.
@(private)
Stage_Test :: struct {
	step:                 Create_Fault,
	holder_at, opened_at: Maybe(Install_Point),
}

@(private)
stage_test :: proc(kind: Staged_Kind, fault: ^Faults) -> (out: Stage_Test) {
	if fault == nil {return}
	switch kind {
	case .Serial:
		out = {step = fault.serial_stage, opened_at = .Serial_Opened}
	case .Index:
		out = {fault.index_stage, .Index_Holder, .Index_Opened}
	case .Sidecar:
		out = {fault.sidecar_stage, .Sidecar_Holder, .Sidecar_Opened}
	case .Intent:
		out = {step = fault.intent_stage}
	}
	return
}

// The name in an open directory is exactly the file id, with one link.
@(private)
is_object :: proc(dir: posix.FD, name: cstring, id: Object_Id) -> bool {
	if id == {} {return false}
	s: posix.stat_t
	if posix.fstatat(dir, name, &s, {.SYMLINK_NOFOLLOW}) != .OK {return false}
	return object_id(s) == id && mode_of(s) & TYPE_MASK == TYPE_FILE && s.st_nlink == 1
}

// Write text, to replace home_root/target, to an exclusive 0600 file in a fresh
// private holder below home_root and close it. Nothing else is touched. After a
// failure staged still owns what was made and is ended with close_staged.
@(private)
stage_file :: proc(staged: ^Staged_File, kind: Staged_Kind, home_root, target: string, text: []u8, fault: ^Faults, allocator := context.allocator) -> bool {
	test := stage_test(kind, fault)
	staged.kind = kind
	if home_root == "" || target == "" {return false}
	root, root_error := strings.clone_to_cstring(home_root, allocator)
	if root_error != nil || root == nil {return false}
	leaf, leaf_error := strings.clone_to_cstring(target, allocator)
	if leaf_error != nil || leaf == nil {return false}
	staged.target = leaf
	prefix := HOLDER_PREFIX[kind]
	template, template_error := strings.concatenate({home_root, prefix, HOLDER_RANDOM, "\x00"}, allocator)
	if template_error != nil || len(template) != len(home_root) + len(prefix) + len(HOLDER_RANDOM) + 1 {return false}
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

	if point, set := test.holder_at.?; set {reached(fault, point)}
	if test.step == .Create {return false}
	fd := posix.openat(staged.holder, STAGE_LEAF, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {
		if pxl_errno()^ == EEXIST {staged.leaf = STAGE_LEAF}
		return false
	}
	staged.leaf = STAGE_LEAF
	// The identity comes first: without it nothing is ever removed.
	ok := posix.fstat(fd, &s) == .OK
	if ok {staged.id = object_id(s)}
	if point, set := test.opened_at.?; set {reached(fault, point)}
	ok = ok && posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK
	if ok && test.step == .Write {
		// A short write, then the failure.
		_ = write_fd(fd, text[:len(text) / 2])
		ok = false
	}
	ok = ok && write_fd(fd, text) && full_sync(fd) && test.step != .Sync
	if posix.close(fd) != .OK || test.step == .Close {ok = false}
	return ok
}

// The stage still names the file that was written.
@(private)
file_staged :: proc(staged: ^Staged_File) -> bool {
	return staged.held_open && staged.leaf != nil && is_object(staged.holder, staged.leaf, staged.id)
}

// A recovery line, when the caller has a session to take it.
@(private)
say_recovery :: proc(s: ^Session, staged: ^Staged_File, what: string, path: ..string) {
	if s == nil {return}
	strings.write_string(&s.diag, "plugin store recovery required; ")
	strings.write_string(&s.diag, STAGED_NOUN[staged.kind])
	strings.write_string(&s.diag, what)
	say(s, ..path)
}

// Name the other writer's object that made a private capture fail.
@(private)
say_collision :: proc(s: ^Session, staged: ^Staged_File, leaf: string) {
	say_recovery(s, staged, " capture collided with: ", staged.holder_path, "/", leaf)
}

// Capture the stage under a second private name, check that it is still the
// written file, rename it over the target and check what is there. The refusals
// are only set by a test.
@(private)
commit_file :: proc(s: ^Session, staged: ^Staged_File, refuse_rename := false, refuse_sync := false) -> Commit {
	if !file_staged(staged) {return .Lost}
	if !renameexcl.rename(staged.holder, staged.leaf, staged.holder, COMMIT_LEAF) {
		// The stage keeps its name and is removed with the holder's other rules.
		if pxl_errno()^ == EEXIST {say_collision(s, staged, COMMIT_LEAF)}
		return .Refused
	}
	staged.leaf = COMMIT_LEAF
	// What was captured is what goes public, whatever took the first name since.
	if !is_object(staged.holder, COMMIT_LEAF, staged.id) {return .Lost}
	if refuse_rename {return .Refused}
	if staged.kind == .Intent {
		// A pending intent is someone's evidence and stays.
		if !renameexcl.rename(staged.holder, COMMIT_LEAF, staged.home, staged.target) {return .Refused}
	} else if posix.renameat(staged.holder, COMMIT_LEAF, staged.home, staged.target) != .OK {
		return .Refused
	}
	// The stage is the target now and is never removed.
	staged.leaf = nil
	if !is_object(staged.home, staged.target, staged.id) {return .Unconfirmed}
	synced := posix.fsync(staged.home) == .OK
	synced = posix.fsync(staged.holder) == .OK && synced
	if !synced || refuse_sync {return .Unsynced}
	return .Recorded
}

// Remove a stage that was not committed, only while it is the file made here,
// then the empty holder. Anything else stays where it is and is named.
@(private)
drop_staged :: proc(s: ^Session, staged: ^Staged_File) -> (reported: bool) {
	if staged.leaf == nil {return false}
	RETAINED :: " stage retained at: "
	UNKNOWN :: " stage unconfirmed, check: "
	info: posix.stat_t
	if posix.fstatat(staged.holder, staged.leaf, &info, {.SYMLINK_NOFOLLOW}) != .OK {
		if pxl_errno()^ == ENOENT {return false}
		say_recovery(s, staged, UNKNOWN, staged.holder_path)
		return true
	}
	if !is_object(staged.holder, staged.leaf, staged.id) {
		say_recovery(s, staged, RETAINED, staged.holder_path, "/", string(staged.leaf))
		return true
	}
	if staged.kind == .Serial && s != nil {reached(s.env.fault, .Serial_Cleanup)}
	if !renameexcl.rename(staged.holder, staged.leaf, staged.holder, DROP_LEAF) {
		// Both names stay: the occupant of the destination and the stage.
		if pxl_errno()^ == EEXIST {say_collision(s, staged, DROP_LEAF)}
		say_recovery(s, staged, UNKNOWN, staged.holder_path, "/", string(staged.leaf))
		return true
	}
	// An object swapped in since the first look stays under the captured name.
	if !is_object(staged.holder, DROP_LEAF, staged.id) || posix.unlinkat(staged.holder, DROP_LEAF, {}) != .OK {
		say_recovery(s, staged, RETAINED, staged.holder_path, "/", DROP_LEAF)
		return true
	}
	return false
}

// End the ownership of a stage. Safe on a zero value; each handle closes once.
@(private)
close_staged :: proc(s: ^Session, staged: ^Staged_File) {
	if staged.holder_path != "" {
		reported := staged.held_open && drop_staged(s, staged)
		info: posix.stat_t
		// The holder is removed only while it is the folder made here, and only
		// when it is empty.
		ours := staged.holder_id != {} &&
			posix.fstatat(staged.home, staged.holder_name, &info, {.SYMLINK_NOFOLLOW}) == .OK &&
			object_id(info) == staged.holder_id
		removed := ours && posix.unlinkat(staged.home, staged.holder_name, {.REMOVEDIR}) == .OK
		if !removed && !reported {
			say_recovery(s, staged, " holder remains at: ", staged.holder_path)
		}
	}
	if staged.held_open {_ = posix.close(staged.holder)}
	if staged.home_open {_ = posix.close(staged.home)}
	staged^ = {}
}
