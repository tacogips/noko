#+build darwin
package gcsweep_remove

// The session artifact directories `<artifact root>/<session id>`. A directory
// is removed only when the store owns it, through descriptors that never leave
// the tree.
//
// Outside the default layout the marker inside a directory is the only proof of
// ownership, and it has to go before the directory can. The record of
// record_darwin.odin holds that proof across the last two steps. It authorizes
// nothing but the removal of that same directory once it is empty.

import sc "../../sessioncli"
import gsl "../local"
import "core:encoding/json"
import "core:mem"
import "core:sys/posix"

@(private)
UNREADABLE_OWNER :: "artifactOwnerUnreadable"
@(private)
FOREIGN_OWNER :: "artifactOwnedByAnotherStore"
@(private)
NOT_BOUND :: "artifactRootNotBoundToStore"
@(private)
INCOMPLETE :: "artifactRemovalIncomplete"

@(private)
Entry :: enum u8 {
	Refused, // the root or the entry cannot be inspected
	Absent, // already clean
	Owned, // may be removed
	Recorded, // unmarked, and the record shows that only its removal is left
	Leftover, // gone, and only its record is left
	Kept, // stays, with a reason
}

// An owned directory without group or other write. `Absent` is a clean state.
@(private)
open_artifact_root :: proc(root: string) -> (fd: i32, device: u64, state: Entry) {
	c: gsl.Cname
	path, ok := gsl.cname(&c, root)
	if !ok {return -1, 0, .Refused}
	fd = i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		return -1, 0, .Absent if gcrm_errno()^ == ENOENT else .Refused
	}
	s, stated := gsl.stat_fd(fd)
	if !stated || s.uid != u32(posix.geteuid()) || s.mode & 0o022 != 0 {
		gsl.close_fd(fd)
		return -1, 0, .Refused
	}
	return fd, s.dev, .Owned
}

// Read until `buf` is full or the file ends. More than `TRANSFER_RETRIES`
// interruptions in a row are a failure.
@(private)
read_whole :: proc(fd: i32, buf: []u8, kind: Transfer) -> (done: int, ok: bool) {
	interruptions := 0
	for done < len(buf) {
		room, interrupted := scripted_transfer(kind, len(buf) - done)
		n := -1
		if !interrupted {
			n = int(posix.read(posix.FD(fd), raw_data(buf[done:]), uint(room)))
			interrupted = n < 0 && gcrm_errno()^ == EINTR
		}
		if interrupted {
			if interruptions >= TRANSFER_RETRIES {return done, false}
			interruptions += 1
			continue
		}
		if n < 0 || n > room {return done, false}
		if n == 0 {break}
		done += n
		interruptions = 0
	}
	return done, true
}

// Exactly `{"version":1,"sessionId":id,"sessionStore":store}` with a store other
// than this one reported apart. Duplicate keys are refused by the decoder.
@(private)
marker_owner :: proc(data: []u8, id, store_dir: string, allocator: mem.Allocator) -> (reason: string) {
	value, err := json.parse(data, .JSON, true, allocator)
	defer json.destroy_value(value, allocator)
	if err != .None {return UNREADABLE_OWNER}
	object, is_object := value.(json.Object)
	if !is_object {return UNREADABLE_OWNER}
	version, version_ok := object["version"].(json.Integer)
	session, session_ok := object["sessionId"].(json.String)
	store, store_ok := object["sessionStore"].(json.String)
	if !version_ok || !session_ok || !store_ok || i64(version) != 1 || string(session) != id {
		return UNREADABLE_OWNER
	}
	return "" if string(store) == store_dir else FOREIGN_OWNER
}

// Whether the open entry directory belongs to this store. An empty reason means
// that it does.
@(private)
owner_reason :: proc(directory: i32, id, store_dir: string, unmarked_owned: bool, allocator: mem.Allocator) -> string {
	seen, code := gsl.stat_at(directory, MARKER_NAME)
	if code == ENOENT {return "" if unmarked_owned else NOT_BOUND}
	if code != 0 || gsl.kind_of(seen) != .Regular || seen.uid != u32(posix.geteuid()) || seen.size > MAX_MARKER_BYTES {
		return UNREADABLE_OWNER
	}
	fd := i32(posix.openat(posix.FD(directory), MARKER_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return UNREADABLE_OWNER}
	defer gsl.close_fd(fd)
	opened, stated := gsl.stat_fd(fd)
	if !stated || opened.ino != seen.ino || opened.dev != seen.dev || opened.size > MAX_MARKER_BYTES {
		return UNREADABLE_OWNER
	}
	size := int(opened.size)
	buf, err := make([]u8, size + 1, allocator)
	if err != nil {return UNREADABLE_OWNER}
	done, read := read_whole(fd, buf, .Marker_Read)
	if !read {return UNREADABLE_OWNER}
	// One spare byte detects growth.
	if done != size {return UNREADABLE_OWNER}
	return marker_owner(buf[:done], id, store_dir, allocator)
}

// Classify `root/id`. For `Owned` and `Recorded` the open directory is returned
// and the caller closes it. It changes nothing: preview, work accounting, a new
// removal and a resumed one all decide here.
@(private)
classify :: proc(
	root_fd: i32,
	device: u64,
	id, store_dir: string,
	default_layout: bool,
	allocator: mem.Allocator,
) -> (directory: i32, state: Entry, reason: string) {
	if !sc.session_id_ok(id) {return -1, .Refused, UNREADABLE_OWNER}
	proof := Proof{state = .Absent}
	if !default_layout {proof = read_record(root_fd, id, store_dir)}
	seen, code := gsl.stat_at(root_fd, id)
	if code == ENOENT {
		switch proof.state {
		case .Absent: return -1, .Absent, ""
		case .Valid: return -1, .Leftover, ""
		case .Conflict:
		}
		return -1, .Kept, UNREADABLE_OWNER
	}
	if code != 0 || gsl.kind_of(seen) != .Directory || seen.dev != device || seen.uid != u32(posix.geteuid()) {
		return -1, .Kept, UNREADABLE_OWNER
	}
	fd := gsl.open_checked(root_fd, id, seen)
	if fd < 0 {return -1, .Kept, UNREADABLE_OWNER}
	why := owner_reason(fd, id, store_dir, default_layout, allocator)
	// A record never overrides a foreign or unreadable marker.
	if why == NOT_BOUND && proves(proof, seen) {
		return fd, .Recorded, ""
	}
	// Refused before anything in the tree goes: the record could not be kept.
	if why == "" && proof.state != .Absent && !proves(proof, seen) {why = UNREADABLE_OWNER}
	if why != "" {
		gsl.close_fd(fd)
		return -1, .Kept, why
	}
	return fd, .Owned, ""
}

// Whether `root/id` is still the open directory.
@(private)
same_directory :: proc(root_fd, directory: i32, id: string) -> bool {
	held, stated := gsl.stat_fd(directory)
	seen, code := gsl.stat_at(root_fd, id)
	return stated && code == 0 && gsl.kind_of(seen) == .Directory &&
	       seen.dev == held.dev && seen.ino == held.ino && seen.uid == held.uid
}

// Remove everything below `directory` except, at the top level, the marker.
// The first refusal stops the walk.
@(private)
empty_tree :: proc(directory: i32, device: u64, depth: int, budget: ^int, allocator: mem.Allocator, stop: Stop = nil) -> bool {
	if stopping(stop) {return false}
	s, stated := gsl.stat_fd(directory)
	if !stated {return false}
	// A sealed directory cannot lose entries.
	if s.mode & 0o700 != 0o700 {
		if posix.fchmod(posix.FD(directory), transmute(posix.mode_t)u16(0o700)) != .OK {return false}
	}
	names, ok := gsl.list_names(directory, "artifacts", budget, allocator)
	defer gsl.free_names(&names, allocator)
	if !ok {return false}
	for name in names {
		if depth == 0 && name == MARKER_NAME {continue}
		if stopping(stop) {return false}
		entry, code := gsl.stat_at(directory, name)
		if code != 0 || entry.dev != device || entry.uid != u32(posix.geteuid()) {return false}
		c: gsl.Cname
		leaf, leaf_ok := gsl.cname(&c, name)
		if !leaf_ok {return false}
		if gsl.kind_of(entry) != .Directory {
			// Links and special files are unlinked by name and never opened.
			if posix.unlinkat(posix.FD(directory), leaf, {}) != .OK {return false}
			continue
		}
		if depth + 1 >= MAX_ARTIFACT_DEPTH {return false}
		child := gsl.open_checked(directory, name, entry)
		if child < 0 {return false}
		emptied := empty_tree(child, device, depth + 1, budget, allocator, stop)
		gsl.close_fd(child)
		if !emptied || stopping(stop) || posix.unlinkat(posix.FD(directory), leaf, {.REMOVEDIR}) != .OK {return false}
	}
	return true
}

// Remove an `Owned` entry. The marker goes last but one, so an interrupted
// removal keeps its proof of ownership: in the marker until then, and outside
// the default layout in the record afterwards. The name must still be the held
// directory at each destructive step.
@(private)
remove_artifact :: proc(root_fd, directory: i32, device: u64, id, store_dir: string, default_layout: bool, allocator: mem.Allocator, stop: Stop = nil) -> bool {
	entry_c: gsl.Cname
	leaf, leaf_ok := gsl.cname(&entry_c, id)
	held, stated := gsl.stat_fd(directory)
	if !leaf_ok || !stated {return false}
	budget := MAX_ARTIFACT_ENTRIES
	if !empty_tree(directory, device, 0, &budget, allocator, stop) {return false}
	if !default_layout && !publish_record(root_fd, directory, held, id, store_dir) {return false}
	if stopping(stop) || !proceed(.Before_Marker, id) {return false}
	if !same_directory(root_fd, directory, id) {return false}
	if owner_reason(directory, id, store_dir, default_layout, allocator) != "" {return false}
	if !default_layout && !proves(read_record(root_fd, id, store_dir), held) {return false}
	if stopping(stop) {return false}
	if posix.unlinkat(posix.FD(directory), MARKER_NAME, {}) != .OK && gcrm_errno()^ != ENOENT {return false}
	if stopping(stop) || !proceed(.Before_Rmdir, id) {return false}
	if !same_directory(root_fd, directory, id) {return false}
	if posix.unlinkat(posix.FD(root_fd), leaf, {.REMOVEDIR}) != .OK {return false}
	return default_layout || forget_record(root_fd, id, store_dir)
}

// Finish a `Recorded` entry. REMOVEDIR refuses a directory that holds anything.
@(private)
remove_recorded :: proc(root_fd, directory: i32, id, store_dir: string, stop: Stop = nil) -> bool {
	c: gsl.Cname
	leaf, leaf_ok := gsl.cname(&c, id)
	held, stated := gsl.stat_fd(directory)
	if !leaf_ok || !stated {return false}
	if stopping(stop) || !proceed(.Before_Rmdir, id) {return false}
	if !proves(read_record(root_fd, id, store_dir), held) || !same_directory(root_fd, directory, id) {return false}
	if posix.unlinkat(posix.FD(root_fd), leaf, {.REMOVEDIR}) != .OK {return false}
	return forget_record(root_fd, id, store_dir)
}
