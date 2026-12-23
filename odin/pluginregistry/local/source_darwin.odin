#+build darwin
// Admission of one inert plugin directory and the pins that bind an approval.
package pluginregistry_local

import "base:runtime"
import "core:bytes"
import "core:strings"
import "core:sys/posix"
import reg ".."

@(private)
GETPATH :: i32(50) // F_GETPATH

// Settings below HOME that are never a plugin source.
@(private)
PROTECTED_HOME := [?]string{"/.noko", "/.claude", "/.codex", "/.gemini", "/.config", "/.ssh"}

// Everything an approval saw. A later difference cancels the decision.
@(private)
Source_Pin :: struct {
	root:           Path,
	data:           []u8,
	dir_meta, file: Meta,
}

@(private)
destroy_source :: proc(pin: ^Source_Pin, a: runtime.Allocator) {
	delete(pin.data, a)
	pin.data = nil
}

@(private)
open_directory :: proc(parent: i32, name: cstring) -> (i32, bool) {
	fd := i32(posix.openat(posix.FD(parent), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	return fd, fd >= 0
}

// The number of entries, and whether every one of them is the manifest.
@(private)
manifest_entries :: proc(dir: i32) -> (count: int, only: bool, ok: bool) {
	listing, opened := open_directory(dir, ".")
	if !opened {return}
	stream := posix.fdopendir(posix.FD(listing))
	if stream == nil {
		close_fd(listing)
		return
	}
	defer posix.closedir(stream)
	only = true
	for {
		entry := posix.readdir(stream)
		if entry == nil {break}
		name := string(cstring(rawptr(&entry.d_name[0])))
		if name == "." || name == ".." {continue}
		count += 1
		if name != string(MANIFEST_NAME) {only = false}
	}
	return count, only, true
}

// A private directory holding exactly one private manifest, read through
// descriptors. root must be a clean absolute path.
@(private)
read_source :: proc(root: string, a: runtime.Allocator) -> (pin: Source_Pin, status: reg.Status) {
	if !path_add(&pin.root, root) {return pin, .Invalid_Source}
	dir, missing, walked := walk(root)
	if walked != .Ok || missing {return pin, .Invalid_Source}
	defer close_fd(dir)
	if !private_dir(dir) {return pin, .Invalid_Source}
	count, only, listed := manifest_entries(dir)
	if !listed || count != 1 || !only {return pin, .Invalid_Source}
	fd := i32(posix.openat(posix.FD(dir), MANIFEST_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return pin, .Invalid_Source}
	defer close_fd(fd)
	meta, private := private_file(fd)
	dir_meta, known := fd_meta(dir)
	if !private || !known {return pin, .Invalid_Source}
	pin.data = read_open(dir, fd, MANIFEST_NAME, meta, reg.MAX_MANIFEST_BYTES, a) or_return
	pin.dir_meta, pin.file = dir_meta, meta
	return pin, .Ok
}

@(private)
source_current :: proc(pin: ^Source_Pin, a: runtime.Allocator) -> reg.Status {
	again, status := read_source(path_text(&pin.root), a)
	defer destroy_source(&again, a)
	if status != .Ok {return .Stale}
	same :=
		again.dir_meta.device == pin.dir_meta.device &&
		again.dir_meta.inode == pin.dir_meta.inode &&
		again.file.device == pin.file.device &&
		again.file.inode == pin.file.inode &&
		bytes.equal(again.data, pin.data)
	return same ? .Ok : .Stale
}

@(private)
identity :: proc(path: string) -> (device, inode: u64, found: bool) {
	p: Path
	if !path_add(&p, path) {return}
	s: posix.stat_t
	if posix.stat(cstring(&p.buf[0]), &s) != .OK {return}
	m := meta_of(s)
	return m.device, m.inode, true
}

// path lies at or below dir, by spelling or by the identity of an ancestor.
@(private)
lies_within :: proc(path, dir: string) -> bool {
	if reg.within(path, dir) {return true}
	device, inode, found := identity(dir)
	if !found {return false}
	for end := len(path); end > 0; {
		d, i, ok := identity(path[:end])
		if ok && d == device && i == inode {return true}
		end = strings.last_index_byte(path[:end], '/')
	}
	return false
}

// An absolute path without "." or ".." segments. Relative text starts at cwd.
@(private)
clean_path :: proc(text: string, out: ^Path) -> bool {
	full: Path
	if text == "" {return false}
	if text[0] != '/' {
		cwd: [posix.PATH_MAX + 1]u8
		if posix.getcwd(raw_data(cwd[:]), posix.PATH_MAX) == nil {return false}
		if !path_add(&full, string(cstring(raw_data(cwd[:])))) || !path_add(&full, "/") {return false}
	}
	if !path_add(&full, text) {return false}
	rest := path_text(&full)
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := slash < 0 ? rest : rest[:slash]
		rest = slash < 0 ? "" : rest[slash + 1:]
		switch part {
		case "", ".":
		case "..":
			return false
		case:
			if !path_add(out, "/") || !path_add(out, part) {return false}
		}
	}
	return reg.valid_path(path_text(out))
}

// The directory is spelled exactly as the filesystem names it.
@(private)
exact_spelling :: proc(path: string) -> bool {
	dir, missing, status := walk(path)
	if status != .Ok || missing {return false}
	defer close_fd(dir)
	buf: [posix.PATH_MAX + 1]u8
	if posix.fcntl(posix.FD(dir), transmute(posix.FCNTL_Cmd)GETPATH, raw_data(buf[:])) == -1 {return false}
	return string(cstring(raw_data(buf[:]))) == path
}

// Neither root, HOME, the work directory, a store nor protected settings may be
// the source, contain it or be contained by it.
@(private)
allowed_location :: proc(source, home, work: string) -> bool {
	if work != "" {
		settings: Path
		if !path_add(&settings, work) || !path_add(&settings, "/.noko") {return false}
		if source == work || lies_within(source, path_text(&settings)) || lies_within(path_text(&settings), source) {
			return false
		}
	}
	if home == "" {return true}
	if source == home {return false}
	for name in PROTECTED_HOME {
		protected: Path
		if !path_add(&protected, home) || !path_add(&protected, name) {return false}
		if lies_within(source, path_text(&protected)) || lies_within(path_text(&protected), source) {
			return false
		}
	}
	return true
}

// A new source for install, link or update.
@(private)
admit_source :: proc(text, home, work: string, a: runtime.Allocator) -> (pin: Source_Pin, status: reg.Status) {
	root: Path
	if !clean_path(text, &root) {return pin, .Invalid_Source}
	path := path_text(&root)
	if !exact_spelling(path) || !allowed_location(path, home, work) {return pin, .Invalid_Source}
	return read_source(path, a)
}
