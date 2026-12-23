#+build darwin
// `package validate` of a `.nokopkg` file: extract into private staging with
// the real archive reader, then validate the staged root like any directory.
package pkgcli

import "core:strings"
import "core:sys/posix"
import zip "../pkgarchive"
import view "../pkgview"

@(private)
STAGE_PREFIX :: "noko-validate."
@(private)
DEFAULT_TEMPORARY :: "/tmp"
@(private)
EEXIST :: 17

// True only for a regular file with the archive suffix. Links and directories
// keep the directory flow and its refusals.
@(private)
is_archive_file :: proc(path: string) -> bool {
	if !strings.has_suffix(path, ARCHIVE_SUFFIX) {return false}
	slash := strings.last_index_byte(path, '/')
	if slash < 0 {return false}
	parent, found := open_dir(path[:max(slash, 1)])
	if found != .Found {return false}
	defer close_fd(parent)
	m, result := stat_at(parent, path[slash + 1:])
	return result == .Found && is_reg(m)
}

// Every component is spelled one way, so that a case or normalization variant
// can never merge two archive folders on disk.
@(private)
claim_spelling :: proc(seen: ^map[string]string, path: string) -> bool {
	normal, ok := nfc(path)
	if !ok {return false}
	folded := strings.to_lower(normal)
	if prior, present := seen[folded]; present {return prior == path}
	seen[folded] = path
	return true
}

// Create the missing folders of one entry and, for a file, its content.
@(private)
extract_entry :: proc(root: i32, source: zip.Source, e: zip.Entry) -> bool {
	cur := open_dir_at(root, ".")
	defer close_fd(cur)
	rest := e.name
	for {
		slash := strings.index_byte(rest, '/')
		if slash < 0 && !e.directory {break}
		part := rest if slash < 0 else rest[:slash]
		made := posix.mkdirat(posix.FD(cur), cstr(part), private_dir_mode()) == .OK
		if !made && c_errno()^ != EEXIST {return false}
		next := open_dir_at(cur, part)
		if next < 0 {return false}
		close_fd(cur)
		cur = next
		if slash < 0 {return true}
		rest = rest[slash + 1:]
	}
	mode: u16 = 0o700 if e.mode & 0o100 != 0 else 0o600
	fd := i32(posix.openat(posix.FD(cur), cstr(rest), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)mode))
	if fd < 0 {return false}
	defer close_fd(fd)
	output := File_Stream{fd = fd}
	return zip.extract(source, e, {&output, stage_chunk})
}

@(private)
stage_chunk :: proc(data: rawptr, chunk: []u8) -> bool {
	return write_all((^File_Stream)(data).fd, string(chunk))
}

@(private)
extract_archive :: proc(source: zip.Source, root: i32) -> string {
	entries, parsed := zip.read_entries(source, ENTRY_LIMIT)
	if !parsed {return "invalid package archive"}
	spellings := make(map[string]string)
	seen := make(map[string]bool)
	total: u64
	for e in entries {
		if !view.safe_inventory_path(e.name) || e.name in seen {return "unsafe package archive path"}
		seen[e.name] = true
		for i in 0 ..< len(e.name) {
			if e.name[i] == '/' && !claim_spelling(&spellings, e.name[:i]) {return "duplicate normalized package path"}
		}
		if !claim_spelling(&spellings, e.name) {return "duplicate normalized package path"}
		if strings.count(e.name, "/") >= DEPTH_LIMIT {return "package tree is too deep"}
		if e.size > FILE_LIMIT || TOTAL_LIMIT - total < e.size {return "package is too large"}
		total += e.size
	}
	for e in entries {
		if !extract_entry(root, source, e) {return "invalid package archive"}
	}
	return ""
}

// Removes the content of a staging folder created by this process. Links are
// unlinked, never followed.
@(private)
clear_stage :: proc(dir: i32) {
	names, ok := list_dir(dir)
	if !ok {return}
	for name in names {
		child := open_dir_at(dir, name)
		if child < 0 {
			posix.unlinkat(posix.FD(dir), cstr(name), {})
			continue
		}
		clear_stage(child)
		close_fd(child)
		posix.unlinkat(posix.FD(dir), cstr(name), {.REMOVEDIR})
	}
}

// The staging folder is removed on every return path.
@(private)
validate_archive :: proc(path: string) -> (p: Package, err: string) {
	fd := i32(posix.open(cstr(path), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return p, "cannot open package archive"}
	defer close_fd(fd)
	m, ok := fd_meta(fd)
	if !ok || !is_reg(m) {return p, "cannot open package archive"}

	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = DEFAULT_TEMPORARY}
	base, resolved := real_path(temporary)
	if !resolved {return p, "cannot create package staging"}
	pattern := join(base, strings.concatenate({STAGE_PREFIX, "XXXXXXXX"}))
	buffer := make([]u8, len(pattern) + 1)
	copy(buffer, pattern)
	if posix.mkdtemp(raw_data(buffer)) == nil {return p, "cannot create package staging"}
	stage := string(buffer[:len(pattern)])
	defer posix.rmdir(cstr(stage))
	root, found := open_dir(stage)
	if found != .Found {return p, "cannot create package staging"}
	defer close_fd(root)
	defer clear_stage(root)

	stream := File_Stream{fd = fd}
	if problem := extract_archive({&stream, fd_read, m.size}, root); problem != "" {return p, problem}
	tree, _, unreadable := capture_tree(stage)
	if unreadable != "" {return p, unreadable}
	wrapper, unwrapped := package_wrapper(tree)
	if unwrapped != "" {return p, unwrapped}
	return validate_package(join(stage, wrapper))
}
