#+build darwin
package gcsweep_remove

// The session artifact directories `<artifact root>/<session id>`. A directory
// is removed only when the store owns it, through descriptors that never leave
// the tree.

import sc "../../sessioncli"
import gsl "../local"
import "core:encoding/json"
import "core:mem"
import "core:strings"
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
	done := 0
	for done < len(buf) {
		room: int = len(buf) - done
		n := int(posix.read(posix.FD(fd), raw_data(buf[done:]), uint(room)))
		if n < 0 && gcrm_errno()^ == EINTR {continue}
		if n < 0 {return UNREADABLE_OWNER}
		if n == 0 {break}
		if n > room {return UNREADABLE_OWNER}
		done += n
	}
	// One spare byte detects growth.
	if done != size {return UNREADABLE_OWNER}
	return marker_owner(buf[:done], id, store_dir, allocator)
}

// Classify `root/id`. For `Owned` the open directory is returned and the caller
// closes it.
@(private)
classify :: proc(
	root_fd: i32,
	device: u64,
	id, store_dir: string,
	unmarked_owned: bool,
	allocator: mem.Allocator,
) -> (directory: i32, state: Entry, reason: string) {
	if !sc.session_id_ok(id) {return -1, .Refused, UNREADABLE_OWNER}
	seen, code := gsl.stat_at(root_fd, id)
	if code == ENOENT {return -1, .Absent, ""}
	if code != 0 || gsl.kind_of(seen) != .Directory || seen.dev != device || seen.uid != u32(posix.geteuid()) {
		return -1, .Kept, UNREADABLE_OWNER
	}
	fd := gsl.open_checked(root_fd, id, seen)
	if fd < 0 {return -1, .Kept, UNREADABLE_OWNER}
	why := owner_reason(fd, id, store_dir, unmarked_owned, allocator)
	if why != "" {
		gsl.close_fd(fd)
		return -1, .Kept, why
	}
	return fd, .Owned, ""
}

// Remove everything below `directory` except, at the top level, the marker.
// The first refusal stops the walk.
@(private)
empty_tree :: proc(directory: i32, device: u64, depth: int, budget: ^int, allocator: mem.Allocator) -> bool {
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
		emptied := empty_tree(child, device, depth + 1, budget, allocator)
		gsl.close_fd(child)
		if !emptied || posix.unlinkat(posix.FD(directory), leaf, {.REMOVEDIR}) != .OK {return false}
	}
	return true
}

// Remove an `Owned` entry. The marker goes last, so an interrupted removal
// keeps its proof of ownership.
@(private)
remove_artifact :: proc(root_fd, directory: i32, device: u64, id: string, allocator: mem.Allocator) -> bool {
	budget := MAX_ARTIFACT_ENTRIES
	if !empty_tree(directory, device, 0, &budget, allocator) {return false}
	if posix.unlinkat(posix.FD(directory), MARKER_NAME, {}) != .OK && gcrm_errno()^ != ENOENT {return false}
	name, err := strings.clone_to_cstring(id, allocator)
	if err != nil {return false}
	return posix.unlinkat(posix.FD(root_fd), name, {.REMOVEDIR}) == .OK
}
